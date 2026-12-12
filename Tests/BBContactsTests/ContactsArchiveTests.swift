//  ContactsArchiveTests
//  The contacts section of an export, read and written as records by the module that owns it,
//  and the migration that makes a contact's identity required.
//
//  The failure these exist for: a restored contact with no `id` was written column by column,
//  and the next contact listing read it through GRDB's trapping subscript and ended the
//  process. Now the archive's rows are decoded before anything is written, the column is
//  NOT NULL, and the index decodes what it reads, so each of those three would have to fail
//  for the crash to come back.

import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBContacts

@Suite("The contacts archive")
struct ContactsArchiveTests {

  private func migrated() throws -> (AppDatabase, ContactIndex) {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    return (database, ContactIndex(database: database))
  }

  private func row(_ values: [String: ArchivedValue]) -> ArchivedRow {
    ArchivedRow(values: values)
  }

  private static let contact: [String: ArchivedValue] = [
    "id": .text("macos:one"), "source": .integer(0), "first_name": .text("Test"),
    "last_name": .text("Person"), "updated_at": .text("2026-01-01 00:00:00.000"),
  ]

  // MARK: Round trip

  @Test("What the index holds comes back as it was, addresses and switches included")
  func roundTrips() async throws {
    let (source, sourceIndex) = try migrated()
    try await sourceIndex.upsert([
      ContactRecord(
        id: "macos:one", source: .macOS, firstName: "Test", lastName: "Person",
        nickname: "TP", externalID: "ext-1", phoneNumbers: ["+1 (202) 555-0143"],
        emailAddresses: ["someone@example.com"],
        account: ContactAccount(kind: .iCloud, name: "iCloud"), hasAvatar: true)
    ])
    try await sourceIndex.setEnabled(false, ids: ["macos:one"])
    let archive = try await source.read { db in try ContactsArchive.archive(from: db) }
    #expect(ContactsArchive.recordCount(in: archive) == 1)

    // Through JSON, as an archive file is.
    let file = try JSONEncoder().encode(archive)
    let decoded = try JSONDecoder().decode([String: [ArchivedRow]].self, from: file)

    let (target, targetIndex) = try migrated()
    let written = try await target.write { db in try ContactsArchive.restore(decoded, into: db) }
    #expect(written == 1)

    let before = try await source.read { db in try ContactsArchive.archive(from: db) }
    let after = try await target.read { db in try ContactsArchive.archive(from: db) }
    #expect(after == before)
    let restored = try #require(try await targetIndex.contact(id: "macos:one"))
    #expect(restored.phoneNumbers == ["+1 (202) 555-0143"])
    #expect(restored.account?.kind == .iCloud)
    #expect(try await targetIndex.count() == 0, "the switched-off contact came back on")
  }

  @Test("A contact row carries exactly the columns the index writes")
  func columnsAreTheIndexColumns() throws {
    let contact = try ContactsArchive.Contact(row: row(Self.contact).row)
    #expect(Set(contact.columns.keys) == Set(ContactIndex.contactWriteColumns))
    let address = try ContactsArchive.Address(
      row: row([
        "normalized": .text("12025550143"), "reversed": .text("34105520221"),
        "kind": .integer(0), "contact_id": .text("macos:one"),
      ]).row)
    #expect(Set(address.columns.keys) == Set(ContactIndex.addressWriteColumns))
  }

  // MARK: Refusals

  @Test("A contact with no id refuses the section, and the index is as it was")
  func nullIdentityIsRefused() async throws {
    let (database, index) = try migrated()
    try await index.upsert([
      ContactRecord(id: "macos:kept", source: .macOS, firstName: "Kept")
    ])
    var values = Self.contact
    values["id"] = .null
    let nameless = row(values)

    await #expect(throws: (any Error).self) {
      _ = try await database.write { db in
        try ContactsArchive.restore(["contact": [nameless]], into: db)
      }
    }
    // The listing an unreadable row must not end the process on, and the contact it must
    // still find.
    #expect(try await index.page(limit: 10, offset: 0).map(\.id) == ["macos:kept"])
  }

  @Test("A value of the wrong kind refuses the section rather than landing")
  func mistypedValueIsRefused() async throws {
    let (database, index) = try migrated()
    var values = Self.contact
    values["source"] = .text("lots")
    let mistyped = row(values)
    await #expect(throws: (any Error).self) {
      _ = try await database.write { db in
        try ContactsArchive.restore(["contact": [mistyped]], into: db)
      }
    }
    #expect(try await index.count() == 0)
  }

  @Test("A row from before a defaulted column takes the default, as an INSERT would")
  func missingDefaultedColumnTakesDefault() async throws {
    let (database, index) = try migrated()
    // An archive written before `has_avatar` existed has no such key.
    let old = row(Self.contact)
    _ = try await database.write { db in
      try ContactsArchive.restore(["contact": [old]], into: db)
    }
    #expect(try await index.contact(id: "macos:one")?.hasAvatar == false)
  }

  // MARK: Reads that do not trap

  @Test("A row nothing here could write makes a read throw, not end the process")
  func handWrittenRowThrows() async throws {
    let queue = try DatabaseQueue()
    let database = AppDatabase(queue: queue)
    try database.migrate(contributors: [ContactsSchema.self])
    let index = ContactIndex(database: database)
    try await queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO contact (id, source, has_avatar, updated_at)
          VALUES ('macos:odd', 0, 'not a bool', '2026-01-01 00:00:00.000')
          """)
    }
    await #expect(throws: (any Error).self) {
      _ = try await index.page(limit: 10, offset: 0)
    }
  }

  // MARK: The migration

  @Test("contact.id becomes NOT NULL; the nameless row goes, everything else stays")
  func requireContactIDMigration() async throws {
    let queue = try DatabaseQueue()
    let database = AppDatabase(queue: queue)
    var migrator = DatabaseMigrator()
    ContactsSchema.registerSchemaBeforeTimestampRename(in: &migrator)
    ContactsSchema.registerSchema(in: &migrator)
    try migrator.migrate(queue, upTo: "contacts.addContactChangeTracking")

    try await queue.write { db in
      try db.execute(
        sql: """
          INSERT INTO contact (id, source, first_name, updated_at, content_hash, has_avatar)
          VALUES ('macos:one', 0, 'Kept', '2026-01-01 00:00:00.000', 'digest', 1);
          INSERT INTO contact (id, source, first_name, updated_at)
          VALUES (NULL, 1, 'Nameless', '2026-01-01 00:00:00.000');
          INSERT INTO contact_address (normalized, reversed, kind, contact_id, raw)
          VALUES ('12025550143', '34105520221', 0, 'macos:one', '+1 (202) 555-0143');
          INSERT INTO contact_disabled (contact_id, disabled_at)
          VALUES ('macos:one', '2026-01-02 00:00:00.000');
          """)
    }
    let columnsBefore = try await queue.read { db in try db.columns(in: "contact").map(\.name) }

    try migrator.migrate(queue)

    try await queue.read { db in
      let columns = try db.columns(in: "contact")
      #expect(columns.map(\.name) == columnsBefore, "the rebuild moved or lost a column")
      #expect(columns.first { $0.name == "id" }?.isNotNull == true)
      #expect(try String.fetchAll(db, sql: "SELECT first_name FROM contact") == ["Kept"])
      #expect(
        try String.fetchOne(db, sql: "SELECT content_hash FROM contact WHERE id = 'macos:one'")
          == "digest")
      // Not cascaded away while the old table was dropped.
      #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact_address") == 1)
      #expect(try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact_disabled") == 1)
      #expect(try db.indexes(on: "contact").map(\.name).contains("contact_on_external_id"))
      #expect(try Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty)
    }

    // And it holds: a NULL id is refused by the table itself now.
    await #expect(throws: DatabaseError.self) {
      try await queue.write { db in
        try db.execute(
          sql: "INSERT INTO contact (id, source, updated_at) VALUES (NULL, 0, '2026-01-01')")
      }
    }
    // The cascade still works on the rebuilt table.
    let index = ContactIndex(database: database)
    try await index.remove(ids: ["macos:one"])
    #expect(
      try await queue.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact_address")
      } == 0)
  }

  @Test("A fresh install and an upgraded one end with the same contact table")
  func freshAndUpgradedAgree() async throws {
    let fresh = try DatabaseQueue()
    try AppDatabase(queue: fresh).migrate(contributors: [ContactsSchema.self])
    let upgraded = try DatabaseQueue()
    var migrator = DatabaseMigrator()
    ContactsSchema.registerSchemaBeforeTimestampRename(in: &migrator)
    ContactsSchema.registerSchema(in: &migrator)
    try migrator.migrate(upgraded, upTo: "contacts.addContactChangeTracking")
    try migrator.migrate(upgraded)

    func shape(_ queue: DatabaseQueue) async throws -> [String] {
      try await queue.read { db in
        try String.fetchAll(
          db,
          sql: """
            SELECT name || ':' || COALESCE(sql, '') FROM sqlite_master
            WHERE tbl_name = 'contact' ORDER BY name
            """)
      }
    }
    #expect(try await shape(fresh) == shape(upgraded))
  }
}
