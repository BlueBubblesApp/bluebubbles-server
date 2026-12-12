//  ScheduledMessageService
//  Actually sending the messages people scheduled.
//
//  `ScheduleInterface` is CRUD and nothing else: the routes create, list, update and delete
//  rows. This is what reads a row back and acts on it.
//
//  Polled rather than timer-per-row. A timer per
//  scheduled message means the set of live timers has to be kept in step with the table
//  through every create, update, delete and restart, and a missed reschedule is a message
//  that silently never sends. A poll re-reads the truth every tick and cannot drift; the
//  cost is a single indexed query a minute, on a column that is already indexed.
//
//  See `.claude/docs/architecture.md`.

import BBAppStore
import BBAudit
import BBBuiltIns
import BBCore
import BBEvents
import BBInterfaces
import BBPersistence
import BBSerialization
import BBServiceKit
import BBSettings
import Foundation
import GRDB
import Logging

/// Why one scheduled message could not be sent.
///
/// Its own type, never `ServiceStartupError`: a bad row is a failure of that row, and the
/// service goes on dispatching the rest. Borrowing the startup error titled a single failed
/// send "A service could not start" wherever an error's title is shown.
///
/// `description` is what is stored as the row's failure and carried in the audit record, so
/// each sentence is fixed text.
enum ScheduledMessageError: BBError, CustomStringConvertible {
  /// A `type` this server does not act on.
  case unknownType(String)
  case missingChatGUID

  var description: String {
    switch self {
    case .unknownType(let type): "unknown scheduled message type '\(type)'"
    case .missingChatGUID: "the scheduled payload has no chatGuid"
    }
  }

  var code: String {
    switch self {
    case .unknownType: "scheduled.unknown_type"
    case .missingChatGUID: "scheduled.missing_chat"
    }
  }
  var domain: Subsystem { .scheduledMessages }
  var title: String { "A scheduled message could not be sent" }
  var body: String { description }
}

actor ScheduledMessageService: Service {

  static let manifest = BuiltInManifests.scheduledMessages
  /// A failure here is a failure to read the database, and retrying immediately fails the
  /// same way. The poll loop recovers on its own tick.
  static let restartPolicy = RestartPolicy.never

  /// A minute. The current server's timers are exact to the millisecond; a poll is exact
  /// to the interval, which for a message someone scheduled hours ahead is not a
  /// difference anyone can perceive.
  static let pollInterval: Duration = .seconds(60)

  /// What this service touches, rather than the container that holds it.
  ///
  /// No `LoggerProviding`: the log carries this service's own label, so a support log can be
  /// filtered to what the dispatcher did.
  typealias Host = any InterfaceProviding & EventPublishing & AppDatabaseProviding
    & AuditRecorderProviding

  private let host: Host
  private let appDatabase: AppDatabase
  private let events: EventBus
  private let audit: AuditRecorder
  private let logger: Logger
  private let pump = OwnedTask()

  /// The only path this service takes to the table; it runs no SQL of its own.
  private var store: ScheduledMessageRepository {
    ScheduledMessageRepository(database: appDatabase)
  }

  init(host: Host) {
    self.host = host
    self.appDatabase = host.appDatabase
    self.events = host.events
    self.audit = host.auditLog
    self.logger = Logger(label: "bluebubbles.scheduled")
  }

  func start() async throws {
    let interval = Self.pollInterval
    logger.info(
      "Scheduled message dispatcher running",
      metadata: ["intervalS": .stringConvertible(Int(interval.seconds))])
    // The loop sweeps BEFORE its first sleep, so anything that came due while the server
    // was down goes out now rather than a minute from now. Deliberately the only sweep: a
    // second `dispatchDue()` within the same second could read a row the first has not
    // finished marking, which sends the same message to a real person twice.
    pump.runPeriodically(every: interval) { [weak self] in
      await self?.dispatchDue()
    }
  }

  /// Waits for the sweep to finish, not only for it to be told to. A sweep still walking
  /// its batch after `stop()` returned would overlap the next instance's, and the two would
  /// race to send the same rows.
  func stop() async {
    await pump.stop()
  }

  var health: ServiceHealth { get async { pump.isRunning ? .running : .stopped } }

  /// Without the pump nothing dispatches, and a scheduled message that never goes out is the
  /// kind of failure nobody notices until somebody asks why their reminder never arrived.
  var isAlive: Bool { get async { pump.isRunning } }

  // MARK: - Dispatch

  func dispatchDue(now: Date = Date()) async {
    let due: [ScheduledMessage]
    do {
      due = try await store.due(at: now)
    } catch {
      logger.warning(
        "Could not read due scheduled messages",
        metadata: [
          "error": .string(String(describing: error))
        ])
      return
    }

    if !due.isEmpty {
      logger.debug(
        "Dispatching due scheduled messages", metadata: ["count": .stringConvertible(due.count)])
    }
    // Checked per row: a stopped service must not go on sending the rest of a batch it
    // read before it was stopped.
    for record in due {
      guard !Task.isCancelled else { return }
      await send(record, now: now)
    }
  }

  private func send(_ record: ScheduledMessage, now: Date) async {
    guard let id = record.id else { return }

    // The next occurrence is computed and STORED before the send is attempted, so an
    // interrupted send leaves the row moved on rather than due. Stored after the send, a
    // crash, an out-of-memory kill or a `replaceProcess()` mid-send would leave the row
    // untouched, and the next sweep would send the same message to a real person again.
    // A schedule that cannot be read still claims the row, so it leaves the due list, and
    // then fails it with the reason rather than sending: once would be a guess about a
    // series nobody can read, and a guess that sends to a real person.
    var unreadable: UnreadableSchedule?
    let next: Date?
    do {
      next = try ScheduleInterface.nextOccurrence(after: record, from: now)
    } catch let error as UnreadableSchedule {
      unreadable = error
      next = nil
    } catch {
      next = nil
    }

    do {
      guard try await store.claimForDispatch(id: id, nextOccurrence: next, at: now) else {
        // Canceled, deleted, moved later or already claimed since the batch was read.
        logger.debug(
          "A scheduled message was no longer due when its turn came; not sending it",
          metadata: ["id": .stringConvertible(id)])
        return
      }
    } catch {
      // The claim is what makes this safe to attempt, so a claim that failed means NOT
      // attempting it: the alternative is sending with no record that we did, which is the
      // duplicate this whole ordering exists to prevent. It stays due and the next tick
      // tries again.
      logger.warning(
        "Could not claim a scheduled message; it will be retried",
        metadata: [
          "id": .stringConvertible(id),
          "error": .string(String(describing: error)),
        ])
      return
    }

    var outcome = ScheduledMessageStatus.sent
    var failure: String?

    do {
      if let unreadable { throw unreadable }
      try await perform(record)
      logger.info(
        "Scheduled message sent",
        metadata: [
          "id": .stringConvertible(id),
          "type": .string(record.type),
          "next": .string(next.map { "\($0)" } ?? "none"),
        ])
    } catch {
      outcome = .failed
      failure = DiagnosticText.sentence(for: error)
      logger.warning(
        "A scheduled message failed to send",
        metadata: [
          "id": .stringConvertible(id),
          "error": .string(failure ?? ""),
        ])
    }

    do {
      try await store.recordOutcome(
        id: id, nextOccurrence: next, outcome: outcome, failure: failure, at: now
      )
    } catch {
      logger.error(
        "Could not record a scheduled message's outcome",
        metadata: [
          "id": .stringConvertible(id),
          "error": .string(String(describing: error)),
        ])
    }

    // The send is an action the server took on the user's behalf, so the audit log gets it
    // whichever way it went. The payload stays out, as it does everywhere else.
    audit.record(
      AuditEvent(
        kind: outcome == .sent ? .scheduledMessageSent : .scheduledMessageFailed,
        outcome: outcome == .sent ? .success : .failure,
        subject: .scheduledMessage(id),
        summary: outcome == .sent
          ? "Scheduled message \(id) was sent."
          : "Scheduled message \(id) could not be sent.",
        metadata: outcome == .sent
          ? [
            "type": .string(record.type),
            "next_occurrence": next.map { .string(AuditTimestamp.string(from: $0)) } ?? .null,
          ]
          : [
            "type": .string(record.type),
            "reason": .string(failure ?? ""),
          ]
      ))

    // Clients surface these, and the event names are frozen.
    await events.emit(
      ServerEvent(
        name: outcome == .sent ? .scheduledMessageSent : .scheduledMessageError,
        fullPayload: record.json,
        notificationPayload: record.json
      )
    )
  }

  /// Performs the row's action.
  private func perform(_ record: ScheduledMessage) async throws {
    guard record.type == "send-message" else {
      // The only type the reference defines. An unknown one is recorded as a
      // failure rather than skipped, so it does not sit pending forever looking like
      // it is about to happen.
      throw ScheduledMessageError.unknownType(record.type)
    }

    let payload = try JSONValue.parse(record.payload)
    guard let send = MessageSender.SendTextRequest(scheduledPayload: payload) else {
      throw ScheduledMessageError.missingChatGUID
    }
    let chatGUID = send.chatGUID
    let interfaces = try await host.requireInterfaces()
    logger.debug(
      "Sending scheduled message",
      metadata: [
        "id": .stringConvertible(record.id ?? 0),
        "chat": .string(Redaction.chatGUID(chatGUID)),
      ])

    _ = try await interfaces.sender.sendText(send)
  }
}
