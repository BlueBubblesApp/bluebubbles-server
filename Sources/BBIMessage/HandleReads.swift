//  HandleReads
//  The `handle` table: every handle paged, one by address or by ROWID, and a page's worth by
//  ROWID at once.
//
//  Matched on `id` exactly. Normalized matching is `ContactIndex`'s, and doing it in both
//  places is how an email address came to resolve to a longer one ending in it.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct HandleReads: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  /// Every handle, paged.
  ///
  /// Backs `POST /api/v1/handle/query`. Ordered by ROWID rather than by address: the
  /// address ordering a user would expect depends on a collation chat.db does not define,
  /// and a stable order matters more here than a pretty one, because the client pages
  /// through it.
  package func handles(limit: Int = 1000, offset: Int = 0) async throws -> [HandleRow] {
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    let sql: SQL =
      "SELECT \(sql: columns) FROM handle h ORDER BY h.ROWID ASC LIMIT \(limit) OFFSET \(offset)"
    return try await database.read { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: sql)).mapRows(in: .chatDatabase) {
        try HandleRow($0)
      }
    }
  }

  /// One handle by address.
  ///
  /// Matched on `id` exactly. Deliberately not fuzzy: `ContactIndex` does the normalized
  /// matching, and doing it in both places produced the bug where `a@example.com`
  /// resolved to `bba@example.com`: suffix matching is right for phone numbers and
  /// catastrophic for emails.
  package func handle(address: String) async throws -> HandleRow? {
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    return try await database.read { db in
      try Row.fetchOne(
        db, sql: "SELECT \(columns) FROM handle h WHERE h.id = ? LIMIT 1",
        arguments: [address]
      )?.mapped(in: .chatDatabase) { try HandleRow($0) }
    }
  }

  package func handle(rowID: Int64) async throws -> HandleRow? {
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    return try await database.read { db in
      try Row.fetchOne(
        db, sql: "SELECT \(columns) FROM handle h WHERE h.ROWID = ?", arguments: [rowID]
      )?.mapped(in: .chatDatabase) { try HandleRow($0) }
    }
  }

  /// Handles by ROWID, for a page's worth of messages.
  package func handles(rowIDs: [Int64]) async throws -> [Int64: HandleRow] {
    let wanted = Array(Set(rowIDs))
    guard !wanted.isEmpty else { return [:] }
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    var result: [Int64: HandleRow] = [:]
    for chunk in wanted.chunked(into: ChatDatabase.hydrationChunk) {
      let sql: SQL = "SELECT \(sql: columns) FROM handle h WHERE h.ROWID IN (\(SQL.list(chunk)))"
      let rows = try await database.read { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql)).mapRows(in: .chatDatabase) {
          try HandleRow($0)
        }
      }
      for row in rows { result[row.rowID] = row }
    }
    return result
  }
}
