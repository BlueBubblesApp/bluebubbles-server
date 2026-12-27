//  IntrospectedSchema
//  Which columns each table of one of Apple's databases carries, read once when it is opened.
//
//  Apple owns `chat.db`, `stickers.stickerdb` and the call log and changes each per release, in
//  both directions, so no query names a column it has not first seen in the file. This is the
//  one place that finds out: `SchemaProfile` holds one for `chat.db`, `StickerRepository` one
//  for the sticker store and `CallHistoryRepository` one for the call log, and each builds its
//  `SELECT` lists from it. Here, beside `ReadOnlyDatabase`, rather than in BBIMessage, because
//  the call log is read from BBSystem, which cannot reach BBIMessage: a second introspection
//  there was a second column filter without the identifier quoting `select` applies.
//
//  Read ONCE, at open. A schema cannot change under a running server (Apple migrates these
//  files at an OS update, which restarts everything reading them), and a `PRAGMA table_info`
//  per query is a round trip on the connection every request shares.
//
//  **What an absent column becomes is the CALLER's decision, and the two callers decide
//  differently on purpose.** The wire is what fixes each:
//
//    - `select(_:from:alias:)` leaves it out. `chat.db` rows feed serializers whose contract
//      is that a field absent from the schema is ABSENT from the JSON, not null: a client
//      tells "this macOS has no such thing" from "this message has none" by the key.
//    - `selectSubstitutingNull(_:from:alias:)` selects `NULL AS name`. The sticker routes send
//      every key on every response, null when there is no value, so a missing column reads as
//      no value and the response keeps its shape.
//
//  Both are spelled out at each call site, so a query cannot pick one up by accident.

import Foundation

/// The columns each table of one database carries.
package struct IntrospectedSchema: Sendable, Equatable {

  /// Every table in the file, whether or not its columns were read.
  package let tables: Set<String>

  /// Columns by table, exactly as `PRAGMA table_info` spells them.
  private let columnsByTable: [String: Set<String>]

  package init(tables: Set<String>, columns: [String: Set<String>]) {
    self.tables = tables
    self.columnsByTable = columns
  }

  /// Reads the table list and the columns of each of `wanted`.
  ///
  /// A table in `wanted` that the file lacks has no columns, rather than throwing: whether
  /// that is fatal is for the caller to say, as `SchemaProfile.detect` does for `message`.
  package static func detect(
    in database: ReadOnlyDatabase, tables wanted: [String]
  ) async throws -> IntrospectedSchema {
    try await detect(in: database, tablesWhere: Set(wanted).contains)
  }

  /// Reads the table list and the columns of each table `wanted` accepts.
  ///
  /// For a file whose table names are not constants: Core Data names a many-to-many table
  /// after entity numbers the model compiler assigns, so the call log's join table is found
  /// by its shape.
  package static func detect(
    in database: ReadOnlyDatabase, tablesWhere wanted: (String) -> Bool
  ) async throws -> IntrospectedSchema {
    let tables = try await database.tables()
    var columns: [String: Set<String>] = [:]
    for table in tables.sorted() where wanted(table) {
      columns[table] = try await database.columns(of: table)
    }
    return IntrospectedSchema(tables: tables, columns: columns)
  }

  /// The columns `table` carries, empty for a table that was not read or is not there.
  package func columns(of table: String) -> Set<String> {
    columnsByTable[table] ?? []
  }

  /// Whether `table` carries `column`, spelled exactly as the file spells it.
  package func has(_ column: String, on table: String) -> Bool {
    columns(of: table).contains(column)
  }

  /// Whether `table` carries `column`, in any case. SQLite resolves identifiers without
  /// regard to case, which is what a Core Data store's `Z` columns are matched by.
  package func has(ignoringCase column: String, on table: String) -> Bool {
    let wanted = column.uppercased()
    return columns(of: table).contains { $0.uppercased() == wanted }
  }

  // MARK: - Select lists

  /// `alias."column"` for each requested column the table carries; the rest are LEFT OUT.
  ///
  /// For a row whose serializer omits a field the schema lacks. Returns what it left out
  /// too, for the caller to log.
  package func select(
    _ requested: [String], from table: String, alias: String? = nil
  ) -> (list: String, missing: [String]) {
    let available = columns(of: table)
    let prefix = alias.map { "\($0)." } ?? ""
    let usable = requested.filter { available.contains($0) }
    let missing =
      usable.count == requested.count ? [] : Set(requested).subtracting(available).sorted()
    return (usable.map { "\(prefix)\"\($0)\"" }.joined(separator: ", "), missing)
  }

  /// `alias.COLUMN AS name` for each wanted column the table carries, and `NULL AS name` for
  /// the rest, so every name is always in the row.
  ///
  /// For a row whose wire shape sends every key. `wanted` is `(name, expression)` pairs, and
  /// an expression is a column or `hex(COLUMN)`: the sticker store's identifiers are 16-byte
  /// UUID blobs, read as hex. Matched without regard to case; see `has(ignoringCase:on:)`.
  package func selectSubstitutingNull(
    _ wanted: [(name: String, expression: String)], from table: String, alias: String
  ) -> String {
    wanted.map { name, expression in
      let isHex = expression.hasPrefix("hex(") && expression.hasSuffix(")")
      let column = isHex ? String(expression.dropFirst(4).dropLast()) : expression
      guard has(ignoringCase: column, on: table) else { return "NULL AS \(name)" }
      return isHex ? "hex(\(alias).\(column)) AS \(name)" : "\(alias).\(column) AS \(name)"
    }
    .joined(separator: ", ")
  }
}
