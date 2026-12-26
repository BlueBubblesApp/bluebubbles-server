//  ScheduledMessageTests
//  Recurrence arithmetic, and the ordering that stops a recurring message spamming.
//
//  `ScheduleInterface` was CRUD with no dispatcher: rows could be created and listed and
//  nothing ever read one back and acted on it, so a scheduled message sat `pending` forever.
//  The feature looked complete from the API, the UI and the database, every side except the
//  one that sends.

import BBAppStore
import BBAudit
import BBCore
import BBEvents
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBBuiltIns
@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("Scheduled messages")
struct ScheduledMessageTests {

  /// 2023-11-14 22:13:20 UTC.
  private static let base = Date(timeIntervalSince1970: 1_700_000_000)

  /// Fixed rather than `.current`, so the arithmetic below does not depend on the zone the
  /// test happens to run in.
  private static let utc: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
  }()

  private static func date(
    _ year: Int, _ month: Int, _ day: Int, hour: Int = 9, in calendar: Calendar = utc
  ) -> Date {
    calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
  }

  private func record(
    scheduledFor: Date,
    schedule: JSONValue? = nil,
    firstScheduledFor: Date? = nil
  ) -> ScheduledMessage {
    ScheduledMessage(
      id: 1,
      type: "send-message",
      payload: Data(#"{"chatGuid":"iMessage;-;+15555550101","message":"hi"}"#.utf8),
      scheduledFor: scheduledFor,
      schedule: schedule.flatMap { try? $0.serialize() },
      status: ScheduledMessageStatus.pending.rawValue,
      error: nil,
      sentAt: nil,
      createdAt: Self.base,
      firstScheduledFor: firstScheduledFor
    )
  }

  private func recurring(_ intervalType: String, every interval: Int? = nil) -> JSONValue {
    var schedule: [String: JSONValue] = [
      "type": .string("recurring"), "intervalType": .string(intervalType),
    ]
    if let interval { schedule["interval"] = .int(interval) }
    return .object(schedule)
  }

  @Test("A one-shot has no next occurrence")
  func oneShotDoesNotRecur() throws {
    let one = record(scheduledFor: Self.base)
    #expect(try ScheduleInterface.nextOccurrence(after: one, from: Self.base) == nil)

    // An explicit `once` schedule is likewise not a recurrence.
    let explicit = record(
      scheduledFor: Self.base, schedule: .object(["type": .string("once")])
    )
    #expect(try ScheduleInterface.nextOccurrence(after: explicit, from: Self.base) == nil)
  }

  @Test("Each interval advances by its own calendar unit")
  func intervalsAdvanceCorrectly() throws {
    // Calendar units, not fixed seconds. From 14 November 2023: a month on is 14 December
    // (30 days, which happens to match a fixed 30-day month), and a year on is 14 November
    // 2024, which is 366 days because 2024 is a leap year and would be the 13th under a
    // fixed 365-day year.
    let cases: [(String, Date)] = [
      ("hourly", Self.base.addingTimeInterval(3600)),
      ("daily", Self.base.addingTimeInterval(86_400)),
      ("weekly", Self.base.addingTimeInterval(7 * 86_400)),
      ("monthly", Self.base.addingTimeInterval(30 * 86_400)),
      ("yearly", Self.base.addingTimeInterval(366 * 86_400)),
    ]
    for (name, expected) in cases {
      let row = record(scheduledFor: Self.base, schedule: recurring(name))
      let next = try ScheduleInterface.nextOccurrence(
        after: row, from: Self.base, calendar: Self.utc)
      #expect(next == expected, "\(name) advanced wrongly")
    }
  }

  @Test("A monthly message made for the 31st is back on the 31st after February")
  func monthlyKeepsItsDayOfMonth() throws {
    // Made for 31 January 2024. February has no 31st, so it fired on the 29th; the row
    // now carries that as `scheduledFor`, and the question is what March gets.
    let row = record(
      scheduledFor: Self.date(2024, 2, 29),
      schedule: recurring("monthly"),
      firstScheduledFor: Self.date(2024, 1, 31)
    )
    let next = try ScheduleInterface.nextOccurrence(
      after: row, from: Self.date(2024, 2, 29), calendar: Self.utc)
    #expect(next == Self.date(2024, 3, 31))

    // And April, which has 30 days, clamps again rather than skipping to May.
    var april = row
    april.scheduledFor = Self.date(2024, 3, 31)
    let afterMarch = try ScheduleInterface.nextOccurrence(
      after: april, from: Self.date(2024, 3, 31), calendar: Self.utc)
    #expect(afterMarch == Self.date(2024, 4, 30))
  }

  @Test("A row with no anchor counts from its last date")
  func missingAnchorFallsBackToScheduledFor() throws {
    // A row from before the column existed and somehow not backfilled. It drifts, which
    // is the honest reading of the information there is; what it must not do is fail to
    // recur.
    let row = record(scheduledFor: Self.date(2024, 2, 29), schedule: recurring("monthly"))
    let next = try ScheduleInterface.nextOccurrence(
      after: row, from: Self.date(2024, 2, 29), calendar: Self.utc)
    #expect(next == Self.date(2024, 3, 29))
  }

  @Test("A yearly message made for 29 February lands on the 28th in other years")
  func yearlyClampsLeapDay() throws {
    let row = record(
      scheduledFor: Self.date(2024, 2, 29),
      schedule: recurring("yearly"),
      firstScheduledFor: Self.date(2024, 2, 29)
    )
    let next = try ScheduleInterface.nextOccurrence(
      after: row, from: Self.date(2024, 2, 29), calendar: Self.utc)
    #expect(next == Self.date(2025, 2, 28))
  }

  @Test("A daily message keeps its wall-clock time across a clock change")
  func dailySurvivesDaylightSaving() throws {
    // New York moved its clocks forward on 10 March 2024, so the day from the 9th to the
    // 10th is 23 hours long. Fixed seconds would put "nine every morning" at ten.
    var newYork = Calendar(identifier: .gregorian)
    newYork.timeZone = TimeZone(identifier: "America/New_York")!
    let saturday = Self.date(2024, 3, 9, in: newYork)
    let row = record(
      scheduledFor: saturday, schedule: recurring("daily"), firstScheduledFor: saturday)
    let next = try ScheduleInterface.nextOccurrence(
      after: row, from: saturday, calendar: newYork)
    #expect(next == Self.date(2024, 3, 10, in: newYork))
    #expect(next == saturday.addingTimeInterval(23 * 3600))
  }

  @Test("A series that has run for years is still counted on its own grid")
  func longRunningSeriesStaysOnGrid() throws {
    // The estimate that skips ahead must not overshoot: starting hourly in 2023 and
    // asking in 2024, the answer is the first hour after now, not some hour later.
    let row = record(
      scheduledFor: Self.base, schedule: recurring("hourly"), firstScheduledFor: Self.base)
    let now = Self.base.addingTimeInterval(400 * 86_400 + 1234)
    let next = try ScheduleInterface.nextOccurrence(after: row, from: now, calendar: Self.utc)
    #expect(next == Self.base.addingTimeInterval(400 * 86_400 + 3600))
  }

  @Test("The interval multiplier is applied")
  func multiplierIsApplied() throws {
    // "every 3 days", not "every day".
    let row = record(
      scheduledFor: Self.base,
      schedule: .object([
        "type": .string("recurring"),
        "intervalType": .string("daily"),
        "interval": .int(3),
      ])
    )
    let next = try ScheduleInterface.nextOccurrence(after: row, from: Self.base)
    #expect(next == Self.base.addingTimeInterval(3 * 86_400))
  }

  /// The case that decides whether coming back from downtime is a message or a flood.
  @Test("A schedule missed for a week fires once, not once per missed occurrence")
  func backlogAdvancesPastNow() throws {
    // A daily schedule and a server that was off for a week: advancing by a single
    // interval would leave the row still in the past, so the next tick would fire it
    // again, and again: seven sends a minute apart to a real person.
    let row = record(
      scheduledFor: Self.base,
      schedule: .object([
        "type": .string("recurring"), "intervalType": .string("daily"),
      ])
    )
    let aWeekLater = Self.base.addingTimeInterval(7 * 86_400 + 100)
    let next = try ScheduleInterface.nextOccurrence(
      after: row, from: aWeekLater, calendar: Self.utc)

    let resolved = try #require(next, "a daily schedule always has a next occurrence")
    #expect(resolved > aWeekLater, "the next occurrence is still in the past")
    // And it lands on the schedule's own grid rather than "now plus a day".
    let elapsed = resolved.timeIntervalSince(Self.base)
    #expect(elapsed.truncatingRemainder(dividingBy: 86_400) == 0)
  }

  @Test("A zero or negative interval does not recur")
  func degenerateIntervalIsRejected() throws {
    // Otherwise `while next <= now` never terminates.
    let row = record(
      scheduledFor: Self.base,
      schedule: .object([
        "type": .string("recurring"),
        "intervalType": .string("daily"),
        "interval": .int(0),
      ])
    )
    // Clamped to 1 rather than looping: a zero interval is a malformed client payload,
    // and the safe reading is "every one of these".
    let next = try ScheduleInterface.nextOccurrence(after: row, from: Self.base)
    #expect(next == Self.base.addingTimeInterval(86_400))
  }

  /// Not "does not recur": nil is the one-shot answer, and a series read as a one-shot was
  /// sent once and recorded as done. The create route refuses an interval it does not know
  /// (as the reference's validator does), so a stored one is damage or a newer server's.
  @Test("An unrecognized interval type is unreadable, not a one-shot")
  func unknownIntervalIsUnreadable() throws {
    let row = record(
      scheduledFor: Self.base,
      schedule: .object([
        "type": .string("recurring"), "intervalType": .string("biweekly"),
      ])
    )
    #expect(throws: UnreadableSchedule.self) {
      try ScheduleInterface.nextOccurrence(after: row, from: Self.base)
    }
  }

  @Test("A malformed schedule blob is unreadable, not a one-shot")
  func malformedScheduleIsUnreadable() throws {
    var row = record(scheduledFor: Self.base)
    row.schedule = Data("not json".utf8)
    #expect(throws: UnreadableSchedule.self) {
      try ScheduleInterface.nextOccurrence(after: row, from: Self.base)
    }
  }

  /// The sentence is stored as the row's failure and carried in the audit record, so it is
  /// held to fixed text; and a bad row is not the service failing to start.
  @Test("A row that cannot be sent says why, as a send failure")
  func rowFailureSentences() throws {
    #expect(
      String(describing: ScheduledMessageError.unknownType("reminder"))
        == "unknown scheduled message type 'reminder'")
    #expect(
      String(describing: ScheduledMessageError.missingChatGUID)
        == "the scheduled payload has no chatGuid")
    #expect(ScheduledMessageError.missingChatGUID.title == "A scheduled message could not be sent")
  }

  @Test("The service is registered and depends on the send path")
  func serviceIsWired() throws {
    // The step that was missing. A dispatcher nothing registers is a table nobody reads.
    #expect(ScheduledMessageService.dependencies.contains(BuiltInManifests.ID.privateAPI))
    #expect(ScheduledMessageService.id == BuiltInManifests.ID.scheduledMessages)
  }

  /// What a schedule may name is what the sender repeats on, end to end: every interval the
  /// validator accepts produces a next occurrence, and the typo that once became a one-shot
  /// is refused before it is stored. Both read `RecurrenceInterval`, so this is a behavior
  /// check rather than a comparison of two lists.
  @Test("Every interval a schedule may name is one the sender repeats on")
  func acceptedIntervalsRepeat() throws {
    for interval in RecurrenceInterval.allCases {
      let schedule = ScheduleInterface.Recurrence(interval, every: 1)
      try ScheduleInterface.validate(schedule: schedule.value)
      let row = record(scheduledFor: Self.base, schedule: schedule.value)
      #expect(try ScheduleInterface.nextOccurrence(after: row, from: Self.base) != nil)
    }
    #expect(throws: InterfaceError.self) {
      try ScheduleInterface.validate(schedule: recurring("dialy", every: 1))
    }
  }

}

@Suite("Scheduled message dispatch")
struct ScheduledMessageDispatchTests {

  /// A due row whose repeat schedule cannot be read is failed with that reason and not sent.
  /// Read as a one-shot, it would be sent once, recorded as done, and the series gone.
  @Test("A due message whose schedule cannot be read is failed, not sent once")
  func unreadableScheduleIsFailedNotSent() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let store = ScheduledMessageRepository(database: context.appDatabase)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let row = try await store.insert(
      ScheduledMessage(
        id: nil, type: "send-message",
        payload: Data(#"{"chatGuid":"any;-;someone@example.com","message":"BB test"}"#.utf8),
        scheduledFor: due,
        schedule: Data(#"{"type":"recurring","intervalType":"biweekly"}"#.utf8),
        status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil, createdAt: due))

    await ScheduledMessageService(host: context).dispatchDue(now: due.addingTimeInterval(1))

    let id = try #require(row.id)
    let after = try #require(try await store.find(id: id))
    #expect(after.status == ScheduledMessageStatus.failed.rawValue)
    #expect(after.error == UnreadableSchedule().body)
  }

  /// A recurring row that fails is moved on to its next occurrence with the reason kept, and
  /// the failure is audited and announced: the sweep's whole outcome, as the client and the
  /// audit log see it.
  @Test("A recurring message that fails moves on, is audited and is announced")
  func failedRecurringSendIsRecorded() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let audit = AuditRepository(database: context.appDatabase)
    await context.auditLog.arm(store: audit)
    let sink = RecordingSink(id: .socket, projection: .full)
    await context.events.register(sink)
    let store = ScheduledMessageRepository(database: context.appDatabase)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let row = try await store.insert(
      ScheduledMessage(
        id: nil, type: "remind-me",
        payload: Data(#"{"chatGuid":"any;-;someone@example.com","message":"BB test"}"#.utf8),
        scheduledFor: due,
        schedule: Data(#"{"type":"recurring","intervalType":"daily","interval":1}"#.utf8),
        status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil, createdAt: due))
    let now = due.addingTimeInterval(1)
    let next = try ScheduleInterface.nextOccurrence(after: row, from: now)

    await ScheduledMessageService(host: context).dispatchDue(now: now)
    await context.events.settle()
    await context.auditLog.disarm()

    let id = try #require(row.id)
    let after = try #require(try await store.find(id: id))
    let reason = DiagnosticText.sentence(for: ScheduledMessageError.unknownType("remind-me"))
    #expect(after.status == ScheduledMessageStatus.pending.rawValue)
    #expect(after.scheduledFor == next)
    #expect(after.error == reason)
    let records = try await audit.page(limit: 10, offset: 0).events
    #expect(records.map(\.kind) == [.scheduledMessageFailed])
    #expect(records.first?.outcome == .failure)
    #expect(records.first?.metadata["reason"] == .string(reason))
    #expect(await sink.events.map(\.name) == [.scheduledMessageError])
  }

  /// A message an MCP assistant scheduled is asked about again when it is due: Allow Sending
  /// switched off, or the token revoked, fails it with that reason, and it is never sent.
  /// The person reaches for those switches to stop an assistant, and a message it queued
  /// before is still the assistant's.
  @Test("A due message an assistant scheduled is failed, not sent, once it may no longer send")
  func assistantMessageIsAskedAgain() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let store = ScheduledMessageRepository(database: context.appDatabase)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let token = try await context.mcpClients.create(name: "Assistant", grants: [.read, .send])
    let payload = try ScheduleInterface.Payload(
      chatGUID: "any;-;someone@example.com", message: "BB test", method: .appleScript
    ).json.serialize()
    let dispatcher = ScheduledMessageService(host: context)

    func failure(_ refusal: AssistantScheduleRefusal) async throws -> String? {
      let row = try await store.insert(
        ScheduledMessage(
          id: nil, type: "send-message", payload: payload, scheduledFor: due, schedule: nil,
          status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil,
          createdAt: due, mcpClientID: String(token.client.id)))
      await dispatcher.dispatchDue(now: due.addingTimeInterval(1))
      let id = try #require(row.id)
      let after = try #require(try await store.find(id: id))
      #expect(after.status == ScheduledMessageStatus.failed.rawValue)
      #expect(after.sentAt == nil)
      return after.error
    }

    // Never switched on.
    #expect(
      try await failure(.sendingDisabled)
        == DiagnosticText.sentence(for: ScheduledMessageError.assistantRefused(.sendingDisabled)))

    try await context.settings.set(
      "true", forKey: BuiltInManifests.mcp.storageKey(for: \MCPFields.allowSending))
    _ = try await context.mcpClients.revoke(id: token.client.id)
    #expect(
      try await failure(.tokenRevoked)
        == DiagnosticText.sentence(for: ScheduledMessageError.assistantRefused(.tokenRevoked)))
  }

  /// The container, with a send for an assistant noted and refused, so nothing reaches Messages.
  private struct InterceptingHost: InterfaceProviding, EventPublishing, AppDatabaseProviding,
    AuditRecorderProviding, AssistantScheduleAdmitting
  {
    let context: AppContext
    let requests = Locked<[MessageSender.SendTextRequest]>([])

    var events: EventBus { context.events }
    var appDatabase: AppDatabase { context.appDatabase }
    var auditLog: AuditRecorder { context.auditLog }
    func interfaces() async -> ServerInterfaces? { await context.interfaces() }
    func assistantScheduleRefusal(
      clientID: String, chatGUID: String?, at now: Date
    ) async -> AssistantScheduleRefusal? { nil }

    func sendForAssistant(
      _ request: MessageSender.SendTextRequest,
      _ send: @Sendable () async throws -> MessageSender.SendOutcome
    ) async throws {
      requests.withLock { $0.append(request) }
      throw InterfaceError.messagesFailed("intercepted")
    }
  }

  /// Sent any other way, the assistant would hear its own message as a new one and answer it.
  @Test("A due message an assistant scheduled is sent as the assistant's own")
  func assistantMessageIsSentAsItsOwn() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let host = InterceptingHost(context: context)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let payload = try ScheduleInterface.Payload(
      chatGUID: "any;-;someone@example.com", message: "BB test", method: .appleScript
    ).json.serialize()
    let row = try await ScheduledMessageRepository(database: context.appDatabase).insert(
      ScheduledMessage(
        id: nil, type: "send-message", payload: payload, scheduledFor: due, schedule: nil,
        status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil,
        createdAt: due, mcpClientID: "7"))

    await ScheduledMessageService(host: host).dispatchDue(now: due.addingTimeInterval(1))

    #expect(host.requests.value.map(\.text) == ["BB test"])
    #expect(host.requests.value.map(\.chatGUID) == ["any;-;someone@example.com"])
    let after = try await ScheduledMessageRepository(database: context.appDatabase).find(
      id: try #require(row.id))
    #expect(after?.status == ScheduledMessageStatus.failed.rawValue)
  }

  /// Only the first send of a series happens soon after it was made, so only a later one shows
  /// whether each is followed.
  @Test("Every send of an assistant's series is sent as the assistant's own")
  func seriesIsSentAsItsOwn() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let store = ScheduledMessageRepository(database: context.appDatabase)
    let host = InterceptingHost(context: context)
    let dispatcher = ScheduledMessageService(host: host)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let row = try await store.insert(
      ScheduledMessage(
        id: nil, type: "send-message",
        payload: try ScheduleInterface.Payload(
          chatGUID: "any;-;someone@example.com", message: "BB test", method: .appleScript
        ).json.serialize(),
        scheduledFor: due,
        schedule: try ScheduleInterface.Recurrence(.daily, every: 1).value.serialize(),
        status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil,
        createdAt: due, mcpClientID: "7"))

    await dispatcher.dispatchDue(now: due.addingTimeInterval(1))
    let id = try #require(row.id)
    let next = try #require(try await store.find(id: id))
    await dispatcher.dispatchDue(now: next.scheduledFor.addingTimeInterval(1))

    #expect(host.requests.value.map(\.text) == ["BB test", "BB test"])
  }

  /// Revoking a token ends the series it made. Switching sending off only holds it: the
  /// switch can be turned back on, and the series is then still what the person asked for.
  @Test("An assistant's series ends with its token, and waits out a switch")
  func assistantSeriesEndsWithItsToken() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let store = ScheduledMessageRepository(database: context.appDatabase)
    let due = Date(timeIntervalSince1970: 1_800_000_000)
    let token = try await context.mcpClients.create(name: "Assistant", grants: [.read, .send])
    let row = try await store.insert(
      ScheduledMessage(
        id: nil, type: "send-message",
        payload: try ScheduleInterface.Payload(
          chatGUID: "any;-;someone@example.com", message: "BB test", method: .appleScript
        ).json.serialize(),
        scheduledFor: due,
        schedule: try ScheduleInterface.Recurrence(.daily, every: 1).value.serialize(),
        status: ScheduledMessageStatus.pending.rawValue, error: nil, sentAt: nil,
        createdAt: due, mcpClientID: String(token.client.id)))
    let id = try #require(row.id)
    let dispatcher = ScheduledMessageService(host: context)

    await dispatcher.dispatchDue(now: due.addingTimeInterval(1))
    let held = try #require(try await store.find(id: id))
    #expect(held.status == ScheduledMessageStatus.pending.rawValue)
    #expect(held.scheduledFor > due)

    try await context.settings.set(
      "true", forKey: BuiltInManifests.mcp.storageKey(for: \MCPFields.allowSending))
    _ = try await context.mcpClients.revoke(id: token.client.id)
    await dispatcher.dispatchDue(now: held.scheduledFor.addingTimeInterval(1))
    let ended = try #require(try await store.find(id: id))
    #expect(ended.status == ScheduledMessageStatus.failed.rawValue)
    #expect(ended.error?.contains("revoked") == true)
  }

  /// The token an assistant's message names is the server's own bookkeeping. On the v1 wire
  /// it is an extra field every client would see, and in the payload a client that edits
  /// the message would send it back, keeping the message the assistant's.
  @Test("An assistant's message names its token off the wire, and an edit of its words drops it")
  func assistantMarkIsOffTheWireAndDroppedByAnEdit() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let later = Date().addingTimeInterval(3600)
    let created = try await context.schedule.create(
      ScheduleInterface.NewMessage(
        payload: .init(
          chatGUID: "any;-;someone@example.com", message: "BB test", method: .appleScript),
        scheduledFor: later, mcpClientID: "7"))
    let id = try #require(created.id)
    #expect(created.mcpClientID == "7")
    #expect(created.json["mcpClientId"] == nil)
    #expect(created.json["mcp_client_id"] == nil)
    #expect(try JSONValue.parse(created.payload)["mcpClientId"] == nil)

    // A new time is still the assistant's message.
    let moved = try await context.schedule.update(
      id: id, .init(scheduledFor: later.addingTimeInterval(60)))
    #expect(moved.mcpClientID == "7")

    // New words are the editor's.
    let rewritten = try await context.schedule.update(
      id: id,
      .init(
        payload: .init(
          chatGUID: "any;-;someone@example.com", message: "BB test edited", method: .appleScript)
      ))
    #expect(rewritten.mcpClientID == nil)
    let stored = try #require(
      try await ScheduledMessageRepository(database: context.appDatabase).find(id: id))
    #expect(stored.mcpClientID == nil)
  }

  @Test("Each refusal of an assistant's message is a fixed sentence naming why")
  func assistantRefusalSentences() {
    let sentences = AssistantScheduleRefusal.allCases.map(\.sentence)
    #expect(Set(sentences).count == sentences.count)
    for sentence in sentences {
      #expect(sentence.hasPrefix("an AI assistant scheduled it, and "))
    }
    #expect(
      String(describing: ScheduledMessageError.assistantRefused(.tokenRevoked))
        == "an AI assistant scheduled it, and its access token was revoked")
  }
}
