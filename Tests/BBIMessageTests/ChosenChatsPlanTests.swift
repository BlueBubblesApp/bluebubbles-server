//  ChosenChatsPlanTests
//  A listing confined to several chats reads those chats, and answers what the filter answered.
//
//  `MessageFilter.inChats` was an `EXISTS` per row, so a search across a few quiet chats read
//  every message on the Mac. `MessageQueryPlan.mergedListing(_:chats:columns:)` reads the chats'
//  own slices of the join index and merges them. Its order comes from a subquery's ORDER BY,
//  which SQLite keeps for that shape and would drop for one that looks the same, so the order is
//  checked here on every release and not taken from the SQL.
//
//  Every answer is compared with the filter's own statement, written out below as an independent
//  expectation, over a history with ties, a message in two chats, and a busy chat beside quiet
//  ones.

import BBCore
import BBIMessageModel
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("A listing across chosen chats", .removingChatDBCopies)
struct ChosenChatsPlanTests {

  // MARK: - The answers do not move

  @Test("Pages match the filter's own statement", arguments: CommittedChatDB.Release.allCases)
  func pagesMatchTheFilter(release: CommittedChatDB.Release) async throws {
    let history = try await History(release: release)
    for chats in [[History.quiet], [History.quiet, History.busy], [History.quiet, History.other]] {
      for word in [nil, "rare", "common", "absent"] {
        for (ascending, limit, offset) in [(false, 10, 0), (false, 7, 5), (true, 10, 3)] {
          var filters: [MessageFilter] = [.notAssociated, .inChats(chats.map(History.guid))]
          if let word { filters.append(.textContains(word)) }
          let query = MessageQuery(
            limit: limit, offset: offset, ascending: ascending, requiresChat: true,
            filters: filters)
          let rows = try await history.repository.messageReads.messages(query)
          let expected = try await history.expected(
            chats: chats, word: word, ascending: ascending, limit: limit, offset: offset)
          #expect(
            rows.map(\.rowID) == expected,
            "chats \(chats), word \(word ?? "none"), ascending \(ascending), offset \(offset)")
        }
      }
    }
    // Non-vacuity: the merge answered these, and not the filter.
    #expect(history.statements.all.contains { $0.contains("UNION") })
  }

  @Test("A date window bounds the page at both inclusive edges")
  func windowIsExact() async throws {
    let history = try await History(release: .sequoia)
    let chats = [History.quiet, History.other]
    let all = try await history.expected(chats: chats, limit: 1000)
    let (newest, oldest) = (all[3], all[9])
    let page = try await history.repository.messageReads.messages(
      MessageQuery(
        after: try await history.date(of: oldest), before: try await history.date(of: newest),
        filters: [.inChats(chats.map(History.guid))]))
    let bounds = (try await history.stamp(of: oldest), try await history.stamp(of: newest))
    let expected = try await history.expected(chats: chats, limit: 1000, stamps: bounds)
    #expect(expected.contains(oldest) && expected.contains(newest))
    #expect(page.map(\.rowID) == expected)
  }

  @Test("A message in two of the chats is listed once")
  func sharedMessageIsListedOnce() async throws {
    let history = try await History(release: .sequoia)
    let rows = try await history.repository.messageReads.messages(
      MessageQuery(
        limit: 1000, filters: [.inChats([History.quiet, History.other].map(History.guid))]))
    let shared = try await history.sharedMessages()
    #expect(!shared.isEmpty)
    for message in shared { #expect(rows.filter { $0.rowID == message }.count == 1) }
  }

  // MARK: - The plan

  @Test(
    "It seeks each chat, sorts nothing and stops at the limit",
    arguments: CommittedChatDB.Release.allCases)
  func planSeeksEachChat(release: CommittedChatDB.Release) async throws {
    let history = try await History(release: release)
    _ = try await history.repository.messageReads.messages(
      MessageQuery(
        limit: 10,
        filters: [
          .inChats([History.quiet, History.busy].map(History.guid)), .textContains("rare"),
        ]))
    let ran = try #require(history.statements.all.last { $0.contains("UNION") })
    let plan = try await history.plan(ran)
    let slices = plan.filter {
      $0.contains("chat_message_join_idx_message_date_id_chat_id (chat_id=?")
    }
    #expect(slices.count == 2, "\(plan)")
    // A co-routine hands rows over one at a time. MATERIALIZE would read every slice first.
    #expect(plan.contains { $0.hasPrefix("CO-ROUTINE") }, "\(plan)")
    #expect(!plan.contains { $0.contains("TEMP B-TREE") || $0.contains("MATERIALIZE") }, "\(plan)")
    #expect(!plan.contains { $0.hasPrefix("SCAN m") }, "\(plan)")
  }

  // MARK: - When it is not used

  @Test("Join dates that cannot be trusted keep the filter, with the same page")
  func untrustedDatesKeepTheFilter() async throws {
    let history = try await History(release: .sequoia, zeroingJoinDates: true)
    let chats = [History.quiet, History.other]
    let rows = try await history.repository.messageReads.messages(
      MessageQuery(limit: 20, filters: [.inChats(chats.map(History.guid))]))
    #expect(rows.map(\.rowID) == (try await history.expected(chats: chats, limit: 20)))
    #expect(!history.statements.all.contains { $0.contains("UNION") })
  }

  /// Merging costs more per row than the walk, so chats holding most of the history are left
  /// to it. The span of the ROWIDs is what the share is taken of.
  @Test("Chats that hold most of the history keep the filter, with the same page")
  func mostOfTheHistoryKeepsTheFilter() async throws {
    let history = try await History(release: .sequoia, firstRowID: 1000)
    let filter = MessageFilter.inChats([History.quiet, History.busy].map(History.guid))
    let rows = try await history.repository.messageReads.messages(
      MessageQuery(limit: 20, filters: [filter]))
    #expect(
      rows.map(\.rowID)
        == (try await history.expected(chats: [History.quiet, History.busy], limit: 20)))
    #expect(!history.statements.all.contains { $0.contains("UNION") })

    // The same history merges the chats that hold little of it.
    _ = try await history.repository.messageReads.messages(
      MessageQuery(filters: [.inChats([History.quiet, History.other].map(History.guid))]))
    #expect(history.statements.all.contains { $0.contains("UNION") })
  }

  @Test("The share is counted once, and no further than the answer needs")
  func shareIsCountedOnce() async throws {
    let history = try await History(release: .sequoia, firstRowID: 1000)
    let query = MessageQuery(filters: [.inChats([History.guid(History.busy)])])
    for _ in 0..<3 { _ = try await history.repository.messageReads.messages(query) }
    let counts = history.statements.all.filter { $0.contains("SELECT COUNT(*) FROM (") }
    #expect(counts.count == 1)
    #expect(counts.allSatisfy { $0.contains("LIMIT") })
  }

  @Test("Chats nobody has are an empty page, and do not hide the ones that exist")
  func unknownChats() async throws {
    let history = try await History(release: .sequoia)
    let none = try await history.repository.messageReads.messages(
      MessageQuery(filters: [.inChats(["iMessage;-;nobody"])]))
    #expect(none.isEmpty)
    let some = try await history.repository.messageReads.messages(
      MessageQuery(
        limit: 20, filters: [.inChats(["iMessage;-;nobody", History.guid(History.quiet)])]))
    #expect(some.map(\.rowID) == (try await history.expected(chats: [History.quiet], limit: 20)))
  }

  @Test("Only a query that would walk the date index is merged")
  func onlyWalksAreMerged() {
    let chats = MessageFilter.inChats(["A", "B"])
    func merged(_ filters: [MessageFilter], minRowID: Int64? = nil) -> [String]? {
      MessageQueryPlan.chatsToMerge(MessageQuery(filters: filters, minRowID: minRowID))
    }
    #expect(merged([chats]) == ["A", "B"])
    #expect(merged([.notAssociated, chats, .textContains("x"), .isFromMe(true)]) == ["A", "B"])
    #expect(merged([chats, .carries(.link)]) == ["A", "B"])
    // Each of these has an index of its own.
    for indexed in [
      .unreadIncoming, .sentBy(["someone@example.com"]), .carries(.image), .guidIn(["G"]),
      .rowIDGreaterThan(5),
    ] as [MessageFilter] {
      #expect(merged([chats, indexed]) == nil, "\(indexed)")
    }
    #expect(merged([chats], minRowID: 5) == nil)
    #expect(merged([chats, .inChats(["C"])]) == nil)
    #expect(merged([.notAssociated]) == nil)
    #expect(
      MessageQueryPlan.chatsToMerge(MessageQuery(chatGUID: "P", filters: [chats])) == nil)
    let many = (0...MessageQueryPlan.maximumMergedChats).map { "chat\($0)" }
    #expect(merged([.inChats(many)]) == nil)
    #expect(merged([.inChats(Array(many.dropLast()))])?.count == many.count - 1)
  }
}

/// A fixture copy holding a long history: one busy chat, two quiet ones, messages that share a
/// date, and some that are in both quiet chats.
private struct History {
  static let busy: Int64 = 9001
  static let quiet: Int64 = 9002
  static let other: Int64 = 9003
  static func guid(_ chat: Int64) -> String { "iMessage;+;chat00000000000000\(chat)" }

  let repository: ChatDatabase
  let statements = StatementLog()
  private let queue: DatabaseQueue

  /// - Parameter firstRowID: high by default, so the chats here are a small share of the
  ///   ROWIDs and are merged.
  init(
    release: CommittedChatDB.Release, zeroingJoinDates: Bool = false, firstRowID: Int64 = 100_000
  ) async throws {
    let path = try CommittedChatDB.copy(release).path
    queue = try DatabaseQueue(path: path)
    try await queue.write { db in
      for chat in [Self.busy, Self.quiet, Self.other] {
        try db.execute(
          sql: "INSERT INTO chat (ROWID, guid, chat_identifier) VALUES (?, ?, ?)",
          arguments: [chat, Self.guid(chat), "chat\(chat)"])
      }
      for index in Int64(1)...1200 {
        // Five messages to a date, so ties are everywhere a page can end.
        let (row, date) = (
          firstRowID + index, 700_000_000_000_000_000 + (index / 5) * 1_000_000_000
        )
        let text = "word\(index % 7 == 0 ? " common" : "")\(index % 211 == 0 ? " rare" : "")"
        try db.execute(
          sql: "INSERT INTO message (ROWID, guid, text, date) VALUES (?, ?, ?, ?)",
          arguments: [row, "HISTORY-\(index)", text, date])
        var chats = [Self.busy]
        if index % 40 < 3 { chats = [Self.quiet] }
        if index % 40 == 3 { chats = [Self.other] }
        if index % 211 == 0 { chats = [Self.quiet, Self.other] }
        for chat in chats {
          try db.execute(
            sql:
              "INSERT INTO chat_message_join (chat_id, message_id, message_date) VALUES (?, ?, ?)",
            arguments: [chat, row, date])
        }
      }
      if zeroingJoinDates {
        try db.execute(sql: "UPDATE chat_message_join SET message_date = 0")
      }
    }
    let database = try ReadOnlyDatabase(
      path: path, observingStatements: { [statements] in statements.record($0) })
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 15)
    repository = ChatDatabase(database: database, profile: profile)
  }

  /// The filter's own statement: membership by `EXISTS`, ordered by the message's date with
  /// ties in ROWID order, as `message_idx_date` walks them.
  func expected(
    chats: [Int64], word: String? = nil, ascending: Bool = false, limit: Int, offset: Int = 0,
    stamps: (Int64, Int64) = (0, .max)
  ) async throws -> [Int64] {
    let direction = ascending ? "ASC" : "DESC"
    let list = chats.map(String.init).joined(separator: ", ")
    return try await queue.read { db in
      try Int64.fetchAll(
        db,
        sql: """
          SELECT m.ROWID FROM message m WHERE EXISTS (
            SELECT 1 FROM chat_message_join x WHERE x.message_id = m.ROWID AND x.chat_id IN (\(list)))
          AND m.date BETWEEN ? AND ? AND instr(m.text, ?) > 0
          ORDER BY m.date \(direction), m.ROWID \(direction) LIMIT \(limit) OFFSET \(offset)
          """,
        arguments: [stamps.0, stamps.1, word ?? ""])
    }
  }

  func sharedMessages() async throws -> [Int64] {
    try await queue.read { db in
      try Int64.fetchAll(
        db, sql: "SELECT message_id FROM chat_message_join GROUP BY message_id HAVING COUNT(*) > 1")
    }
  }

  func stamp(of message: Int64) async throws -> Int64 {
    try await queue.read { db in
      try Int64.fetchOne(
        db, sql: "SELECT date FROM message WHERE ROWID = ?", arguments: [message]) ?? 0
    }
  }

  func date(of message: Int64) async throws -> Date {
    Date(timeIntervalSinceReferenceDate: Double(try await stamp(of: message)) / 1_000_000_000)
  }

  func plan(_ sql: String) async throws -> [String] {
    try await queue.read { db in
      let statement = try db.makeStatement(sql: "EXPLAIN QUERY PLAN \(sql)")
      statement.setUncheckedArguments([])
      return try Row.fetchAll(statement).compactMap { $0["detail"] as String? }
    }
  }
}

private final class StatementLog: Sendable {
  private let statements = Locked<[String]>([])
  func record(_ statement: String) { statements.withLock { $0.append(statement) } }
  var all: [String] { statements.withLock { $0 } }
}
