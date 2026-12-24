//  ScheduledChangeTests
//  What the change detector says about a Send Later message over its life.
//
//  A client draws a pending message by its schedule fields, so each move of them has to reach
//  it. Canceling is the case with no row behind it: Messages deletes the message, and a client
//  that is not told keeps showing one that will never be sent.

import BBIMessage
import BBIMessageModel
import Foundation
import Testing

@testable import BBIMessage

@Suite("Send Later changes", .serialized)
struct ScheduledChangeTests {

  private static let now = Date(timeIntervalSince1970: 1_700_010_000)
  private static let due = now.addingTimeInterval(86_400)
  private static let guid = "LATER-1"

  private static func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }

  /// A detector past its baseline, and a pending message it has announced as new.
  private func announced() async throws -> (ChatDatabaseFixture, ChangeDetector) {
    let fixture = try await ChatDatabaseFixture(sendLater: true)
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, startingFrom: Self.now)
    _ = try await detector.tick(now: Self.now)
    try await schedule(in: fixture)
    let first = try await detector.tick(now: Self.at(1)).messages
    #expect(first.map(\.isNew) == [true])
    #expect(first.first?.message.scheduleType == 2)
    return (fixture, detector)
  }

  private func schedule(in fixture: ChatDatabaseFixture, joinedToChat: Bool = true) async throws {
    try await fixture.insertMessage(
      guid: Self.guid, at: Self.due, fromMe: true, joinedToChat: joinedToChat)
    try await fixture.setSchedule(guid: Self.guid, type: 2, state: 2, date: Self.due)
  }

  @Test("A new time is an update carrying it")
  func rescheduled() async throws {
    let (fixture, detector) = try await announced()
    defer { fixture.tearDown() }
    let later = Self.due.addingTimeInterval(3600)
    try await fixture.setSchedule(guid: Self.guid, type: 2, state: 2, date: later)

    let changes = try await detector.tick(now: Self.at(2)).messages
    #expect(changes.map(\.changedFields) == [[.schedule]])
    #expect(changes.first?.message.date?.date == later)
  }

  @Test("Being sent is an update with the real date and no schedule, and then nothing more")
  func sent() async throws {
    let (fixture, detector) = try await announced()
    defer { fixture.tearDown() }
    try await fixture.setSchedule(guid: Self.guid, type: 0, state: 0, date: Self.at(2))

    let changes = try await detector.tick(now: Self.at(3)).messages
    #expect(changes.map(\.changedFields) == [[.schedule]])
    #expect(changes.first?.isNew == false)
    #expect(changes.first?.message.scheduleType == 0)
    #expect(changes.first?.message.date?.date == Self.at(2))

    // An ordinary message now, so deleting it is not a cancel.
    try await fixture.deleteMessage(guid: Self.guid)
    #expect(try await detector.tick(now: Self.at(4)).messages.isEmpty)
  }

  @Test("A cancel is one update, with the row as it was and the chat it was in")
  func canceled() async throws {
    let (fixture, detector) = try await announced()
    defer { fixture.tearDown() }
    try await fixture.deleteMessage(guid: Self.guid)

    let changes = try await detector.tick(now: Self.at(2)).messages
    #expect(changes.count == 1)
    #expect(changes.first?.message.guid == Self.guid)
    #expect(changes.first?.isNew == false)
    #expect(changes.first?.changedFields == [.deleted])
    #expect(changes.first?.deletion == MessageDeletion(detectedAt: Self.at(2), chatRowIDs: [1]))
    #expect(try await detector.tick(now: Self.at(3)).messages.isEmpty)
  }

  @Test("A message already waiting when the server started can be canceled too")
  func canceledAfterRestart() async throws {
    let fixture = try await ChatDatabaseFixture(sendLater: true)
    defer { fixture.tearDown() }
    try await schedule(in: fixture)
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, startingFrom: Self.now)
    #expect(try await detector.tick(now: Self.now).messages.isEmpty)

    try await fixture.deleteMessage(guid: Self.guid)
    let changes = try await detector.tick(now: Self.at(1)).messages
    #expect(changes.map(\.changedFields) == [[.deleted]])
  }

  @Test("A message no tick came across is not taken for canceled while its row is there")
  func outsideTheWindow() async throws {
    // Overdue past the fast window: the date query stops returning it, and it is still there.
    let (fixture, detector) = try await announced()
    defer { fixture.tearDown() }
    let muchLater = Self.due.addingTimeInterval(7200)
    // The wide pass still reaches it; the fast tick after it does not.
    _ = try await detector.tick(now: muchLater)
    #expect(try await detector.tick(now: muchLater.addingTimeInterval(1)).messages.isEmpty)

    try await fixture.deleteMessage(guid: Self.guid)
    let changes = try await detector.tick(now: muchLater.addingTimeInterval(2)).messages
    #expect(changes.map(\.changedFields) == [[.deleted]])
  }

  @Test("One canceled before it reached a chat was never announced, so nothing is said")
  func canceledBeforeItsChat() async throws {
    let fixture = try await ChatDatabaseFixture(sendLater: true)
    defer { fixture.tearDown() }
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, startingFrom: Self.now)
    _ = try await detector.tick(now: Self.now)
    try await schedule(in: fixture, joinedToChat: false)
    #expect(try await detector.tick(now: Self.at(1)).messages.isEmpty)

    try await fixture.deleteMessage(guid: Self.guid)
    #expect(try await detector.tick(now: Self.at(2)).messages.isEmpty)
  }

  @Test("A cancel a failed read hid is announced by the next tick")
  func retriedAfterAFailedRead() async throws {
    let (fixture, detector) = try await announced()
    defer { fixture.tearDown() }
    // A second pending message whose copy cannot be read yet.
    try await fixture.breakMessageHydration()
    try await fixture.setSchedule(guid: Self.guid, type: 2, state: 1, date: Self.due)
    _ = try await detector.tick(now: Self.at(2))
    try await fixture.restoreMessageHydration()

    // The older copy is kept, so a cancel in between still has something to say.
    try await fixture.deleteMessage(guid: Self.guid)
    let changes = try await detector.tick(now: Self.at(3)).messages
    #expect(changes.map(\.changedFields) == [[.deleted]])
  }

  @Test("Deleting an ordinary message is not announced")
  func ordinaryDeletion() async throws {
    let fixture = try await ChatDatabaseFixture(sendLater: true)
    defer { fixture.tearDown() }
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, startingFrom: Self.now)
    _ = try await detector.tick(now: Self.now)
    try await fixture.insertMessage(guid: "PLAIN", at: Self.at(1))
    _ = try await detector.tick(now: Self.at(2))
    try await fixture.deleteMessage(guid: "PLAIN")
    #expect(try await detector.tick(now: Self.at(3)).messages.isEmpty)
  }
}
