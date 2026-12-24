//  IntrospectedSchemaTests
//  One introspection for both of Apple's databases, read once, with each caller's answer to
//  what an absent column becomes kept exactly as it was.
//
//  `chat.db` leaves an absent column OUT, so the serializer omits the key; the sticker store
//  selects it as NULL, so its routes keep every key. The two are different on purpose (see
//  `IntrospectedSchema`), and these pin both against real SQLite files, so a change to the
//  shared type cannot move either one.

import BBCore
import BBIMessage
import BBPersistence
import Foundation
import GRDB
import Testing

@Suite("Introspected schema")
struct IntrospectedSchemaTests {

  // MARK: Detection

  @Test("Detection reads the wanted tables, and a wanted table the file lacks has no columns")
  func detectsWantedTables() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let schema = try await IntrospectedSchema.detect(
      in: fixture.database, tables: ["message", "no_such_table"])

    #expect(schema.tables.contains("chat"), "the table list is the whole file's")
    #expect(schema.columns(of: "message") == (try await fixture.database.columns(of: "message")))
    #expect(schema.columns(of: "no_such_table").isEmpty)
    #expect(schema.columns(of: "chat").isEmpty, "a table not asked for is not read")
  }

  @Test("The chat.db profile is the introspection, so the two agree on every table")
  func profileMatchesIntrospection() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    for table in SchemaTable.allCases {
      #expect(
        fixture.profile.schema.columns(of: table.rawValue)
          == (try await fixture.database.columns(of: table.rawValue)))
    }
    #expect(fixture.profile.messageColumns == fixture.profile.schema.columns(of: "message"))
  }

  // MARK: What an absent column becomes

  @Test("chat.db: an absent column is left out of the select list, never selected as NULL")
  func chatDatabaseOmitsAbsentColumns() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let list = fixture.profile.select(
      ["ROWID", "no_such_column", "guid"], from: .message, alias: "m")
    #expect(list == #"m."ROWID", m."guid""#)
    #expect(!list.contains("NULL"))
  }

  @Test("Sticker store: an absent column is selected as NULL under its name")
  func stickerStoreSubstitutesNull() {
    let schema = IntrospectedSchema(
      tables: ["ZMANAGEDSTICKER"], columns: ["ZMANAGEDSTICKER": ["Z_PK", "ZIDENTIFIER"]])
    let list = schema.selectSubstitutingNull(
      [("pk", "Z_PK"), ("identifier", "hex(ZIDENTIFIER)"), ("name", "ZNAME")],
      from: "ZMANAGEDSTICKER", alias: "s")
    #expect(list == "s.Z_PK AS pk, hex(s.ZIDENTIFIER) AS identifier, NULL AS name")
  }

  @Test("Sticker store columns match without regard to case, as SQLite resolves them")
  func stickerColumnsIgnoreCase() {
    let schema = IntrospectedSchema(
      tables: ["ZMANAGEDSTICKER"], columns: ["ZMANAGEDSTICKER": ["z_pk", "ZName"]])
    #expect(
      schema.selectSubstitutingNull(
        [("pk", "Z_PK"), ("name", "ZNAME")], from: "ZMANAGEDSTICKER", alias: "s")
        == "s.Z_PK AS pk, s.ZNAME AS name")
    #expect(schema.has(ignoringCase: "ZNAME", on: "ZMANAGEDSTICKER"))
    #expect(!schema.has("ZNAME", on: "ZMANAGEDSTICKER"), "the exact form stays exact")
  }

  // MARK: Read once

  @Test("The sticker store's schema is read at open and never again")
  func stickerSchemaIsReadOnce() async throws {
    let path = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-stickers-schema-\(UUID().uuidString).sqlite").path
    defer { try? FileManager.default.removeItem(atPath: path) }
    let queue = try DatabaseQueue(path: path)
    try await queue.write { db in
      try db.execute(
        sql: """
          CREATE TABLE ZMANAGEDSTICKER (
              Z_PK INTEGER PRIMARY KEY, ZTYPE INTEGER, ZIDENTIFIER BLOB, ZEXTERNALURI VARCHAR,
              ZLIBRARYINDEX FLOAT, ZSANITIZEDPROMPT VARCHAR
          );
          CREATE TABLE ZMANAGEDREPRESENTATION (
              Z_PK INTEGER PRIMARY KEY, ZSTICKER INTEGER, ZIDENTIFIER BLOB, ZROLE VARCHAR,
              ZUTI VARCHAR, ZINDEX INTEGER, ZDATA BLOB
          );
          INSERT INTO ZMANAGEDSTICKER VALUES
              (1, 1, X'7608FF1D006B4E00B15ADDB5001BCBF6', 'sticker:///user/identifier/a', 1.0,
               NULL);
          """)
    }
    try queue.close()

    let statements = Locked<[String]>([])
    let database = try ReadOnlyDatabase(
      path: path, observingStatements: { statement in statements.withLock { $0.append(statement) } }
    )
    let repository = try await StickerRepository.open(database: database)
    let atOpen = statements.withLock { $0 }.filter { $0.contains("table_info") }.count
    #expect(atOpen == 2, "one table_info per table at open")

    _ = try await repository.stickers()
    _ = try await repository.sticker(identifier: "7608FF1D-006B-4E00-B15A-DDB5001BCBF6")
    _ = try await repository.genmoji()
    #expect(try await repository.keepsGenmoji())

    let after = statements.withLock { $0 }.filter { $0.contains("table_info") }.count
    #expect(after == atOpen, "a read went back to PRAGMA table_info")
  }
}
