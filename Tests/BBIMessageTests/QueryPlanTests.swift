//  QueryPlanTests
//  Every chat.db read seeks an index, or walks a table for a reason written down.
//
//  We cannot add an index to chat.db, so a read that misses the ones Apple ships reads every
//  row of `message` instead of the few it wanted, and nothing else notices: the answer is
//  right, and every other test is fast because its fixture has seven messages. It shows only
//  as time, on a real history, and worst on the spinning disks this server is written for.
//  One such read ran in the change detector, on every message there is, twice a second.
//
//  So each read in `QueryPlanCatalog` is CALLED, the statements it hands SQLite are recorded
//  through `ReadOnlyDatabase`'s statement observer, and each is planned with
//  `EXPLAIN QUERY PLAN`. Recording rather than restating the SQL is the point: a test that
//  plans a hand-copied statement keeps passing after the code stops running it.
//
//  Three things make a plan here mean what it would on a real Mac.
//
//  - **Apple's schemas and indexes.** The committed fixtures are Apple's tables with Apple's
//    indexes, one per release (`CommittedChatDB`), and every read is planned on each.
//  - **A real database's statistics.** A real chat.db carries `sqlite_stat1`, and SQLite
//    chooses between indexes by it. A fixture has none, and a plan taken without it can be
//    a plan no Mac runs. `representativeStatistics` is the row and selectivity counts of a
//    long history, numbers and index names only, written into each copy before
//    it is opened. With them, the fixtures planned every statement as that database did,
//    except which covering index a count of everything picked.
//  - **Both orderings of a chat.** The chat list and the transcript read the join's copy of
//    the date only when `joinDatesCanOrderAChat` trusts it; each release is planned again
//    with that copy zeroed, so the fallback forms are held too.
//
//  What a plan may not do: `SCAN` a table that grows with the user's history, or build an
//  `AUTOMATIC` index over one (which is a scan and a sort). Small tables (`chat`, `handle`,
//  `chat_handle_join`) hold hundreds of rows and are read freely. A sort is not policed:
//  sorting what a seek found is bounded by what it found.
//
//  What it cannot see: the cost of a seek. A read scoped to one conversation reads that whole
//  conversation if it has to, and a long chat is a lot of rows; `JoinDateWindowTests`
//  and `ChatOrderingPlanTests` hold those to their pages.
//
//  `BB_LIVE_CHATDB_PLANS=1` plans the same statements against this Mac's own
//  `~/Library/Messages/chat.db` as well: its schema and statistics, never its rows, since the
//  statements run against the fixture and only the plan is asked of the real file.

import BBCore
import BBIMessageModel
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("Every chat.db read seeks an index", .removingChatDBCopies)
struct QueryPlanTests {

  /// Tables whose size is the user's history. Everything else in chat.db that a read touches
  /// holds a row per conversation or per person.
  static let growingTables: Set<String> = [
    "message", "chat_message_join", "message_attachment_join", "attachment",
  ]

  static let rule = PolicyRule(
    rule: "A chat.db read seeks Apple's indexes and never reads a whole table that grows with "
      + "the user's history, unless its catalog entry admits that walk with a reason.",
    fix: "Rewrite the statement so the plan SEARCHes an index Apple ships; if the walk is what "
      + "the question means, or stops early by construction, add a Walk to the entry saying so.",
    home: "Tests/BBIMessageTests/QueryPlanTests.swift, its header")

  enum JoinDates: String, CaseIterable, Sendable {
    case trusted, zeroed
  }

  @Test(
    "Every read in the catalog plans without walking a growing table",
    arguments: CommittedChatDB.Release.allCases, JoinDates.allCases)
  func everyReadSeeks(release: CommittedChatDB.Release, joinDates: JoinDates) async throws {
    let harness = try await Harness(release: release, joinDates: joinDates)
    #expect(await harness.repository.joinDatesCanOrderAChat() == (joinDates == .trusted))
    let offenses = try await harness.sweep(planningOn: harness.database).offenses
    #expect(offenses.isEmpty, "\(Self.rule.failure(offenses))")
  }

  /// An admission outlives its reason silently: the read is rewritten to seek, and the entry
  /// still says it may walk, so the next regression in it passes. Every admitted walk has to
  /// happen on at least one fixture and date ordering.
  @Test("Every admitted walk still happens somewhere")
  func everyAdmittedWalkHappens() async throws {
    var walked: Set<String> = []
    for release in CommittedChatDB.Release.allCases {
      for joinDates in JoinDates.allCases {
        let harness = try await Harness(release: release, joinDates: joinDates)
        walked.formUnion(try await harness.sweep(planningOn: harness.database).walked)
      }
    }
    let stale = QueryPlanCatalog.all.flatMap { read in
      read.walks.filter { !walked.contains("\(read)|\($0.table)") }
        .map { "\(read): admits a walk of \($0.table) that no plan makes (\($0.because))" }
    }
    let rule = PolicyRule(
      rule: "A catalog entry admits only the walks its plans still make.",
      fix: "Remove the Walk from the entry: the read seeks now, and should be held to it.",
      home: "Tests/BBIMessageTests/QueryPlanTests.swift, its header")
    #expect(stale.isEmpty, "\(rule.failure(stale))")
  }

  @Test(
    "Every read plans on this Mac's own chat.db too",
    .enabled(
      if: ProcessInfo.processInfo.environment["BB_LIVE_CHATDB_PLANS"] == "1",
      "Set BB_LIVE_CHATDB_PLANS=1 to plan against ~/Library/Messages/chat.db: its schema and statistics only"
    ))
  func everyReadSeeksOnThisMac() async throws {
    let live = try ReadOnlyDatabase(
      path: FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Messages/chat.db").path)
    let harness = try await Harness(release: .sequoia, joinDates: .trusted)
    let offenses = try await harness.sweep(planningOn: live).offenses
    #expect(offenses.isEmpty, "\(Self.rule.failure(offenses))")
  }

  /// The check would pass on a broken planner or an empty catalog, so it is shown failing:
  /// a statement no index can answer is reported, and an admitted walk is not.
  @Test("A read that walks a growing table is reported, and an admitted walk is not")
  func theCheckCatchesAWalk() async throws {
    let harness = try await Harness(release: .sequoia, joinDates: .trusted)
    let walk = "SELECT m.ROWID FROM message m WHERE m.text = ?"
    let plan = try await Harness.plan(walk, on: harness.database)
    #expect(try Harness.walkedTables(plan, in: walk) == ["message"], "\(plan)")
    let seek = "SELECT m.ROWID FROM message m WHERE m.date > ? ORDER BY m.date LIMIT 5"
    let seekPlan = try await Harness.plan(seek, on: harness.database)
    #expect(try Harness.walkedTables(seekPlan, in: seek).isEmpty, "\(seekPlan)")
    let automatic =
      "SELECT c.ROWID FROM chat c JOIN (SELECT chat_id, COUNT(*) n FROM chat_message_join "
      + "GROUP BY chat_id) j ON j.chat_id = c.ROWID"
    let automaticPlan = try await Harness.plan(automatic, on: harness.database)
    #expect(
      try Harness.walkedTables(automaticPlan, in: automatic) == ["chat_message_join"],
      "\(automaticPlan)")
  }

  @Test("The statistics reach the planner")
  func statisticsAreLoaded() async throws {
    let harness = try await Harness(release: .sonoma, joinDates: .trusted)
    let rows = try await harness.database.read { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM sqlite_stat1 WHERE tbl = 'message'") ?? 0
    }
    #expect(rows > 5)
  }

  // MARK: - Coverage

  /// A reader method the catalog does not call is a statement nothing plans, and the first
  /// anyone hears of a walk in it is a slow Mac.
  static let coverageRule = PolicyRule(
    rule: "Every package method on a ChatDatabaseReader has an entry in QueryPlanCatalog, and "
      + "every entry names a method that exists.",
    fix: "Add a PlannedRead calling the method (one per argument shape that renders different "
      + "SQL), or rename or remove the stale entry.",
    home: "Tests/BBIMessageTests/QueryPlanTests.swift, its header")

  @Test("Every reader method is planned, and every planned method exists")
  func everyReaderMethodIsPlanned() throws {
    let declared = try Self.readerMethods()
    let planned = Set(QueryPlanCatalog.all.map(\.method))
    let missing = declared.subtracting(planned).sorted().map { "not planned: \($0)" }
    let stale = planned.subtracting(declared).sorted().map { "no such method: \($0)" }
    #expect(missing.isEmpty && stale.isEmpty, "\(Self.coverageRule.failure(missing + stale))")
  }

  /// Every `package func` on a type conforming to `ChatDatabaseReader`, as the reader's type,
  /// the method's name and its first argument label: "ChatReads.chats(forHandleRowID:)".
  static func readerMethods() throws -> Set<String> {
    let conformance = try SourceScanner.regex(#"package struct (\w+): ChatDatabaseReader"#)
    let method = try SourceScanner.regex(#"package func (\w+)\s*(?:<[^>]*>)?\(\s*(\w+)?"#)
    var found: Set<String> = []
    for file in try SourceScanner.swiftFiles(under: "Sources/BBIMessage", minimum: 11) {
      guard let match = file.code.firstMatch(of: conformance),
        let reader = match.output[1].substring
      else { continue }
      for declaration in file.code.matches(of: method) {
        guard let name = declaration.output[1].substring else { continue }
        let label = declaration.output[2].substring.map { "\($0):" } ?? ""
        found.insert("\(reader).\(name)(\(label))")
      }
    }
    #expect(found.count > 40, "the scan found \(found.count) reader methods")
    return found
  }
}

// MARK: - The harness

/// A fixture copy with representative statistics, read through a recording `ChatDatabase`.
private struct Harness {
  let database: ReadOnlyDatabase
  let repository: ChatDatabase
  let recorder: StatementRecorder

  init(release: CommittedChatDB.Release, joinDates: QueryPlanTests.JoinDates) async throws {
    let path = try CommittedChatDB.copy(release).path
    // A writer on the COPY, before the read-only open: the statistics and the zeroed dates
    // have to be on disk when the planner first reads the schema.
    let writer = try DatabaseQueue(path: path)
    try await writer.write { db in
      try db.execute(sql: "ANALYZE")
      try db.execute(sql: "DELETE FROM sqlite_stat1")
      for (table, index, stat) in Self.representativeStatistics {
        try db.execute(
          sql: "INSERT INTO sqlite_stat1 (tbl, idx, stat) VALUES (?, ?, ?)",
          arguments: [table, index, stat])
      }
      if joinDates == .zeroed {
        try db.execute(sql: "UPDATE chat_message_join SET message_date = 0")
      }
    }
    try writer.close()

    let recorder = StatementRecorder()
    database = try ReadOnlyDatabase(path: path, observingStatements: { recorder.record($0) })
    let profile = try await SchemaProfile.detect(
      in: database, osMajorVersion: Self.majorVersion[release] ?? 15)
    repository = ChatDatabase(database: database, profile: profile)
    self.recorder = recorder
  }

  static let majorVersion: [CommittedChatDB.Release: Int] = [
    .sonoma: 14, .sequoia: 15, .tahoe: 26, .goldenGate: 27,
  ]

  /// What one pass over the catalog found.
  struct Sweep {
    /// Each walk a read was not admitted, or a read that ran nothing, as one line apiece.
    var offenses: [String] = []
    /// Every walk that happened, admitted or not, as "read description|table".
    var walked: Set<String> = []
  }

  /// Every catalog read, its statements planned on `planner`.
  func sweep(planningOn planner: ReadOnlyDatabase) async throws -> Sweep {
    var sweep = Sweep()
    for read in QueryPlanCatalog.all where read.applies(to: repository) {
      _ = recorder.take()
      try await read.read(repository)
      let statements = recorder.take().filter(Self.isQuery)
      if read.queries, statements.isEmpty {
        sweep.offenses.append("\(read): ran no query, so nothing was planned")
      }
      let admitted = Set(read.walks.map(\.table))
      for statement in statements {
        let plan = try await Self.plan(statement, on: planner)
        for table in try Self.walkedTables(plan, in: statement) {
          sweep.walked.insert("\(read)|\(table)")
          guard !admitted.contains(table) else { continue }
          sweep.offenses.append(
            "\(read): walks \(table)\n    \(statement.prefix(240))\n    "
              + plan.joined(separator: "\n    "))
        }
      }
    }
    return sweep
  }

  private static func isQuery(_ statement: String) -> Bool {
    let head = statement.drop { $0.isWhitespace }.prefix(6).uppercased()
    return head.hasPrefix("SELECT") || head.hasPrefix("WITH")
  }

  /// The plan of `sql` with its parameters left unbound, which SQLite plans as it plans a
  /// bound statement: the values decide which rows match, not which index is used. The one
  /// exception, a partial index matched against a literal, is why the Send Later listing
  /// writes its `schedule_type` into the text.
  static func plan(_ sql: String, on database: ReadOnlyDatabase) async throws -> [String] {
    try await database.read { db in
      let statement = try db.makeStatement(sql: "EXPLAIN QUERY PLAN \(sql)")
      statement.setUncheckedArguments([])
      return try Row.fetchAll(statement).compactMap { $0["detail"] as String? }
    }
  }

  /// The growing tables a plan reads end to end: a `SCAN` of one, or an `AUTOMATIC` index
  /// SQLite builds over one, which is a scan and a sort.
  static func walkedTables(_ plan: [String], in sql: String) throws -> Set<String> {
    let aliases = try tableAliases(in: sql)
    var walked: Set<String> = []
    for line in plan {
      let words = line.split(separator: " ").map(String.init)
      guard words.count >= 2 else { continue }
      let isScan = words[0] == "SCAN"
      let isAutomatic = words[0] == "SEARCH" && line.contains("AUTOMATIC")
      let table = aliases[words[1]] ?? words[1]
      guard isScan || isAutomatic, QueryPlanTests.growingTables.contains(table) else { continue }
      walked.insert(table)
    }
    return walked
  }

  /// Alias to table for every `FROM` and `JOIN` in the statement, and each table to itself.
  static func tableAliases(in sql: String) throws -> [String: String] {
    let keywords: Set<String> = [
      "WHERE", "JOIN", "LEFT", "INNER", "CROSS", "ON", "GROUP", "ORDER", "LIMIT", "USING",
      "INDEXED", "NOT", "AS",
    ]
    let reference = try SourceScanner.regex(#"(?i)\b(?:FROM|JOIN)\s+(\w+)(?:\s+(?:AS\s+)?(\w+))?"#)
    var aliases: [String: String] = [:]
    for match in sql.matches(of: reference) {
      guard let table = match.output[1].substring.map(String.init) else { continue }
      aliases[table] = table
      if let alias = match.output[2].substring.map(String.init),
        !keywords.contains(alias.uppercased())
      {
        aliases[alias] = table
      }
    }
    return aliases
  }

  /// `sqlite_stat1` as Messages leaves it in a long history: row counts and the
  /// average rows per distinct key prefix, for every index the committed fixtures can have.
  /// A row naming an index a fixture lacks is ignored by SQLite.
  static let representativeStatistics: [(String, String, String)] = [
    ("message", "sqlite_autoindex_message_1", "432440 1"),
    ("message", "message_idx_date", "432440 1"),
    ("message", "message_idx_handle", "432440 2241 1"),
    ("message", "message_idx_handle_id", "432440 2241"),
    ("message", "message_idx_other_handle", "432440 3604"),
    ("message", "message_idx_associated_message2", "57857 2"),
    ("message", "message_idx_cache_has_attachments", "432440 216220"),
    ("message", "message_idx_composite_scheduled_message", "432440 432440 216220"),
    ("message", "message_idx_expire_state", "432440 216220"),
    ("message", "message_idx_failed", "432440 432440 216220 36037"),
    ("message", "message_idx_is_read", "432440 216220 108110 108110"),
    ("message", "message_idx_is_scheduled_message", "0 0 0"),
    ("message", "message_idx_is_sent_is_from_me_error", "432440 216220 144147 33265"),
    ("message", "message_idx_schedule_state", "432440 216220"),
    ("message", "message_idx_thread_originator_guid", "432440 70"),
    ("message", "message_idx_was_downgraded", "432440 432440"),
    ("chat_message_join", "sqlite_autoindex_chat_message_join_1", "428703 905 1"),
    ("chat_message_join", "chat_message_join_idx_chat_id", "428703 905"),
    ("chat_message_join", "chat_message_join_idx_message_date_and_id", "428703 1 1"),
    ("chat_message_join", "chat_message_join_idx_message_date_id_chat_id", "428703 905 1 1"),
    ("chat_message_join", "chat_message_join_idx_message_date_only", "428703 1"),
    ("chat_message_join", "chat_message_join_idx_message_id_only", "428703 1"),
    ("chat_handle_join", "sqlite_autoindex_chat_handle_join_1", "1370 3 1"),
    ("chat_handle_join", "chat_handle_join_idx_handle_id", "1370 6"),
    ("chat", "sqlite_autoindex_chat_1", "492 1"),
    ("chat", "chat_idx_chat_identifier", "492 1"),
    ("chat", "chat_idx_chat_identifier_service_name", "492 1 1"),
    ("chat", "chat_idx_chat_room_name_service_name", "492 2 2"),
    ("chat", "chat_idx_group_id", "492 1"),
    ("chat", "chat_idx_is_archived", "492 492"),
    ("chat", "chat_idx_is_archived_is_filtered", "492 492 246"),
    ("chat", "chat_idx_is_filtered", "492 246"),
    ("handle", "sqlite_autoindex_handle_1", "244 1"),
    ("handle", "sqlite_autoindex_handle_2", "244 1 1"),
    ("handle", "handle_idx_id", "244 1 1"),
    ("handle", "handle_idx_person_centric_id", "0 0"),
    ("attachment", "sqlite_autoindex_attachment_1", "13267 1"),
    ("attachment", "attachment_idx_is_sticker", "13267 6634"),
    ("message_attachment_join", "sqlite_autoindex_message_attachment_join_1", "10814 2 1"),
    ("message_attachment_join", "message_attachment_join_idx_attachment_id", "10814 1"),
    ("message_attachment_join", "message_attachment_join_idx_message_id", "10814 2"),
  ]
}

/// The statements a database ran, taken a read at a time.
final class StatementRecorder: Sendable {
  private let statements = Locked<[String]>([])

  func record(_ statement: String) { statements.withLock { $0.append(statement) } }

  func take() -> [String] {
    statements.withLock { taken in
      defer { taken = [] }
      return taken
    }
  }
}
