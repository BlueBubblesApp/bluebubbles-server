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
//  **A message an MCP assistant scheduled is asked about again when it is due**
//  (`AssistantScheduleAdmitting`): with Allow Sending off, or its token revoked, expired or
//  stripped of the send grant, it is failed with that reason and not sent. Those are the
//  switches a person reaches for to stop an assistant, and a message it queued yesterday is
//  still the assistant's. It is sent through the same capability, so the assistant does not
//  hear it as a new message. A message a person or a client scheduled names no token
//  (`ScheduledMessage.mcpClientID`) and is never asked about.
//
//  See `docs/agents/architecture.md`.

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
  /// An MCP assistant scheduled it, and may no longer send.
  case assistantRefused(AssistantScheduleRefusal)

  var description: String {
    switch self {
    case .unknownType(let type): "unknown scheduled message type '\(type)'"
    case .missingChatGUID: "the scheduled payload has no chatGuid"
    case .assistantRefused(let refusal): refusal.sentence
    }
  }

  var code: String {
    switch self {
    case .unknownType: "scheduled.unknown_type"
    case .missingChatGUID: "scheduled.missing_chat"
    case .assistantRefused: "scheduled.assistant_refused"
    }
  }
  var domain: Subsystem { .scheduledMessages }
  var title: String { "A scheduled message could not be sent" }
  var body: String { description }
}

/// Why a message an MCP assistant scheduled was not sent when it came due.
///
/// `sentence` is stored as the row's failure, shown on the Scheduled Messages page and
/// carried in the audit record, so each is fixed text.
enum AssistantScheduleRefusal: Sendable, Equatable, CaseIterable {
  case sendingDisabled
  case tokenGone
  case tokenRevoked
  case tokenExpired
  case grantRemoved
  case chatNotAllowed
  case tokenUnreadable

  /// Whether nothing the person can switch back would let it send again, so a repeating
  /// message ends here instead of failing at every occurrence.
  var isFinal: Bool {
    switch self {
    case .tokenGone, .tokenRevoked, .tokenExpired: true
    case .sendingDisabled, .grantRemoved, .chatNotAllowed, .tokenUnreadable: false
    }
  }

  var sentence: String {
    let lead = "an AI assistant scheduled it, and "
    switch self {
    case .sendingDisabled: return lead + "Allow Sending is switched off for assistants"
    case .tokenGone: return lead + "its access token no longer exists"
    case .tokenRevoked: return lead + "its access token was revoked"
    case .tokenExpired: return lead + "its access token has expired"
    case .grantRemoved: return lead + "its access token may no longer send"
    case .chatNotAllowed: return lead + "its access token may no longer send to that chat"
    case .tokenUnreadable: return lead + "its access token could not be read"
    }
  }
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
    & AuditRecorderProviding & AssistantScheduleAdmitting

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
    let refusal = await assistantRefusal(of: record, at: now)
    let (following, unreadable) = Self.nextOccurrence(of: record, from: now)
    let next = refusal?.isFinal == true ? nil : following
    guard await claim(id, nextOccurrence: next, at: now) else { return }
    let blocked: (any Error)? =
      unreadable ?? refusal.map { ScheduledMessageError.assistantRefused($0) }
    let failure = await attempt(record, blocked: blocked, next: next)
    await conclude(
      outcome: failure == nil ? .sent : .failed, of: record, id: id, failure: failure,
      next: next, at: now)
  }

  /// Why an assistant's message may not be sent now. Nil for one that may, and for anybody
  /// else's.
  private func assistantRefusal(
    of record: ScheduledMessage, at now: Date
  ) async -> AssistantScheduleRefusal? {
    guard let clientID = record.mcpClientID else { return nil }
    // `try?`: a malformed payload without a `chatGuid` fails in `perform(_:)` as
    // `missingChatGUID`; here we extract it only to re-check the token's chat allowlist.
    let chatGUID =
      (try? JSONValue.parse(record.payload))
      .flatMap { MessageSender.SendTextRequest(scheduledPayload: $0)?.chatGUID }
    return await host.assistantScheduleRefusal(
      clientID: clientID, chatGUID: chatGUID, at: now)
  }

  /// The next occurrence, computed and STORED before the send is attempted, so an interrupted
  /// send leaves the row moved on rather than due. Stored after the send, a crash, an
  /// out-of-memory kill or a `replaceProcess()` mid-send would leave the row untouched, and
  /// the next sweep would send the same message to a real person again.
  ///
  /// A schedule that cannot be read still claims the row, so it leaves the due list, and then
  /// fails it with the reason rather than sending: once would be a guess about a series
  /// nobody can read, and a guess that sends to a real person.
  private static func nextOccurrence(
    of record: ScheduledMessage, from now: Date
  ) -> (next: Date?, unreadable: UnreadableSchedule?) {
    do {
      return (try ScheduleInterface.nextOccurrence(after: record, from: now), nil)
    } catch let error as UnreadableSchedule {
      return (nil, error)
    } catch {
      return (nil, nil)
    }
  }

  /// Takes the row for this dispatch, or answers false when it is not this sweep's to send.
  private func claim(_ id: Int64, nextOccurrence next: Date?, at now: Date) async -> Bool {
    do {
      guard try await store.claimForDispatch(id: id, nextOccurrence: next, at: now) else {
        // Canceled, deleted, moved later or already claimed since the batch was read.
        logger.debug(
          "A scheduled message was no longer due when its turn came; not sending it",
          metadata: ["id": .stringConvertible(id)])
        return false
      }
      return true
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
      return false
    }
  }

  /// Sends a claimed row, answering why it failed, or nil when it was sent. One that is
  /// `blocked` fails for that reason without being tried.
  private func attempt(
    _ record: ScheduledMessage, blocked: (any Error)?, next: Date?
  ) async -> String? {
    do {
      if let blocked { throw blocked }
      try await perform(record)
      logger.info(
        "Scheduled message sent",
        metadata: [
          "id": .stringConvertible(record.id ?? 0),
          "type": .string(record.type),
          "next": .string(next.map { "\($0)" } ?? "none"),
        ])
      return nil
    } catch {
      let failure = DiagnosticText.sentence(for: error)
      logger.warning(
        "A scheduled message failed to send",
        metadata: [
          "id": .stringConvertible(record.id ?? 0),
          "error": .string(failure),
        ])
      return failure
    }
  }

  /// Stores the outcome on the row, audits it and announces it.
  private func conclude(
    outcome: ScheduledMessageStatus, of record: ScheduledMessage, id: Int64, failure: String?,
    next: Date?, at now: Date
  ) async {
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
    audit.record(
      Self.auditEvent(outcome: outcome, of: record, id: id, failure: failure, next: next))
    // Clients surface these, and the event names are frozen.
    await events.emit(
      ServerEvent(
        name: outcome == .sent ? .scheduledMessageSent : .scheduledMessageError,
        fullPayload: record.json,
        notificationPayload: record.json
      )
    )
  }

  /// The send is an action the server took on the user's behalf, so the audit log gets it
  /// whichever way it went. The payload stays out, as it does everywhere else.
  private static func auditEvent(
    outcome: ScheduledMessageStatus, of record: ScheduledMessage, id: Int64, failure: String?,
    next: Date?
  ) -> AuditEvent {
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

    guard record.mcpClientID != nil else {
      _ = try await interfaces.sender.sendText(send)
      return
    }
    try await host.sendForAssistant(send) { try await interfaces.sender.sendText(send) }
  }
}
