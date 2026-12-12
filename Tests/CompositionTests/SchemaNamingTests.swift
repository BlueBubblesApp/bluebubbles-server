//  SchemaNamingTests
//  The naming rules in docs/NAMING.md, held against the schema SQLite actually builds.
//
//  The schema is read from a migrated in-memory `app.db` with `PRAGMA table_info`, never from
//  the source. Migrations are append-only, so a column's declaration is not its name: the
//  `create(table:)` that declared `last_active` is frozen and the rename lives in a later
//  migration, in another module. A scan of one file's declarations saw the schema as it was
//  on the day that file's tables were added, and once the tables moved out of
//  `AppDatabase.swift` it saw no columns at all and passed. The column floor below is what
//  stops a check over an empty schema passing again.

import BBPersistence
import BlueBubblesServerCore
import GRDB
import Testing

@Suite("The app.db schema follows docs/NAMING.md")
struct SchemaNamingTests {

  struct Column: Sendable {
    let table: String
    let name: String
    let type: String
  }

  struct ForeignKey: Sendable {
    let table: String
    let column: String
    let references: String
  }

  /// Every table and column of the schema after every migration.
  static func schema() async throws -> (columns: [Column], keys: [ForeignKey]) {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    return try await database.read { db in
      let tables = try String.fetchAll(
        db,
        sql: """
          SELECT name FROM sqlite_master WHERE type = 'table'
          AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations' ORDER BY name
          """)
      var columns: [Column] = []
      var keys: [ForeignKey] = []
      for table in tables {
        for row in try Row.fetchAll(db, sql: "PRAGMA table_info(\(table.quotedDatabaseIdentifier))")
        {
          columns.append(Column(table: table, name: row["name"], type: row["type"]))
        }
        for row in try Row.fetchAll(
          db, sql: "PRAGMA foreign_key_list(\(table.quotedDatabaseIdentifier))")
        {
          keys.append(ForeignKey(table: table, column: row["from"], references: row["table"]))
        }
      }
      return (columns, keys)
    }
  }

  /// Boolean columns named before the `is_` rule, which renaming would break on the wire
  /// (`has_avatar` reaches the contacts routes, `follow_redirects` the webhook API). A RATCHET:
  /// the set must equal what the schema holds, so a new one fails and a renamed one has to
  /// be struck off.
  static let booleansBeforeTheRule: Set<String> = [
    "contact.has_avatar", "webhook.follow_redirects",
  ]

  @Test("Every column is snake_case and every datetime says _at or _for")
  func columnsAreConsistent() async throws {
    let columns = try await Self.schema().columns
    // A floor: the schema had 0 columns as far as the last version of this check knew.
    #expect(columns.count >= 90, "only \(columns.count) columns; the schema did not build")

    let badCase = columns.filter { !Self.isSnakeCase($0.name) }.map { "\($0.table).\($0.name)" }
    #expect(
      badCase.isEmpty,
      Comment(
        rawValue: "Every app.db column is snake_case, because column names leak onto the "
          + "wire. Add a migration that renames it. Rule: docs/NAMING.md, Database.\n"
          + badCase.joined(separator: "\n")))

    let badTemporal =
      columns
      .filter { $0.type.uppercased() == "DATETIME" }
      .filter { !$0.name.hasSuffix("_at") && !$0.name.hasSuffix("_for") }
      .map { "\($0.table).\($0.name)" }
    #expect(
      badTemporal.isEmpty,
      Comment(
        rawValue: "A datetime column ends in `_at` (when it happened) or `_for` (when it is "
          + "aimed at). Add a migration that renames it. Rule: docs/NAMING.md, Database.\n"
          + badTemporal.joined(separator: "\n")))
  }

  @Test("Every boolean column starts with is_, outside the ones named before the rule")
  func booleansSayIs() async throws {
    let unprefixed = Set(
      try await Self.schema().columns
        .filter { $0.type.uppercased() == "BOOLEAN" && !$0.name.hasPrefix("is_") }
        .map { "\($0.table).\($0.name)" })
    let added = unprefixed.subtracting(Self.booleansBeforeTheRule).sorted()
    let gone = Self.booleansBeforeTheRule.subtracting(unprefixed).sorted()
    #expect(
      added.isEmpty, "A boolean column is named `is_…` (docs/NAMING.md, Database): \(added)")
    #expect(gone.isEmpty, "no longer in the schema; strike off: \(gone)")
  }

  @Test("Every table is singular and every foreign key is <table>_id")
  func tablesAndKeysAreNamed() async throws {
    let (columns, keys) = try await Self.schema()
    let tables = Set(columns.map(\.table))
    #expect(tables.count >= 10, "only \(tables.count) tables")

    // `address`, `status`: a word ending in a double s or `us` is singular.
    let plural = tables.filter {
      $0.hasSuffix("s") && !$0.hasSuffix("ss") && !$0.hasSuffix("us")
    }.sorted()
    #expect(
      plural.isEmpty,
      "Tables are singular, because a row is one of the thing (docs/NAMING.md): \(plural)")

    #expect(!keys.isEmpty, "no declared foreign key, so the rule below checked nothing")
    let misnamed = keys.filter { $0.column != "\($0.references)_id" }
      .map { "\($0.table).\($0.column) references \($0.references)" }
    #expect(
      misnamed.isEmpty,
      Comment(
        rawValue: "A foreign key is named `<table>_id`. Rule: docs/NAMING.md, Database.\n"
          + misnamed.joined(separator: "\n")))
  }

  /// snake_case, or a single lowercase word.
  static func isSnakeCase(_ name: String) -> Bool {
    guard let first = name.first, first.isLowercase else { return false }
    return name.allSatisfy { $0.isLowercase || $0.isNumber || $0 == "_" }
  }
}
