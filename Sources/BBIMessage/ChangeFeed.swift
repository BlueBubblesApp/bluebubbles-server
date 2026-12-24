//  ChangeFeed
//  The narrow reads the change detector walks: the commit counter, fingerprints paged by date
//  or by ROWID, when each chat was last read, and full rows for the few that changed. What the
//  search indexer reads is `SearchFeed`.
//
//  Every read here goes through `ReadOnlyDatabase.readOnWatchConnection`, never `read`: the
//  watch connection is one no request reads through, so a slow client read cannot delay a
//  tick, and with it every new-message event. That makes this file the one place a statement
//  joins that connection, and the cost rule below is what keeps it fit for it.
//
//  Kept apart from `+Messages` because these run on the detector's tick rather than once per
//  request. A column added to a fingerprint is paid on every tick, and the fingerprint
//  statements' plans are asserted in `ChangeDetectorTests` so neither can start to scan.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct ChangeFeed: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  /// Whether anything was committed to chat.db, as a comparable token. On the watch
  /// connection, where `data_version` is comparable from one tick to the next.
  package func changeToken() async throws -> Int {
    try await context.changeToken()
  }

  // MARK: - Change detection

  /// The highest ROWID in the table, for detecting a `chat.db` that was replaced. See
  /// `ChatDatabase.highestMessageRowID()`.
  package func maximumMessageRowID() async throws -> Int64? {
    try await context.highestMessageRowID()
  }

  /// The columns the change detector compares. Everything a message can change after it
  /// is written, and nothing else: no text, no blobs, no joins.
  static let fingerprintColumns: [String] = [
    "ROWID", "guid", "date", "date_read", "date_delivered", "date_played", "date_edited",
    "date_retracted", "did_notify_recipient", "error", "associated_message_type",
    "schedule_type", "schedule_state",
  ]

  /// Where a fingerprint page stopped: the `(date, ROWID)` of its last row.
  package struct FingerprintCursor: Sendable, Hashable {
    package let date: Int64
    package let rowID: Int64

    package init(date: Int64, rowID: Int64) {
      self.date = date
      self.rowID = rowID
    }
  }

  /// Fingerprints of every message dated after `floor`, oldest first, one page at a time.
  ///
  /// Keyset-paged on `(date, ROWID)` rather than `OFFSET`: SQLite re-walks the skipped rows
  /// for every OFFSET page, so a 20-page window cost far more than 20 pages, and a row
  /// Messages inserted between two pages shifted every offset after it, duplicating or
  /// skipping a row. Resuming from the last row seen is stable and walks the index once.
  ///
  /// Narrow on purpose. The detector compares a dozen numbers per row; decoding the whole
  /// 70-column row with its attributed-body and payload blobs to get at them was most of
  /// what a tick cost. `messages(rowIDs:)` hydrates the few rows that actually changed.
  package func messageFingerprints(
    after floor: Date,
    resumingFrom cursor: FingerprintCursor? = nil,
    limit: Int = 1000
  ) async throws -> [MessageFingerprintRow] {
    let sql = fingerprintQuery(after: floor, resumingFrom: cursor, limit: limit)
    let unit = dateUnit
    return try await database.readOnWatchConnection { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
        .mapRows(in: .chatDatabase) { try MessageFingerprintRow($0, dateUnit: unit) }
    }
  }

  /// Fingerprints of every message INSERTED after `rowID`, oldest first.
  ///
  /// The arrival query, where `messageFingerprints(after:)` is the sent-time query. A row's
  /// ROWID is assigned when Messages inserts it into this database; its `date` is when the
  /// sender sent it. Those diverge exactly when the Mac was offline, which is the case the
  /// date window cannot see: a message sent an hour before it lands is outside any sane
  /// recent-window and is still news.
  ///
  /// **It must be its own query, not a disjunction added to the other one.**
  /// `WHERE date > ? OR ROWID > ?` cannot seek two columns through one index, so SQLite degrades
  /// from `SEARCH … USING INDEX message_idx_date` to `SCAN`, walking every index entry where it
  /// had read a handful, at the detector's twice-a-second tick, on the oldest hardware this server
  /// supports. `ChangeDetectorTests` asserts the plan so that cannot be reintroduced.
  ///
  /// As its own query it is the cheapest access path SQLite has: ROWID IS the b-tree key, so this
  /// is a seek that returns nothing at all on a quiet Mac, against a date window that re-examines
  /// the same recent rows on every tick forever.
  package func messageFingerprints(
    afterRowID rowID: Int64,
    limit: Int = 1000
  ) async throws -> [MessageFingerprintRow] {
    let sql = fingerprintQuery(afterRowID: rowID, limit: limit)
    let unit = dateUnit
    return try await database.readOnWatchConnection { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
        .mapRows(in: .chatDatabase) { try MessageFingerprintRow($0, dateUnit: unit) }
    }
  }

  /// Every chat last read after `floor`, oldest read first.
  ///
  /// What `chat-read-status-changed` is detected from. Three columns, never the chat row: the
  /// `properties` blob is in that row and the detector compares one number.
  ///
  /// `SCAN chat`, because Apple indexes nothing on this column and we cannot add an index. That is
  /// affordable where the same scan of `message` is not: `chat` is one row per conversation, so
  /// the scan is short, and it returns nothing on every tick on which nobody read anything.
  ///
  /// Empty, not an error, on a schema without the column. Every supported macOS has it.
  package func chatReadMarks(readAfter floor: Date) async throws -> [ChatReadMark] {
    guard let sql = chatReadQuery(readAfter: floor) else { return [] }
    let unit = dateUnit
    return try await database.readOnWatchConnection { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
        .mapRows(in: .chatDatabase) { try ChatReadMark($0, dateUnit: unit) }
    }
  }

  /// The statement behind `chatReadMarks(readAfter:)`, or nil where the column is absent.
  func chatReadQuery(readAfter floor: Date) -> SQL? {
    guard profile.has("last_read_message_timestamp", on: .chat) else { return nil }
    let stamp = AppleTimestamp.from(floor, unit: dateUnit).rawValue
    return """
      SELECT c.ROWID, c.guid, c.last_read_message_timestamp FROM chat c
      WHERE c.last_read_message_timestamp > \(stamp)
      ORDER BY c.last_read_message_timestamp ASC
      """
  }

  /// The statement behind `messageFingerprints(afterRowID:)`, exposed for the plan test.
  func fingerprintQuery(
    afterRowID rowID: Int64,
    limit: Int
  ) -> SQL {
    let columns = profile.select(Self.fingerprintColumns, from: .message, alias: "m")
    // No `date` predicate at all, deliberately: adding one is what costs the index seek.
    return "SELECT \(sql: columns) FROM message m WHERE m.ROWID > \(rowID) "
      + "ORDER BY m.ROWID ASC LIMIT \(min(max(1, limit), 1000))"
  }

  /// The statement behind `messageFingerprints`, exposed so a test can ask SQLite for its
  /// plan: both page shapes must walk `message_idx_date` and neither may sort.
  func fingerprintQuery(
    after floor: Date,
    resumingFrom cursor: FingerprintCursor?,
    limit: Int
  ) -> SQL {
    let columns = profile.select(Self.fingerprintColumns, from: .message, alias: "m")
    var sql: SQL = "SELECT \(sql: columns) FROM message m WHERE "
    if let cursor {
      // One range scan from the cursor's date; only rows sharing that exact date are
      // re-examined, and the ROWID test drops the ones already seen.
      let (date, rowID) = (cursor.date, cursor.rowID)
      sql += "m.date >= \(date) AND (m.date > \(date) OR m.ROWID > \(rowID))"
    } else {
      sql += "m.date > \(AppleTimestamp.from(floor, unit: dateUnit).rawValue)"
    }
    // ROWID is the index's implicit trailing key, so this order comes straight off
    // `message_idx_date` with no temp b-tree.
    sql += " ORDER BY m.date ASC, m.ROWID ASC LIMIT \(min(max(1, limit), 1000))"
    return sql
  }

  /// Which of these messages have reached a chat: the ones with a `chat_message_join` row.
  ///
  /// The detector's gate. Messages commits the join after the message row, and a change
  /// announced in between goes out as `chats: []`. See `ChangeDetector.HeldArrivals`.
  package func messageRowIDsWithChat(among rowIDs: [Int64]) async throws -> Set<Int64> {
    var found: Set<Int64> = []
    for chunk in rowIDs.chunked(into: ChatDatabase.hydrationChunk) {
      let sql = chatJoinQuery(rowIDs: chunk)
      found.formUnion(
        try await database.readOnWatchConnection { db in
          try Int64.fetchAll(db, SQLRequest<Int64>(literal: sql))
        })
    }
    return found
  }

  /// The statement behind `messageRowIDsWithChat(among:)`, exposed for the plan test. It reads
  /// `message_id` alone, so it never touches `chat` or `message`.
  func chatJoinQuery(rowIDs: [Int64]) -> SQL {
    """
    SELECT DISTINCT cmj.message_id FROM chat_message_join cmj
    WHERE cmj.message_id IN (\(SQL.list(rowIDs)))
    """
  }

  /// Which of these messages are still in the table.
  ///
  /// How a canceled Send Later message is noticed: Messages deletes its row, so no query for
  /// what changed can return it. See `ChangeDetector.PendingScheduled`.
  package func existingMessages(among guids: [String]) async throws -> Set<String> {
    var found: Set<String> = []
    for chunk in guids.chunked(into: ChatDatabase.hydrationChunk) {
      let sql: SQL = "SELECT m.guid FROM message m WHERE m.guid IN (\(SQL.list(chunk)))"
      found.formUnion(
        try await database.readOnWatchConnection { db in
          try String.fetchAll(db, SQLRequest<String>(literal: sql))
        })
    }
    return found
  }

  /// The ROWIDs of the chats each message is in, by the message's ROWID.
  package func chatRowIDs(forMessages rowIDs: [Int64]) async throws -> [Int64: [Int64]] {
    var found: [Int64: [Int64]] = [:]
    for chunk in rowIDs.chunked(into: ChatDatabase.hydrationChunk) {
      let sql: SQL = """
        SELECT cmj.message_id, cmj.chat_id FROM chat_message_join cmj
        WHERE cmj.message_id IN (\(SQL.list(chunk)))
        """
      let pairs = try await database.readOnWatchConnection { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
          .mapRows(in: .chatDatabase) { row -> (Int64, Int64) in
            (try row.required("message_id"), try row.required("chat_id"))
          }
      }
      for (message, chat) in pairs { found[message, default: []].append(chat) }
    }
    return found
  }

  /// Full rows for the given ROWIDs, oldest first, on the watch connection. Chunked so a
  /// large changed set cannot exceed SQLite's bound-parameter limit.
  package func messages(rowIDs: [Int64]) async throws -> [IMessageRow] {
    try await context.hydrate(rowIDs: rowIDs, on: .watch)
  }
}
