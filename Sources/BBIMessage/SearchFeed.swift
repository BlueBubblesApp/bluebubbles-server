//  SearchFeed
//  The reads the message search index is built and reconciled from: each message's searchable
//  text, which ROWIDs still exist, the one row that identifies this copy of `chat.db`, and the
//  commit counter and highest ROWID it checks its progress against.
//
//  Kept apart from `ChangeFeed` because they answer a different question on a different
//  schedule: the detector asks "what moved" twice a second, the indexer asks "what does this
//  say" a page at a time. What the index STORES, and every statement against it, is
//  `SearchIndexStore`; this file only reads `chat.db`.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct SearchFeed: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  /// Whether anything was committed to chat.db since the indexer last looked. The commit
  /// counter the detector reads, on the same watch connection, so the two compare alike.
  package func changeToken() async throws -> Int {
    try await context.changeToken()
  }

  /// The highest ROWID in the table: the ceiling a backfill walks to. A seek on the watch
  /// connection; see `ChatDatabase.highestMessageRowID()`.
  package func maximumMessageRowID() async throws -> Int64? {
    try await context.highestMessageRowID()
  }

  /// One message's searchable words, already resolved from wherever they live.
  package struct SearchableText: Sendable {
    package let rowID: Int64
    package let text: String

    package init(rowID: Int64, text: String) {
      self.rowID = rowID
      self.text = text
    }
  }

  /// Messages in arrival order from a cursor, with their text resolved for the index.
  ///
  /// Resolution is the point of this living here rather than in the indexer: the `text`
  /// column is authoritative when it has anything in it, and empty on macOS 26 for almost
  /// everything, where the words are in `attributedBody`. That rule and the decoder are both
  /// this module's, and an indexer reimplementing either would be a second answer to
  /// "what does this message say".
  ///
  /// Rows that resolve to nothing are DROPPED rather than indexed empty: an attachment with
  /// no caption, a tapback, a row whose body will not decode. They are not searchable by
  /// text and a row for each would be a row per message in the index for no matches.
  ///
  /// `ROWID > ? ORDER BY ROWID ASC` seeks the integer primary key and never scans; it is the
  /// same statement shape `fingerprintQuery(afterRowID:)` uses, for the same reason.
  package func searchableText(
    afterRowID rowID: Int64, limit: Int = 500
  ) async throws -> [SearchableText] {
    let columns = profile.select(["ROWID", "text", "attributedBody"], from: .message, alias: "m")
    let bounded = min(max(1, limit), 2000)
    let rows: [(Int64, String?, Data?)] = try await database.read { db in
      try Row.fetchAll(
        db,
        SQLRequest<Row>(
          literal: "SELECT \(sql: columns) FROM message m WHERE m.ROWID > \(rowID) "
            + "ORDER BY m.ROWID ASC LIMIT \(bounded)")
      ).mapRows(in: .chatDatabase) {
        try ($0.required("ROWID"), $0.optional("text"), $0.optional("attributedBody"))
      }
    }
    return rows.compactMap(Self.searchable)
  }

  /// One row's words by the same rule the wire `text` uses, `IMessageRow.universalText`, or
  /// nil when it says nothing.
  private static func searchable(_ row: (Int64, String?, Data?)) -> SearchableText? {
    let (rowID, text, blob) = row
    guard
      let words = IMessageRow.universalText(
        text: text, attributedBody: blob, logMetadata: ["rowID": .stringConvertible(rowID)]),
      !words.isEmpty
    else { return nil }
    return SearchableText(rowID: rowID, text: words)
  }

  /// The searchable text of specific rows, for re-reading a message that changed.
  ///
  /// Separate from the cursor walk because it answers a different question: that one asks
  /// "what is next", this one asks "what does THIS say now". A row that has lost its text —
  /// an unsent message — is absent from the result rather than returned empty, which is what
  /// tells the caller to remove it from the index rather than rewrite it.
  package func searchableText(rowIDs: [Int64]) async throws -> [SearchableText] {
    guard !rowIDs.isEmpty else { return [] }
    let columns = profile.select(["ROWID", "text", "attributedBody"], from: .message, alias: "m")
    // Literal integers: these are `Int64` values this server read out of chat.db or its own
    // index, never anything a client sent. The same reasoning as the
    // `ResolvedMessageQuery.searches` splice in `MessageQueryPlan`.
    let list = rowIDs.map(String.init).joined(separator: ",")
    let rows: [(Int64, String?, Data?)] = try await database.read { db in
      try Row.fetchAll(
        db, sql: "SELECT \(columns) FROM message m WHERE m.ROWID IN (\(list))"
      ).mapRows(in: .chatDatabase) {
        try ($0.required("ROWID"), $0.optional("text"), $0.optional("attributedBody"))
      }
    }
    return rows.compactMap(Self.searchable)
  }

  /// Which `message.ROWID`s in a window still exist.
  ///
  /// For reconciling anything built by walking ROWIDs upward against a table rows can leave.
  /// A window rather than the whole table, because the caller compares it against a set of
  /// the same shape and neither wants four hundred thousand integers in memory at once.
  ///
  /// `BETWEEN` on the integer primary key is a range scan of the b-tree and reads only the
  /// keys, so the cost is the window and not the table.
  package func messageRowIDs(from lower: Int64, through upper: Int64) async throws -> Set<Int64> {
    guard upper >= lower else { return [] }
    return try await database.read { db in
      Set(
        try Int64.fetchAll(
          db,
          SQLRequest<Int64>(
            literal: "SELECT ROWID FROM message WHERE ROWID BETWEEN \(lower) AND \(upper)")))
    }
  }

  /// The `guid` at a given ROWID, or nil when no row has that id any more.
  ///
  /// For asking "is this the same database I was built from". `message.ROWID` is
  /// `AUTOINCREMENT`, so an id is never reused within one file: a DIFFERENT guid back from
  /// this is proof the file was replaced, and nil only says that one message is gone.
  ///
  /// An integer-primary-key seek, the same shape and cost as `maximumMessageRowID`.
  package func messageGUID(rowID: Int64) async throws -> String? {
    try await database.read { db in
      try String.fetchOne(
        db, sql: "SELECT guid FROM message WHERE ROWID = ?", arguments: [rowID])
    }
  }

  /// The oldest row still in the table, as the pair that identifies this database.
  ///
  /// The LOWEST id rather than the highest, because the point is to pick a row that will
  /// still be there later: the newest message is the one most likely to be deleted, undone
  /// or replaced within the minute.
  package func oldestMessageIdentity() async throws -> (rowID: Int64, guid: String)? {
    try await database.read { db in
      guard
        let row = try Row.fetchOne(
          db, sql: "SELECT ROWID, guid FROM message ORDER BY ROWID ASC LIMIT 1")
      else { return nil }
      return try row.mapped(in: .chatDatabase) { row in
        guard let guid = row.optional("guid") as String? else { return nil }
        return (try row.required("ROWID"), guid)
      }
    }
  }
}
