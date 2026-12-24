//  ScheduleEndTests
//  A series that ends: when its last send is, what is refused, and what an edit keeps.
//
//  The case that matters most is the edit. A shipped client rewrites the whole schedule and
//  does not know `endsAt`, so a series would silently go on forever the first time somebody
//  corrected its text from their phone.

import BBAppStore
import BBCore
import BBPersistence
import Foundation
import Testing

@testable import BBInterfaces

@Suite("The end of a repeating message")
struct ScheduleEndTests {

  private static let start = Date(
    timeIntervalSince1970: (Date().timeIntervalSince1970 + 3_600).rounded())
  private static let day: TimeInterval = 86_400

  private static func daily(_ end: JSONValue? = nil) -> JSONValue {
    var fields: [String: JSONValue] = [
      "type": .string("recurring"), "intervalType": .string("daily"), "interval": .int(1),
    ]
    fields["endsAt"] = end
    return .object(fields)
  }

  private static func milliseconds(_ date: Date) -> JSONValue {
    .int64(Int64(date.timeIntervalSince1970 * 1_000))
  }

  private func interface() throws -> ScheduleInterface {
    ScheduleInterface(database: try AppDatabase.inMemory(contributors: [InterfacesSchema.self]))
  }

  private func create(
    _ schedule: JSONValue, in interface: ScheduleInterface
  ) async throws -> ScheduledMessage {
    try await interface.create(
      .init(
        payload: .init(
          chatGUID: "iMessage;-;someone@example.com", message: "BB test", method: .appleScript),
        scheduledFor: Self.start, schedule: .init(v1: schedule)))
  }

  @Test("A send on the end goes, and the one after it does not")
  func lastSend() async throws {
    let end = Self.start.addingTimeInterval(2 * Self.day)
    var utc = Calendar(identifier: .gregorian)
    utc.timeZone = try #require(TimeZone(identifier: "UTC"))
    var record = try await create(Self.daily(Self.milliseconds(end)), in: try interface())
    var sends = 1
    while let next = try ScheduleInterface.nextOccurrence(
      after: record, from: record.scheduledFor, calendar: utc)
    {
      record.scheduledFor = next
      sends += 1
      try #require(sends < 10)
    }
    #expect(sends == 3)
    #expect(record.scheduledFor == end)
  }

  @Test("An end that cannot be kept to is refused")
  func refusals() async throws {
    let interface = try interface()
    let before = Self.milliseconds(Self.start.addingTimeInterval(-1))
    let once: JSONValue = .object([
      "type": .string("once"), "endsAt": Self.milliseconds(Self.start),
    ])
    for schedule in [Self.daily(before), Self.daily(.string("Friday")), once] {
      await #expect(throws: InterfaceError.self) { _ = try await create(schedule, in: interface) }
    }
    #expect(try await interface.list().isEmpty)
    _ = try await create(Self.daily(.null), in: interface)
  }

  @Test("An edit that does not mention the end keeps it, and null takes it away")
  func editKeepsTheEnd() async throws {
    let interface = try interface()
    let end = Self.start.addingTimeInterval(9 * Self.day)
    let id = try #require(
      try await create(Self.daily(Self.milliseconds(end)), in: interface).id)

    let edited = try await interface.update(id: id, .init(schedule: .init(v1: Self.daily())))
    #expect(try ScheduleInterface.repeats(of: edited)?.endsAt == end)

    // Past the end it already has, which the new time alone cannot be allowed to outrun.
    await #expect(throws: InterfaceError.self) {
      _ = try await interface.update(
        id: id, .init(scheduledFor: end.addingTimeInterval(Self.day)))
    }

    let open = try await interface.update(id: id, .init(schedule: .init(v1: Self.daily(.null))))
    #expect(try ScheduleInterface.repeats(of: open)?.endsAt == nil)
    #expect(try ScheduleInterface.nextOccurrence(after: open, from: end) != nil)
  }

  @Test("Making it a one-shot drops the end with the repeating")
  func onceDropsTheEnd() async throws {
    let interface = try interface()
    let created = try await create(
      Self.daily(Self.milliseconds(Self.start.addingTimeInterval(Self.day))), in: interface)
    let once = try await interface.update(
      id: try #require(created.id),
      .init(schedule: .init(v1: .object(["type": .string("once")]))))
    #expect(try ScheduleInterface.repeats(of: once) == nil)
  }

  @Test("A stored end that cannot be read is not read as no end")
  func unreadableEnd() async throws {
    var record = try await create(Self.daily(), in: try interface())
    record.schedule = try Self.daily(.string("Friday")).serialize()
    #expect(throws: UnreadableSchedule.self) {
      _ = try ScheduleInterface.nextOccurrence(after: record, from: Self.start)
    }
  }
}
