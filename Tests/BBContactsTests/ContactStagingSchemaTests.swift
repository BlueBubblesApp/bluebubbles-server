//  ContactStagingSchemaTests
//  The rebuild's staging pair has the live tables' shape, and every write names every column.
//
//  A contact column is added by a migration, and then has to reach the staging tables, the
//  targeted upsert and the rebuild's copy. Missing the staging table made every rebuild throw;
//  missing either column list made that path silently never write it. The staging pair is now
//  derived from the live schema and the column lists are one array, and these hold both to
//  `PRAGMA table_info` on a fully migrated database.

import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBContacts

@Suite("The contact rebuild's staging schema")
struct ContactStagingSchemaTests {

  /// One column as `PRAGMA table_info` describes it, less its position.
  private struct Shape: Hashable, CustomStringConvertible {
    let name: String
    let type: String
    let notNull: Bool
    let defaultSQL: String?
    let primaryKeyIndex: Int

    var description: String {
      "\(name) \(type)\(notNull ? " NOT NULL" : "") default=\(defaultSQL ?? "-") pk=\(primaryKeyIndex)"
    }
  }

  private func shapes(of table: String, in db: Database) throws -> [Shape] {
    try db.columns(in: table).map {
      Shape(
        name: $0.name, type: $0.type, notNull: $0.isNotNull, defaultSQL: $0.defaultValueSQL,
        primaryKeyIndex: $0.primaryKeyIndex)
    }
  }

  /// `temp.contact_rebuild_…` → `contact_rebuild_…`, which `table_info` resolves in `temp`.
  private func bare(_ name: String) -> String {
    name.hasPrefix("temp.") ? String(name.dropFirst("temp.".count)) : name
  }

  private func migrated() throws -> (DatabaseQueue, ContactIndex) {
    let queue = try DatabaseQueue()
    let database = AppDatabase(queue: queue)
    try database.migrate(contributors: [ContactsSchema.self])
    return (queue, ContactIndex(database: database))
  }

  @Test("The staging tables have exactly the live tables' columns, types, defaults and keys")
  func stagingMatchesLive() async throws {
    let (queue, index) = try migrated()
    let rebuild = try index.beginRebuild(of: .macOS)
    defer { rebuild.discard() }

    let (stagedContact, liveContact, stagedAddress, liveAddress) = try await queue.read { db in
      (
        try shapes(of: bare(rebuild.tables.contact), in: db), try shapes(of: "contact", in: db),
        try shapes(of: bare(rebuild.tables.address), in: db),
        try shapes(of: "contact_address", in: db)
      )
    }
    #expect(stagedContact == liveContact)
    #expect(stagedAddress == liveAddress)
  }

  @Test("Every write names every live column, so none is left unwritten on one path")
  func writeColumnsCoverTheLiveTables() async throws {
    let (queue, _) = try migrated()
    let (contact, address) = try await queue.read { db in
      (
        Set(try db.columns(in: "contact").map(\.name)),
        Set(try db.columns(in: "contact_address").map(\.name))
      )
    }
    // Compared as sets, and both ways: a column here that the table lacks is a statement
    // that throws, and one the table has that is missing here is a column never written.
    #expect(Set(ContactIndex.contactWriteColumns) == contact)
    #expect(Set(ContactIndex.addressWriteColumns) == address)
    #expect(
      Set(ContactIndex.contactWriteColumns).count == ContactIndex.contactWriteColumns.count,
      "a column is listed twice")
  }

  @Test("A column a later migration adds reaches the staging table without an edit")
  func newColumnReachesStaging() async throws {
    // What a hand-written staging definition got wrong: this column would have been missing
    // from it, and the first rebuild's copy would have named a column the staging side lacked.
    let (queue, index) = try migrated()
    try await queue.write { db in
      try db.execute(sql: "ALTER TABLE contact ADD COLUMN pronunciation TEXT DEFAULT 'none'")
    }
    let rebuild = try index.beginRebuild(of: .macOS)
    defer { rebuild.discard() }

    let staged = try await queue.read { db in
      try shapes(of: bare(rebuild.tables.contact), in: db)
    }
    #expect(staged.contains { $0.name == "pronunciation" && $0.defaultSQL == "'none'" })
  }

  @Test("A rebuild through the derived tables commits what it staged")
  func rebuildRoundTrips() async throws {
    let (_, index) = try migrated()
    let rebuild = try index.beginRebuild(of: .macOS)
    try rebuild.add([
      ContactRecord(
        id: "macos:one", source: .macOS, firstName: "Staged", nickname: "S",
        externalID: "ext-1", phoneNumbers: ["+12025550143"],
        emailAddresses: ["someone@example.com"], hasAvatar: true)
    ])
    try rebuild.commit()

    let stored = try #require(try await index.contact(id: "macos:one"))
    #expect(stored.firstName == "Staged")
    #expect(stored.nickname == "S")
    #expect(stored.externalID == "ext-1")
    #expect(stored.hasAvatar)
    #expect(stored.emailAddresses == ["someone@example.com"])
    #expect(try await index.findContact(address: "+12025550143")?.id == "macos:one")
  }
}
