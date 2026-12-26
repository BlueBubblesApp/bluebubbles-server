//  ArchiveContributionTests
//  Every table the server builds is accounted for: carried by a section, or left out with a
//  reason, by name.
//
//  An export that skips a table it cannot find lets a migration that renames one drop it
//  from every backup with nothing failing. The names live with the module that owns them
//  (`ArchiveAccounting`), and these hold each list to the schema the
//  module actually builds: a renamed table is a name that no longer exists, a new one is a
//  table nobody accounted for, and either fails here. A schema no section carries as rows is
//  listed table by table in `ServerExporter.unarchivedSchemas`, so a new schema fails too.
//
//  Also here: an archive in the format a released build writes restores, so a backup
//  anybody already has is not orphaned by where the reads live; and a contact
//  with no identity in an archive is refused end to end, with the server able to list
//  contacts afterwards.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAuth
import BBBuiltIns
import BBContacts
import BBPersistence
import BBSettings
import BBTestSupport
import BlueBubblesServerCore
import Foundation
import GRDB
import Logging
import Testing

@testable import BBExport

@Suite("Archive contributors", .serialized)
struct ArchiveContributionTests {

  /// The tables a schema creates when it is migrated on its own.
  private func tables(createdBy schema: any SchemaContributor.Type) async throws -> Set<String> {
    let database = try AppDatabase.inMemory(contributors: [schema])
    return try await database.read { db in
      Set(
        try String.fetchAll(
          db,
          sql: """
            SELECT name FROM sqlite_master
            WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name <> 'grdb_migrations'
            """))
    }
  }

  @Test("Each module carrying tables names every table its schema creates, and nothing else")
  func everyTableIsAccountedFor() async throws {
    #expect(!ServerExporter.accounts.isEmpty)
    for account in ServerExporter.accounts {
      let name = String(describing: account)
      let created = try await tables(createdBy: account.schema)
      let archived = Set(account.archivedTables)
      let unarchived = Set(account.unarchivedTables.keys)

      #expect(
        archived.isDisjoint(with: unarchived),
        "\(name): a table is both carried and left out")
      #expect(
        archived.subtracting(created).isEmpty,
        "\(name) carries tables its schema does not create, so a rename left them behind: \(archived.subtracting(created).sorted())"
      )
      #expect(
        unarchived.subtracting(created).isEmpty,
        "\(name) leaves out tables that do not exist: \(unarchived.subtracting(created).sorted())"
      )
      #expect(
        created.subtracting(archived).subtracting(unarchived).isEmpty,
        "\(name): tables nobody decided whether to export: \(created.subtracting(archived).subtracting(unarchived).sorted())"
      )
      for (table, reason) in account.unarchivedTables {
        #expect(!reason.isEmpty, "\(table) is left out with no reason")
      }
    }
  }

  /// The other half: a schema no section carries as rows is still a decision, table by table.
  /// A new `SchemaContributor`, or a new table in one of these, fails here until somebody says
  /// whether a backup carries it.
  @Test("Every schema the server builds is carried by a module or left out, table by table")
  func everySchemaIsAccountedFor() async throws {
    let carried = Set(ServerExporter.accounts.map { $0.schema.schemaNamespace })
    let leftOut = Set(ServerExporter.unarchivedSchemas.keys)
    let built = Set(AppSchema.contributors.map { $0.schemaNamespace })

    #expect(ServerExporter.accounts.count == carried.count, "a schema is accounted for twice")
    #expect(carried.isDisjoint(with: leftOut), "a schema is both carried and left out")
    #expect(
      built.subtracting(carried).subtracting(leftOut).isEmpty,
      "schemas nobody decided whether to export: \(built.subtracting(carried).subtracting(leftOut).sorted())"
    )
    #expect(
      carried.union(leftOut).subtracting(built).isEmpty,
      "accounted for, and not a schema the server builds: \(carried.union(leftOut).subtracting(built).sorted())"
    )

    for schema in AppSchema.contributors {
      guard let decisions = ServerExporter.unarchivedSchemas[schema.schemaNamespace] else {
        continue
      }
      let created = try await tables(createdBy: schema)
      #expect(
        Set(decisions.keys) == created,
        "\(schema.schemaNamespace): decided \(decisions.keys.sorted()), creates \(created.sorted())"
      )
      for (table, reason) in decisions {
        #expect(!reason.isEmpty, "\(table) is left out with no reason")
      }
    }
  }

  @Test("The sections stored as table rows are exactly the ones with a contributor or a table")
  func contributedSections() {
    #expect(Set(ServerExporter.contributors.keys) == [.contacts, .accessControl])
    #expect(
      Set(ServerExporter.tables.keys) == [.webhooks, .scheduledMessages, .devices, .clientBackups])
  }

  /// Every table a module says it carries is in some section, and every section's table is
  /// one a module says it carries: a table named in only one direction is one a backup
  /// silently drops or silently gains.
  @Test("Each carried table is in exactly one section")
  func carriedTablesHaveSections() {
    let declared = ServerExporter.accounts.flatMap { $0.archivedTables }
    let sectioned =
      ServerExporter.contributors.values.flatMap { $0.archivedTables }
      + ServerExporter.tables.values.map(\.table)
    #expect(declared.sorted() == sectioned.sorted())
    #expect(Set(declared).count == declared.count, "a table is carried by two sections")
  }

  // MARK: The format

  private let logger = Logger(label: "bluebubbles.test.archive")

  private func harness() async throws -> (AppDatabase, SettingsStore, URL) {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let settings = try await TestSettings.store(database: database)
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-archive-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (database, settings, root)
  }

  /// An archive whose two record sections are replaced with `contacts` and `access`, as raw
  /// JSON, and the importer that reads it.
  private func archive(
    contacts: String, access: String
  ) async throws -> (ServerImporter, ServerImporter.Inspection, AppDatabase, URL) {
    let (source, sourceSettings, root) = try await harness()
    let report = try await ServerExporter(
      database: source, settings: sourceSettings, services: BuiltInManifests.all,
      serverVersion: "test", logger: logger
    ).export(sections: [.contacts, .accessControl], to: root)

    let (target, targetSettings, _) = try await harness()
    let importer = ServerImporter(
      database: target, settings: targetSettings, services: BuiltInManifests.all,
      logger: logger)
    let inspection = try await importer.inspect(report.url)
    try Data(contacts.utf8).write(
      to: inspection.directory.appendingPathComponent(ExportSection.contacts.fileName))
    try Data(access.utf8).write(
      to: inspection.directory.appendingPathComponent(ExportSection.accessControl.fileName))
    return (importer, inspection, target, root)
  }

  /// What the current release's exporter writes for one contact and two access-control
  /// entries: every column of each table by name, the autoincremented `id` included, with
  /// booleans as integers and dates as SQLite's text. Synthetic values throughout.
  private static let contactsToday = """
    {
      "contact": [{
        "id": "macos:0001", "source": 0, "first_name": "Test", "last_name": "Person",
        "display_name": null, "nickname": "TP", "birthday": null, "external_id": "ext-1",
        "updated_at": "2026-01-01 00:00:00.000", "account_kind": "iCloud",
        "account_name": "iCloud", "search_haystack": "test person", "content_hash": "digest",
        "has_avatar": 1, "avatar_hash": null
      }],
      "contact_address": [{
        "normalized": "12025550143", "reversed": "34105520221", "kind": 0,
        "contact_id": "macos:0001", "raw": "+1 (202) 555-0143"
      }, {
        "normalized": "someoneexamplecom", "reversed": "mocelpmaxeenoemos", "kind": 1,
        "contact_id": "macos:0001", "raw": "someone@example.com"
      }],
      "contact_disabled": [{"contact_id": "macos:0001", "disabled_at": "2026-01-02 00:00:00.000"}]
    }
    """

  private static let accessToday = """
    {
      "allowed": [{
        "id": 1, "cidr": "198.51.100.0/24", "note": "office",
        "created_at": "2026-01-01 00:00:00.000"
      }],
      "blocked": [{
        "id": 3, "address": "192.0.2.10", "reason": "too many failures", "failure_count": 12,
        "first_seen_at": "2026-01-01 00:00:00.000", "last_seen_at": "2026-01-01 00:05:00.000",
        "blocked_at": "2026-01-01 00:05:00.000", "expires_at": null, "is_permanent": 1,
        "offence_count": 2
      }]
    }
    """

  @Test("An archive in the format this release writes restores whole")
  func todaysFormatRestores() async throws {
    let (importer, inspection, target, root) = try await archive(
      contacts: Self.contactsToday, access: Self.accessToday)
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: inspection.directory)
    }
    _ = try await importer.apply(inspection, sections: [.contacts, .accessControl])

    let index = ContactIndex(database: target)
    let contact = try #require(try await index.contact(id: "macos:0001"))
    #expect(contact.firstName == "Test")
    #expect(contact.nickname == "TP")
    #expect(contact.hasAvatar)
    #expect(contact.account?.kind == .iCloud)
    #expect(contact.phoneNumbers == ["+1 (202) 555-0143"])
    #expect(contact.emailAddresses == ["someone@example.com"])
    #expect(try await index.count() == 0, "the switched-off contact came back on")

    let lists = try await AccessControlStore(database: target).loadAccessControl()
    #expect(lists.allowlist.map(\.cidr) == ["198.51.100.0/24"])
    #expect(lists.allowlist.first?.note == "office")
    let blocked = try #require(lists.blocked.first)
    #expect(blocked.address == "192.0.2.10")
    #expect(blocked.failureCount == 12)
    #expect(blocked.isPermanent)
    #expect(blocked.offenseCount == 2)
  }

  @Test("A contact with no id in an archive is refused, and contacts can still be listed")
  func namelessContactIsRefused() async throws {
    let nameless = Self.contactsToday.replacingOccurrences(
      of: #""id": "macos:0001", "source""#, with: #""id": null, "source""#)
    #expect(nameless != Self.contactsToday)
    let (importer, inspection, target, root) = try await archive(
      contacts: nameless, access: Self.accessToday)
    defer {
      try? FileManager.default.removeItem(at: root)
      try? FileManager.default.removeItem(at: inspection.directory)
    }
    let index = ContactIndex(database: target)
    try await index.upsert([ContactRecord(id: "macos:kept", source: .macOS, firstName: "Kept")])

    await #expect(throws: (any Error).self) {
      _ = try await importer.apply(inspection, sections: [.contacts])
    }
    #expect(try await index.page(limit: 10, offset: 0).map(\.id) == ["macos:kept"])
  }
}
