//  BoundValueOrderTests
//  Every bound value reaches its own placeholder, in a query that binds many of them.
//
//  A statement and its arguments kept as two lists in step by hand fail silently: a value
//  appended out of order binds to another condition's placeholder, throws nothing, and
//  returns plausible rows. In the chat-GUID clause that is the other service's conversation.
//
//  So one query here binds every kind of value the plan binds: the resolved chat row, the
//  chat-GUID clause's preferred, fallback and preferred spellings (with an SMS twin of the
//  conversation present, so the fallback is a real alternative), an `updated` window on two
//  columns, `minRowId`, `is_from_me`, a literal text match and an `IN` list. Every row the
//  fixture adds is admitted, or excluded by exactly ONE condition, so a value bound in the
//  wrong place changes which rows come back rather than only how SQLite plans the query. The
//  listing is read down both scoping paths, and its total is asserted beside it.

import BBIMessageModel
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("Bound values reach their own placeholders")
struct BoundValueOrderTests {

  private static let requested = ChatDatabaseFixture.chatGUID(
    ChatDatabaseFixture.aliceAddress, service: "iMessage", macOS26: false)
  private static let twin = ChatDatabaseFixture.chatGUID(
    ChatDatabaseFixture.aliceAddress, service: "SMS", macOS26: false)

  /// One message the test adds, and the condition that keeps it out, if any.
  private struct Added: Sendable {
    let guid: String
    var twinChat = false
    var text = "a needle here"
    var fromMe = false
    var delivered: TimeInterval?
    var read: TimeInterval?
    var listed = true
  }

  /// Window bounds and stamps, as offsets from `base`.
  private static let base = Date(timeIntervalSince1970: 1_710_000_000)
  private static let after = 1_000.0
  private static let before = 2_000.0
  private static let inside = 1_500.0
  private static let early = 500.0
  private static let late = 2_500.0

  private static let rows: [Added] = [
    Added(guid: "BIND-DELIVERED", delivered: inside),
    Added(guid: "BIND-READ", read: inside),
    Added(guid: "BIND-TWIN", twinChat: true, delivered: inside),
    Added(guid: "BIND-TEXT", text: "only hay", delivered: inside),
    Added(guid: "BIND-FROM-ME", fromMe: true, delivered: inside),
    Added(guid: "BIND-EARLY", delivered: early),
    Added(guid: "BIND-LATE", delivered: late),
    // Delivered before the window and read after it: neither column is inside.
    Added(guid: "BIND-STRADDLES", delivered: early, read: late),
    Added(guid: "BIND-UNLISTED", delivered: inside, listed: false),
  ]

  @Test("A query binding every kind of value returns exactly the rows each condition admits")
  func everyConditionIsLoadBearing() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let twinRowID = try await fixture.insertChat(guid: Self.twin, participant: 1)

    for row in Self.rows {
      try await fixture.insertMessage(
        guid: row.guid, text: row.text, at: Self.base, fromMe: row.fromMe,
        chat: row.twinChat ? Int(twinRowID) : 1)
    }
    let writer = try DatabaseQueue(path: fixture.path)
    defer { try? writer.close() }
    try await writer.write { db in
      for row in Self.rows {
        let stamp = { (offset: TimeInterval?) in
          offset.map { ChatDatabaseFixture.nanoseconds(Self.base.addingTimeInterval($0)) } ?? 0
        }
        try db.execute(
          sql: "UPDATE message SET date_delivered = ?, date_read = ? WHERE guid = ?",
          arguments: [stamp(row.delivered), stamp(row.read), row.guid])
      }
    }

    let listed = Self.rows.filter(\.listed).map(\.guid) + ["BIND-ABSENT"]
    let query = MessageQuery(
      chatGUID: Self.requested,
      after: Self.base.addingTimeInterval(Self.after),
      before: Self.base.addingTimeInterval(Self.before),
      filters: [
        .chatGUID(Self.requested), .isFromMe(false), .textContains("needle"), .guidIn(listed),
      ],
      minRowID: 1,
      dateField: .updated)
    let expected = ["BIND-DELIVERED", "BIND-READ"]

    let reads = fixture.repository.messageReads
    // Resolved to one chat row: `cmj.chat_id = ?` and the join.
    let resolved = try await reads.messages(query)
    #expect(resolved.map(\.guid).sorted() == expected)
    // Unresolved: the GUID clause inside the semi-join, so the chat clause is bound twice.
    let unresolved = try await reads.messages(
      await fixture.repository.resolve(query, scopingChat: .byClause))
    #expect(unresolved.map(\.guid).sorted() == expected)
    #expect(try await fixture.repository.countReads.messageCount(query) == expected.count)

    // Non-vacuity: drop one condition at a time and exactly the rows it excluded come back,
    // so every row above is kept out by the condition it is listed against.
    func without(_ change: (inout MessageQuery) -> Void) async throws -> [String] {
      var narrower = query
      change(&narrower)
      return try await reads.messages(narrower).map(\.guid).filter { !expected.contains($0) }
        .sorted()
    }
    func dropping(_ isDropped: @escaping (MessageFilter) -> Bool) -> (inout MessageQuery) -> Void {
      { $0.filters.removeAll(where: isDropped) }
    }
    #expect(
      try await without {
        $0.chatGUID = nil
        $0.filters.removeAll { if case .chatGUID = $0 { true } else { false } }
      } == ["BIND-TWIN"])
    #expect(
      try await without(dropping { if case .isFromMe = $0 { true } else { false } })
        == ["BIND-FROM-ME"])
    #expect(
      try await without(dropping { if case .textContains = $0 { true } else { false } })
        == ["BIND-TEXT"])
    #expect(
      try await without(dropping { if case .guidIn = $0 { true } else { false } })
        == ["BIND-UNLISTED"])
    #expect(try await without { $0.after = nil } == ["BIND-EARLY", "BIND-STRADDLES"])
    #expect(try await without { $0.before = nil } == ["BIND-LATE", "BIND-STRADDLES"])
  }
}
