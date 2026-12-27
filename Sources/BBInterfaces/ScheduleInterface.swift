//  ScheduleInterface
//  Scheduled messages.
//
//  Stored rather than held in memory, and re-read on start: a message scheduled for tomorrow
//  must survive a restart tonight. The current server keeps these in a database too, and a
//  restart there loses the in-flight timers rather than the rows; this reconstructs them.
//
//  Storage and the record type live in `ScheduledMessageRepository`. What is here is this
//  layer's own job: deciding whether what a client sent is acceptable, and telling clients
//  the queue changed. A change is announced here rather than by the route because the app's
//  Scheduled Messages page changes the queue through this type too, and a client watching
//  the socket has to hear about that change as well.
//
//  The three announcements are the reference's, payloads included: `scheduled-message-created`
//  and `-updated` carry the record, `-deleted` carries an ARRAY of records however many went,
//  and a delete is preceded by a `scheduled-message-updated` whose payload is null. The null
//  is odd, and it is sent anyway: a client written against the reference may listen for it.

import BBAppStore
import BBAudit
import BBCore
import BBEvents
import BBPersistence
import BBRouteContract
import BBSerialization
import Foundation
import Logging

package struct ScheduleInterface: Sendable {

  private let store: ScheduledMessageRepository
  /// Where a change to the queue is recorded. Nil in tests; see `AdminInterface.audit`.
  private let audit: (any AuditRecording)?
  /// Where a change to the queue is announced to clients. Nil in tests that do not listen;
  /// the composition root passes the server's bus (`ScheduleEventWiringTests`).
  private let events: EventBus?
  private let logger: Logger

  package init(
    database: AppDatabase,
    audit: (any AuditRecording)? = nil,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.schedule")
  ) {
    self.store = ScheduledMessageRepository(database: database)
    self.audit = audit
    self.events = events
    self.logger = logger
  }

  /// Sends one queue change to every sink. The payload is the same on the socket, push and
  /// webhooks: a scheduled message is no message row, so there is nothing to make lighter.
  private func announce(_ name: EventName, _ payload: JSONValue) async {
    await events?.emit(ServerEvent(name: name, fullPayload: payload))
  }

  /// The audit record for a message queued or re-queued. The payload is never in it: the
  /// chat and the text are message content, and the id is enough to find the row.
  ///
  /// A message an MCP assistant queued also names its token's row id, which the request's
  /// own `mcp.tool_called` record carries too: this record is the one a later
  /// `scheduled_message.failed` is read beside.
  private func auditQueued(
    _ kind: AuditEventKind, _ record: ScheduledMessage, _ summary: String
  ) {
    var metadata: [String: JSONValue] = [
      "type": .string(record.type),
      "scheduled_for": .string(AuditTimestamp.string(from: record.scheduledFor)),
      "recurring": .bool(record.schedule != nil),
    ]
    if let clientID = record.mcpClientID.flatMap({ Int($0) }) {
      metadata["mcp_client_id"] = .int(clientID)
    }
    audit?.record(
      AuditEvent(
        kind: kind,
        subject: .scheduledMessage(record.id ?? 0),
        summary: summary,
        metadata: metadata
      ))
  }

  /// Spelled here as well so callers that already speak in terms of this interface do not
  /// have to learn a second name for the same three words.
  package typealias Status = ScheduledMessageStatus

  /// Every scheduled message, soonest first. The wire projection is `ScheduledMessage.json`.
  package func list(status: Status? = nil) async throws -> [ScheduledMessage] {
    try await store.all(status: status)
  }

  package func find(id: Int64) async throws -> ScheduledMessage {
    guard let record = try await store.find(id: id) else {
      throw InterfaceError.notFound("no scheduled message with id \(id)")
    }
    return record
  }

  /// The chat and the text a stored message will be sent with. Nil for a payload with
  /// neither, which the scheduler refuses when it is due.
  package static func content(
    of record: ScheduledMessage
  ) -> (chatGUID: String, message: String)? {
    guard let payload = try? JSONValue.parse(record.payload),
      let chat = payload["chatGuid"]?.stringValue, let message = payload["message"]?.stringValue
    else { return nil }
    return (chat, message)
  }

  // MARK: - What a caller asks for

  /// What is sent when the time comes.
  ///
  /// Stored VERBATIM and echoed back by every read, so a v1 client's own keys survive the
  /// round trip: that is why this wraps the fields rather than modeling them. The typed
  /// initializer is for a caller with nothing extra to carry, which is the app.
  package struct Payload: Sendable, Equatable {
    let fields: [String: JSONValue]

    /// How the message is sent, in the payload's own spelling.
    package enum Method: String, Sendable {
      case appleScript = "apple-script"
      case privateAPI = "private-api"
    }

    package init(chatGUID: String, message: String, method: Method) {
      fields = [
        "chatGuid": .string(chatGUID),
        "message": .string(message),
        "method": .string(method.rawValue),
      ]
    }

    /// A v1 body's `payload`, kept whole. Anything but an object reads as no fields, which
    /// `validate(payload:)` refuses with the reference's sentence, exactly as it refused the
    /// raw value.
    init(v1 value: JSONValue) {
      if case .object(let fields) = value { self.fields = fields } else { fields = [:] }
    }

    var json: JSONValue { .object(fields) }
  }

  /// When a message repeats.
  ///
  /// Wraps what is stored rather than modeling it, for the reason `Payload` does: a v1
  /// body's `schedule` is stored as it was sent and read back as it was sent, including keys
  /// and `type`s this server does not interpret, and including an explicit `null`.
  package struct Recurrence: Sendable, Equatable {
    let value: JSONValue

    /// - Parameters:
    ///   - interval: the unit; a `RecurrenceInterval`, so a spelling the sender cannot
    ///     repeat on cannot be built here.
    ///   - every: how many of them between sends; at least 1.
    package init(_ interval: RecurrenceInterval, every: Int) {
      self.init(Repeats(interval, every: every))
    }

    package init(_ repeats: Repeats) {
      var fields: [String: JSONValue] = [
        "type": .string("recurring"),
        "intervalType": .string(repeats.interval.rawValue),
        "interval": .int64(Int64(repeats.every)),
      ]
      if let end = repeats.endsAt {
        fields[ScheduleInterface.endKey] = .int64(end.epochMilliseconds)
      }
      value = .object(fields)
    }

    init(v1 value: JSONValue) { self.value = value }
  }

  /// A message to schedule.
  package struct NewMessage: Sendable, Equatable {
    /// `send-message` is the only type that is ever performed; see `ScheduledMessageService`.
    package var type: String
    package var payload: Payload
    package var scheduledFor: Date
    package var schedule: Recurrence?
    /// The row id of the MCP access token whose assistant asked for this message, nil for a
    /// person or a client. See `ScheduledMessage.mcpClientID`.
    package var mcpClientID: String?

    package init(
      type: String = "send-message", payload: Payload, scheduledFor: Date,
      schedule: Recurrence? = nil, mcpClientID: String? = nil
    ) {
      self.type = type
      self.payload = payload
      self.scheduledFor = scheduledFor
      self.schedule = schedule
      self.mcpClientID = mcpClientID
    }

    /// A `POST /message/schedule` body, refused in the order and with the sentences the
    /// route has always used: the payload, then the schedule, then the date. A date in the
    /// past is `create`'s refusal, because it holds for every caller.
    ///
    /// Read through the route's declared fields (`ScheduleCreateInput`), whose rules the
    /// validation stage has already run.
    package init(v1 values: RequestValues) throws {
      guard let payload = try values.read(ScheduleCreateInput.payload), case .object = payload
      else {
        throw InterfaceError.invalidRequest("`payload` is required and must be an object")
      }
      try ScheduleInterface.validate(payload: payload)
      let schedule = try values.read(ScheduleCreateInput.schedule)
      try ScheduleInterface.validate(schedule: schedule)
      // Read as the validator's `numeric` reads it: a string of digits passes there, and
      // refusing it here as "required" contradicted the rule it had just passed.
      guard let scheduledFor = try values.read(ScheduleCreateInput.scheduledFor) else {
        throw InterfaceError.invalidRequest("`scheduledFor` is required, as epoch milliseconds")
      }
      self.init(
        type: try values.read(ScheduleCreateInput.type) ?? "send-message",
        payload: Payload(v1: payload),
        scheduledFor: scheduledFor,
        schedule: schedule.map(Recurrence.init(v1:))
      )
    }
  }

  /// What to change about a pending message. A nil field is left as it is.
  package struct Change: Sendable, Equatable {
    package var payload: Payload?
    package var scheduledFor: Date?
    /// `.some(nil)` takes the recurrence away, making the message a one-shot.
    package var schedule: Recurrence??

    package init(
      payload: Payload? = nil, scheduledFor: Date? = nil, schedule: Recurrence?? = nil
    ) {
      self.payload = payload
      self.scheduledFor = scheduledFor
      self.schedule = schedule
    }

    /// A `PUT /message/schedule/:id` body, read through `ScheduleUpdateInput`. Nothing is
    /// refused here: `update` reads the stored message first, so a change to a message that
    /// does not exist is a 404 whatever else is wrong with it.
    package init(v1 values: RequestValues) throws {
      self.init(
        payload: try values.read(ScheduleUpdateInput.payload).map(Payload.init(v1:)),
        scheduledFor: try values.read(ScheduleUpdateInput.scheduledFor),
        schedule: try values.read(ScheduleUpdateInput.schedule).map {
          $0.isNull ? nil : Recurrence(v1: $0)
        }
      )
    }
  }

  // MARK: - Writing

  package func create(_ message: NewMessage) async throws -> ScheduledMessage {
    try Self.validate(payload: message.payload.json)
    try Self.validate(schedule: message.schedule?.value)
    let scheduledFor = message.scheduledFor
    // Rejected rather than sent immediately. A client whose clock is wrong would otherwise
    // fire off a message the user meant for next week, and there is no way to recall it.
    guard scheduledFor > Date() else {
      throw InterfaceError.invalidRequest("`scheduledFor` is in the past")
    }
    try Self.validateEnd(of: message.schedule?.value, startingAt: scheduledFor)

    let record = ScheduledMessage(
      id: nil,
      type: message.type,
      payload: try message.payload.json.serialize(),
      scheduledFor: scheduledFor,
      schedule: try message.schedule.map { try $0.value.serialize() },
      status: Status.pending.rawValue,
      error: nil,
      sentAt: nil,
      createdAt: Date(),
      // The series counts from the date it was made for. See `firstScheduledFor`.
      firstScheduledFor: scheduledFor,
      mcpClientID: message.mcpClientID
    )
    let inserted = try await store.insert(record)
    // The id and the dates only: the payload carries the chat and the text.
    logger.info(
      "Scheduled message created",
      metadata: [
        "id": .stringConvertible(inserted.id ?? 0),
        "type": .string(inserted.type),
        "scheduledFor": .string("\(scheduledFor)"),
        "recurring": .stringConvertible(inserted.schedule != nil),
      ])
    auditQueued(
      .scheduledMessageCreated, inserted, "Scheduled message \(inserted.id ?? 0) was queued.")
    await announce(.scheduledMessageCreated, inserted.json)
    return inserted
  }

  package func update(id: Int64, _ change: Change) async throws -> ScheduledMessage {
    guard var record = try await store.find(id: id) else {
      throw InterfaceError.notFound("no scheduled message with id \(id)")
    }
    // Only a pending message can be rescheduled: one already sent cannot be unsent, and
    // silently accepting the edit would leave the client showing a future send that will
    // never happen.
    guard record.status == Status.pending.rawValue else {
      throw InterfaceError.invalidRequest(
        "scheduled message \(id) is \(record.status) and cannot be changed")
    }

    if let payload = change.payload {
      try Self.validate(payload: payload.json)
      record.payload = try payload.json.serialize()
      // New words are whoever wrote them: a person who rewrites an assistant's message
      // makes it theirs, and the scheduler stops asking about the token.
      record.mcpClientID = nil
    }
    if let when = change.scheduledFor {
      guard when > Date() else {
        throw InterfaceError.invalidRequest("`scheduledFor` is in the past")
      }
      record.scheduledFor = when
      // A reschedule starts the series over from the new date: "monthly from the 15th"
      // moved to the 1st should count from the 1st, not keep landing on the 15th.
      record.firstScheduledFor = when
    }
    if let schedule = change.schedule {
      try Self.validate(schedule: schedule?.value)
      record.schedule = try schedule.map {
        try Self.keepingEnd(of: record.schedule, in: $0.value).serialize()
      }
    }
    try Self.validateEnd(
      of: record.schedule.flatMap { try? JSONValue.parse($0) }, startingAt: record.scheduledFor)

    let updated = record
    try await store.update(updated)
    logger.info(
      "Scheduled message updated",
      metadata: [
        "id": .stringConvertible(id),
        "scheduledFor": .string("\(updated.scheduledFor)"),
        "recurring": .stringConvertible(updated.schedule != nil),
      ])
    auditQueued(.scheduledMessageUpdated, updated, "Scheduled message \(id) was changed.")
    await announce(.scheduledMessageUpdated, updated.json)
    return updated
  }

  // MARK: - What a schedule has to say

  /// The fields the reference's scheduled-message validator requires inside `payload`.
  static func validate(payload: JSONValue) throws {
    let missing = ["chatGuid", "message", "method"].filter { !payload[$0].isTruthy }
    guard missing.isEmpty else {
      throw InterfaceError.invalidRequest(
        "Missing required payload fields: \(missing.joined(separator: ", "))")
    }
  }

  /// The recurrence rules, in the reference's own order and wording.
  ///
  /// **This is the half that decided whether a series ever repeated.** The declarative layer
  /// checks that `schedule` is an object and stops there, so an `intervalType` of `"dialy"`
  /// was stored, was not an interval the sender knew when the send fired, and the message
  /// went out ONCE while every client went on showing it as recurring. Nothing logged it: to
  /// the service, a schedule with no next occurrence was a schedule that had ended. The check
  /// below reads `RecurrenceInterval`, the enum `nextOccurrence` repeats on, so what is
  /// accepted here and what can be repeated are one list.
  ///
  /// A `type` this server does not know is deliberately NOT refused. The reference accepts
  /// any string there and only treats `recurring` specially, so refusing anything else would
  /// be stricter than the server this one is replacing — the one direction that can break a
  /// client that works today.
  static func validate(schedule: JSONValue?) throws {
    guard let schedule, !schedule.isNull else { return }
    guard schedule["type"].isTruthy else {
      throw InterfaceError.invalidRequest("Schedule Type is required")
    }

    let interval = schedule["interval"]
    let intervalType = schedule["intervalType"]

    if schedule["type"]?.stringValue == "recurring" {
      guard intervalType.isTruthy, interval.isTruthy else {
        throw InterfaceError.invalidRequest(
          "Recurring schedule requires intervalType and interval")
      }
    }

    if interval.isTruthy {
      guard let value = interval?.numberValue, value.isFinite else {
        throw InterfaceError.invalidRequest("Schedule interval must be a number")
      }
      guard value >= 1 else {
        throw InterfaceError.invalidRequest("Schedule interval must be greater than 0")
      }
      guard value.rounded(.towardZero) == value,
        value <= Double(Self.maximumRecurrenceInterval)
      else {
        throw InterfaceError.invalidRequest(
          "Schedule interval must be a whole number up to \(Self.maximumRecurrenceInterval)")
      }
    }

    if intervalType.isTruthy {
      guard let raw = intervalType?.stringValue, RecurrenceInterval(rawValue: raw) != nil
      else {
        let names = RecurrenceInterval.allCases.map(\.rawValue).joined(separator: ", ")
        throw InterfaceError.invalidRequest("Schedule intervalType must be one of: \(names)")
      }
    }
  }

  package func delete(id: Int64) async throws {
    guard let removed = try await store.delete(id: id) else {
      throw InterfaceError.notFound("no scheduled message with id \(id)")
    }
    logger.info("Scheduled message deleted", metadata: ["id": .stringConvertible(id)])
    audit?.record(
      AuditEvent(
        kind: .scheduledMessageDeleted, subject: .scheduledMessage(id),
        summary: "Scheduled message \(id) was removed."))
    // The null update first, then the deletion as an array of one; see the header.
    await announce(.scheduledMessageUpdated, .null)
    await announce(.scheduledMessageDeleted, .array([removed.json]))
  }

  /// Clears the history: everything sent, canceled or failed. Returns how many went.
  ///
  /// A pending message is untouched, whichever way it is pending: a one-shot waiting for
  /// its time, or a recurring one between occurrences. Nothing here can stop a send.
  package func clearFinished() async throws -> Int {
    let removed = try await store.deleteFinished()
    logger.info(
      "Cleared finished scheduled messages",
      metadata: ["removed": .stringConvertible(removed.count)])
    if !removed.isEmpty {
      audit?.record(
        AuditEvent(
          kind: .scheduledMessageDeleted,
          summary: "\(removed.count) finished scheduled messages were cleared.",
          metadata: ["count": .int(removed.count)]))
      // No v1 route clears history, so this is the app's button alone. It is still a
      // deletion a socket client should hear about, in the shape a deletion has.
      await announce(.scheduledMessageDeleted, .array(removed.map(\.json)))
    }
    return removed.count
  }
}
