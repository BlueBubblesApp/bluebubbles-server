//  ReleasedMigrationTests
//  A released migration's body is frozen, not only its identifier.
//
//  `SchemaContributionTests` freezes the identifiers and their order, which is what GRDB
//  records. It does not see a migration whose BODY changed under the same identifier, and that
//  is the edit the append-only rule exists to stop: every install that already ran the
//  migration keeps the old schema, every fresh install gets the new one, and both report the
//  same version.
//
//  So the migrator is applied one step at a time to an empty database, and after each step
//  the schema SQLite holds (`sqlite_master`: every table, index and trigger, as declared) is
//  digested and compared with the digest recorded when that step was released. Editing a
//  released step changes its digest, or a later one's, and fails here.
//
//  What this cannot see: a step that only moves rows (`interfaces.deleteRetiredProxyAlerts`,
//  `interfaces.unwrapBackupRequestBodies`) leaves the schema as the step before it left it, so
//  an edit to its body changes no digest. Those are frozen by review alone.
//
//  A new migration is appended to `released` with the digest the failure prints for it. A
//  line that changes means a released migration was edited: restore it, and make the change
//  in a new migration.

import BBCore
import BlueBubblesServerCore
import CryptoKit
import Foundation
import GRDB
import Testing

@testable import BBPersistence

@Suite("Released migrations are frozen")
struct ReleasedMigrationTests {

  /// Each step's identifier and the first sixteen hex digits of the SHA-256 of the schema it
  /// leaves behind, in the order the migrator runs them.
  static let released: [(identifier: String, schema: String)] = [
    ("createSettings", "a25c73e733eb905e"),
    ("createContactIndex", "a6d8d2af206f3de6"),
    ("addContactAddressRawAndAccount", "83a1984de869b50b"),
    ("contacts.addContactSearchHaystack", "84dccd120bc60942"),
    ("contacts.addContactEnablement", "17bf40f9b3b22840"),
    ("createAlerts", "2bbbd02c6046b13f"),
    ("createDevices", "d97fdfb9d775de34"),
    ("createWebhooks", "b9343a67997bc0d1"),
    ("createScheduledMessages", "ea5a50565a7720bb"),
    ("createBackups", "66ecb2b0f8633cb2"),
    ("addAlertDurability", "d0deff23241f4828"),
    ("interfaces.addScheduledMessageAnchor", "84472014c3caff21"),
    ("interfaces.addWebhookRedirectPolicy", "c8a3b3c13a0345b5"),
    ("createAccessControl", "cb692ec8a73fbe8d"),
    ("addBlockOffenceCount", "4ba682a4c3e5e791"),
    ("createPairedClients", "6d323093b7d6de1b"),
    ("auth.relaxAuthFailureAddress", "1124c1a081dd2429"),
    ("metrics.createTables", "96889a98be2443f3"),
    ("audit.createAuditEvent", "2943846cb52775aa"),
    ("audit.indexCategoryByTime", "b8905f9ba13ddd07"),
    ("normaliseTimestampColumnNames", "7996c379b6f9ef4d"),
    ("contacts.indexAddressesByContact", "c7a47188dc722176"),
    ("contacts.addContactChangeTracking", "1689cb402f0a1125"),
    ("contacts.requireContactID", "57844af05a41119e"),
    // Rows only: the schema is the step before's, so this digest repeats it.
    ("interfaces.deleteRetiredProxyAlerts", "57844af05a41119e"),
    ("interfaces.unwrapBackupRequestBodies", "57844af05a41119e"),
    ("interfaces.addWebhookSigningSecret", "01351f1510b55f9e"),
    ("interfaces.addScheduledMessageAssistant", "7ad1aa238d2469f2"),
    ("interfaces.indexScheduledMessageStatusAndDate", "3fb9035bd798d993"),
    ("auth.addPairedClientIdentityAndCodecs", "dc471f3c0d4c8c3c"),
    // A digest is of the whole schema after the step, and module order puts the steps above
    // before these, so these digests include their schema changes. Their bodies are unchanged.
    ("mcp.createClient", "564fecd37161e591"),
    ("mcp.limitClientReading", "002c188e67ebdb5f"),
  ]

  @Test("Every released step leaves the schema it was released with")
  func stepsAreFrozen() async throws {
    let migrator = try AppDatabase.migrator(contributors: AppSchema.contributors)
    let queue = try DatabaseQueue()
    var measured: [(identifier: String, schema: String)] = []
    for identifier in migrator.migrations {
      try migrator.migrate(queue, upTo: identifier)
      let schema = try await queue.read { db in
        try String.fetchAll(
          db,
          sql: """
            SELECT type || ' ' || name || ' ' || tbl_name || ' ' || coalesce(sql, '')
            FROM sqlite_master
            WHERE name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'
            ORDER BY type, name
            """
        ).joined(separator: "\n")
      }
      let digest = SHA256.hash(data: Data(schema.utf8)).hexString()
      measured.append((identifier, String(digest.prefix(16))))
    }

    let printed = measured.map { "    (\"\($0.identifier)\", \"\($0.schema)\")," }
      .joined(separator: "\n")
    #expect(measured.count >= Self.released.count, "a released migration is gone")
    for (index, step) in Self.released.enumerated() where index < measured.count {
      #expect(
        measured[index].identifier == step.identifier && measured[index].schema == step.schema,
        """
        Released migration \(step.identifier) no longer builds the schema it was released \
        with (now \(measured[index].identifier), \(measured[index].schema)). Migrations are \
        append-only: restore the released body and make the change in a new migration. \
        Rule: AGENTS.md, "Migrations are append-only."
        """)
    }
    #expect(
      measured.count == Self.released.count,
      """
      Every migration is recorded in `released` once it exists, so an edit to it fails. \
      Append the new step's line; the measured list is:
      \(printed)
      """)
  }
}
