//  ChatFilterScopingTests
//  A `chat.guid` filter is answered as the chat scope, with the rows and the total it had.
//
//  A lone `MessageFilter.chatGUID` on a query that names no chat is lifted into the scope the
//  `chatGuid` parameter uses (`ResolvedMessageQuery.chatGUID`), because as a per-row `EXISTS`
//  the listing walked the whole date index for a quiet chat. The rows are the same set
//  either way; what had to be shown is that nothing a client reads moves.
//
//  So every answer here is compared with the filter's OWN statement, the `EXISTS` form it
//  rendered before, written out in this file as an independent expectation: rows in their
//  order on every page shape, and the `total`. And the one case where scoping could have
//  moved the total is planted: a join row whose message is gone, which the join-only count
//  of the `chatGuid` parameter includes and the filter's count must not.

import BBCore
import BBIMessageModel
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("A chat.guid filter answers as the chat scope", .removingChatDBCopies)
struct ChatFilterScopingTests {

  // MARK: - Which filters are lifted

  @Test("A lone chat filter is lifted, and the other filters keep their order")
  func loneFilterIsLifted() {
    let query = MessageQuery(filters: [.isFromMe(true), .chatGUID("A"), .notAssociated])
    let (chat, filters) = ChatDatabase.liftingChatFilter(query)
    #expect(chat == "A")
    #expect(filters == [.isFromMe(true), .notAssociated])
  }

  @Test("Beside the parameter, or a second chat filter, a chat filter stays a filter")
  func otherShapesAreLeftAlone() {
    let withParameter = MessageQuery(chatGUID: "P", filters: [.chatGUID("A")])
    #expect(ChatDatabase.liftingChatFilter(withParameter) == ("P", [.chatGUID("A")]))
    let twoChats = MessageQuery(filters: [.chatGUID("A"), .chatGUID("B")])
    #expect(ChatDatabase.liftingChatFilter(twoChats) == (nil, [.chatGUID("A"), .chatGUID("B")]))
    let none = MessageQuery(filters: [.isFromMe(false)])
    #expect(ChatDatabase.liftingChatFilter(none) == (nil, [.isFromMe(false)]))
  }

  // MARK: - The answers do not move

  /// Every page shape and every total, for every chat on every release fixture, against the
  /// filter's own `EXISTS` statement.
  @Test(
    "Rows and totals match the filter's own statement", arguments: CommittedChatDB.Release.allCases)
  func answersMatchTheFilter(release: CommittedChatDB.Release) async throws {
    let fixture = try await Fixture(release: release)
    for chat in try await fixture.chats() {
      try await fixture.expectUnchanged(chat: chat)
    }
  }

  /// The planted case. A join row whose message is gone is counted by the join-only form the
  /// `chatGuid` parameter takes for a whole chat, and not by the `message`-table form. The
  /// filter is counted the second way, as it always was.
  @Test("A join row whose message is gone does not reach the filter's total")
  func goneMessageIsNotCounted() async throws {
    let fixture = try await Fixture(release: .sequoia, plantingAGoneMessageInChat: 1)
    let chat = try #require(try await fixture.chats().first { $0.rowID == 1 })
    try await fixture.expectUnchanged(chat: chat)

    // Non-vacuity: the planted row is really there, and the join-only count sees it.
    let byFilter = try await fixture.repository.countReads.messageCount(
      MessageQuery(filters: [.chatGUID(chat.guid)]))
    let byParameter = try await fixture.repository.countReads.messageCount(
      MessageQuery(chatGUID: chat.guid))
    #expect(byParameter == byFilter + 1)
  }

  @Test("The lifted listing walks one chat's slice of the join index")
  func liftedListingSeeks() async throws {
    let fixture = try await Fixture(release: .sequoia)
    let resolved = await fixture.repository.resolve(
      MessageQuery(filters: [.chatGUID("iMessage;+;chat000000000000000001")]),
      scopingChat: .byRowID)
    #expect(resolved.chatRowIDs == [2])
    #expect(resolved.filters.isEmpty)
    #expect(fixture.repository.queryPlan.joinsOneChat(resolved))
  }
}

/// A fixture copy, its repository, and the filter's own statements to compare against.
private struct Fixture {
  struct Chat {
    let rowID: Int64
    let guid: String
  }

  let path: String
  let repository: ChatDatabase
  let queue: DatabaseQueue

  static let window = Date(timeIntervalSince1970: 0)

  init(release: CommittedChatDB.Release, plantingAGoneMessageInChat planted: Int64? = nil)
    async throws
  {
    path = try CommittedChatDB.copy(release).path
    // Foreign keys off, as on the connection Messages writes through: the planted row names
    // a message that does not exist, which is the state this has to survive.
    var configuration = Configuration()
    configuration.foreignKeysEnabled = false
    queue = try DatabaseQueue(path: path, configuration: configuration)
    if let planted {
      try await queue.write { db in
        let date = try Int64.fetchOne(db, sql: "SELECT MAX(date) FROM message") ?? 0
        try db.execute(
          sql: "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (?, ?, ?)",
          arguments: [planted, 999_999, date])
      }
    }
    let database = try ReadOnlyDatabase(path: path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 15)
    repository = ChatDatabase(database: database, profile: profile)
  }

  func chats() async throws -> [Chat] {
    try await queue.read { db in
      try Row.fetchAll(db, sql: "SELECT ROWID, guid FROM chat ORDER BY ROWID").map {
        Chat(rowID: $0["ROWID"], guid: $0["guid"])
      }
    }
  }

  /// The filter's own statement before it was lifted: membership by `EXISTS`, ordered by the
  /// message's date with ties in ROWID order, as `message_idx_date` walks them.
  private func expectedRows(
    chat: Int64, ascending: Bool, limit: Int, offset: Int, after: Date?, fromMe: Bool
  ) async throws -> [Int64] {
    let direction = ascending ? "ASC" : "DESC"
    let (conditions, arguments) = expected(chat: chat, after: after, fromMe: fromMe)
    return try await queue.read { db in
      try Int64.fetchAll(
        db,
        sql: "SELECT m.ROWID FROM message m WHERE \(conditions) "
          + "ORDER BY m.date \(direction), m.ROWID \(direction) LIMIT \(limit) OFFSET \(offset)",
        arguments: arguments)
    }
  }

  private func expectedTotal(chat: Int64, after: Date?, fromMe: Bool) async throws -> Int {
    let (conditions, arguments) = expected(chat: chat, after: after, fromMe: fromMe)
    return try await queue.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COUNT(DISTINCT m.ROWID) FROM message m WHERE \(conditions)",
        arguments: arguments) ?? -1
    }
  }

  private func expected(
    chat: Int64, after: Date?, fromMe: Bool
  ) -> (String, StatementArguments) {
    var conditions = [
      "EXISTS (SELECT 1 FROM chat_message_join x WHERE x.message_id = m.ROWID AND x.chat_id = ?)"
    ]
    var arguments: StatementArguments = [chat]
    if let after {
      conditions.append("m.date >= ?")
      arguments += [AppleTimestamp.from(after, unit: repository.profile.dateUnit).rawValue]
    }
    if fromMe { conditions.append("m.is_from_me = 1") }
    return (conditions.joined(separator: " AND "), arguments)
  }

  func expectUnchanged(chat: Chat) async throws {
    let reads = repository.messageReads
    let counts = repository.countReads
    for (after, fromMe) in [(nil, false), (Self.window, false), (nil, true)] as [(Date?, Bool)] {
      var filters: [MessageFilter] = [.chatGUID(chat.guid)]
      if fromMe { filters.append(.isFromMe(true)) }
      let total = try await counts.messageCount(MessageQuery(after: after, filters: filters))
      #expect(
        total == (try await expectedTotal(chat: chat.rowID, after: after, fromMe: fromMe)),
        "chat \(chat.rowID), after \(String(describing: after)), fromMe \(fromMe)")
      for (ascending, limit, offset) in [(false, 100, 0), (true, 100, 0), (false, 2, 1)] {
        let rows = try await reads.messages(
          MessageQuery(
            after: after, limit: limit, offset: offset, ascending: ascending, filters: filters))
        let expected = try await expectedRows(
          chat: chat.rowID, ascending: ascending, limit: limit, offset: offset, after: after,
          fromMe: fromMe)
        #expect(
          rows.map(\.rowID) == expected,
          "chat \(chat.rowID), ascending \(ascending), offset \(offset), fromMe \(fromMe)")
      }
    }
  }
}
