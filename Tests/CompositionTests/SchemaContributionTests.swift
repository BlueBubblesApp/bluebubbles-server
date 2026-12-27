//  SchemaContributionTests
//  That moving a table's declaration cannot move the table.
//
//  `setting`, `contact` and `contact_address` are declared by the modules that own them, and
//  every install in the field already ran those three migrations from a central migrator, so
//  the ONE thing that must not change is the
//  identifier each was recorded under: `createSettings`, `createContactIndex`,
//  `addContactAddressRawAndAccount`. Rename any of them and GRDB sees an unapplied migration
//  and re-runs `CREATE TABLE` against a table that already exists.
//
//  The upgrade test below simulates exactly that install: it migrates a database the way the
//  central migrator did, then opens it the way the contributors do, and asserts nothing ran
//  a second time.
//
//  See `Sources/BBPersistence/SchemaContributor.swift`.

import BBAppStore
import BBAudit
import BBAuth
import BBContacts
import BBInterfaces
import BBMedia
import BBSettings
import BlueBubblesServerCore
import Foundation
import GRDB
import Testing

// `@testable` for `registerCoreSchema`, which is deliberately internal: the baseline is not
// something a caller should be able to register on its own. This test reaches for it to
// reconstruct the central migrator an existing install ran and prove that install
// survives.
@testable import BBPersistence

@Suite("Schema contribution")
struct SchemaContributionTests {

  /// The complete, ordered migration sequence, frozen.
  ///
  /// Order is load-bearing on a FRESH install: it is the order tables are built in, and
  /// nothing else in the build would notice it changing. Each contributor's migrations
  /// released before the timestamp rename, in `AppSchema.contributors` order, then the rename,
  /// then each contributor's `registerSchema`.
  ///
  /// `AppDatabase` contributes NO tables of its own. Every entry below belongs to a module.
  private static let expectedPlan = [
    // BBSettings
    "createSettings",
    // BBContacts
    "createContactIndex",
    "addContactAddressRawAndAccount",
    // Namespaced, because everything added after the move has to be: the two above keep
    // their bare spelling only because they are rows in `grdb_migrations` on every install
    // in the field. Appended, never inserted — an existing database has run the two above
    // and must run only this one.
    "contacts.addContactSearchHaystack",
    "contacts.addContactEnablement",
    // BBInterfaces
    "createAlerts",
    "createDevices",
    "createWebhooks",
    "createScheduledMessages",
    "createBackups",
    "addAlertDurability",
    "interfaces.addScheduledMessageAnchor",
    "interfaces.addWebhookRedirectPolicy",
    // BBAuth
    "createAccessControl",
    "addBlockOffenceCount",
    "createPairedClients",
    // Recreates `auth_failure` so its address column can be null. It lands BEFORE the
    // rename below, which renames that table's timestamp column: the migration reads
    // whichever name is present so that a fresh install (rename still to come) and an
    // upgraded one (rename possibly recorded first) converge on the same schema.
    "auth.relaxAuthFailureAddress",
    // BBAppStore's metric history, last among the contributors because it was added last.
    // Its datetime columns are named `_at` from the start, so the rename below has nothing
    // to rename in it.
    "metrics.createTables",
    // BBAudit, appended after the metric history for the same reason.
    "audit.createAuditEvent",
    "audit.indexCategoryByTime",
    // Registered by AppDatabase itself: it renames columns across BBInterfaces and BBAuth
    // in one released migration and belongs to neither. Everything a contributor adds from
    // here on is registered AFTER it, in `registerSchema`.
    "normaliseTimestampColumnNames",
    // Everything since the rename, each contributor's `registerSchema` in order.
    // BBContacts: the address table indexed by the contact that owns each row.
    "contacts.indexAddressesByContact",
    // BBContacts: the content digest, image flag and uploaded-picture digest on a contact.
    "contacts.addContactChangeTracking",
    // BBContacts: `contact.id` NOT NULL, by rebuilding the table.
    "contacts.requireContactID",
    // BBInterfaces: withdraws connection-method alerts saved under retired dedupe keys.
    "interfaces.deleteRetiredProxyAlerts",
    // BBInterfaces: stores a backup's document rather than the request body it came in.
    "interfaces.unwrapBackupRequestBodies",
    // BBInterfaces: the Keychain reference to a webhook's signing secret.
    "interfaces.addWebhookSigningSecret",
    // BBInterfaces: the MCP access token whose assistant scheduled a message.
    "interfaces.addScheduledMessageAssistant",
    // BBInterfaces: composite index for pending due-message sweeps.
    "interfaces.indexScheduledMessageStatusAndDate",
    // BBAuth: stable device id and supported codecs on `paired_client`.
    "auth.addPairedClientIdentityAndCodecs",
    // BBAuth's MCP access tokens: a contributor written after the rename, so it has nothing
    // before it.
    "mcp.createClient",
    // BBAuth: whether a token's list of chats confines reading as well as sending.
    "mcp.limitClientReading",
  ]

  @Test("The migration plan is exactly the frozen sequence")
  func planIsFrozen() throws {
    let plan = try AppDatabase.migrationPlan(contributors: AppSchema.contributors)
    #expect(plan == Self.expectedPlan)
  }

  /// The identifiers are the contract with every install in the field.
  @Test("The moved migrations keep their original identifiers")
  func movedMigrationsKeepIdentifiers() {
    #expect(SettingsSchema.migrationIdentifiers() == ["createSettings"])
    #expect(
      ContactsSchema.migrationIdentifiers() == [
        "createContactIndex", "addContactAddressRawAndAccount",
        "contacts.addContactSearchHaystack", "contacts.addContactEnablement",
        // After the timestamp rename, in `registerSchema`.
        "contacts.indexAddressesByContact",
        "contacts.addContactChangeTracking",
        "contacts.requireContactID",
      ])
    #expect(
      InterfacesSchema.migrationIdentifiers() == [
        "createAlerts", "createDevices", "createWebhooks", "createScheduledMessages",
        "createBackups", "addAlertDurability",
        // The first one written after the seam, so the first that carries the namespace.
        "interfaces.addScheduledMessageAnchor",
        "interfaces.addWebhookRedirectPolicy",
        // After the timestamp rename, in `registerSchema`.
        "interfaces.deleteRetiredProxyAlerts",
        "interfaces.unwrapBackupRequestBodies",
        "interfaces.addWebhookSigningSecret",
        "interfaces.addScheduledMessageAssistant",
        "interfaces.indexScheduledMessageStatusAndDate",
      ])
    #expect(
      AccessControlSchema.migrationIdentifiers() == [
        "createAccessControl", "addBlockOffenceCount", "createPairedClients",
        // Written after the seam, so it carries the namespace.
        "auth.relaxAuthFailureAddress",
        // After the timestamp rename, in `registerSchema`.
        "auth.addPairedClientIdentityAndCodecs",
      ])
    #expect(MetricsSchema.migrationIdentifiers() == ["metrics.createTables"])
  }

  /// THE upgrade test.
  ///
  /// An install created before the move has all thirteen identifiers already recorded, in an
  /// order this build no longer produces. That is the risk in moving a migration's
  /// declaration: GRDB applies by identifier and skips what is on file, so a rename or a
  /// re-order must be a no-op against an existing database.
  ///
  /// Simulated by recording them in a DIFFERENT order from production and then running the
  /// production path over the result, which is the property the historical install actually
  /// exercises.
  @Test("A database migrated in another order is not re-migrated")
  func existingInstallIsUntouched() async throws {
    var configuration = Configuration()
    configuration.foreignKeysEnabled = true
    let queue = try DatabaseQueue(configuration: configuration)

    let scrambled: [any SchemaContributor.Type] = [
      AuditSchema.self, InterfacesSchema.self, MCPClientSchema.self, AccessControlSchema.self,
      MetricsSchema.self, SettingsSchema.self, ContactsSchema.self,
    ]
    try AppDatabase(queue: queue).migrate(contributors: scrambled)

    let before = try await queue.read { db in
      try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
    }
    #expect(Set(before) == Set(Self.expectedPlan))

    // Now the production path, over the same database.
    try AppDatabase(queue: queue).migrate(contributors: AppSchema.contributors)

    let after = try await queue.read { db in
      try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
    }
    #expect(after == before, "the production path must not record or re-run anything")

    // And the timestamp rename is applied exactly once, not undone or repeated.
    let deviceColumns = try await queue.read { db in try db.columns(in: "device").map(\.name) }
    #expect(deviceColumns.contains("last_active_at"))
    #expect(!deviceColumns.contains("last_active"))
  }

  /// The timestamp rename touches four tables across two modules. Each rename is
  /// guarded on its table existing, which is what lets a module's schema be used alone:
  /// `BBAuthTests` builds the access-control tables and nothing else.
  @Test("The timestamp rename applies to whichever tables are present")
  func frozenTailIsGuarded() async throws {
    let authOnly = try AppDatabase.inMemory(contributors: [AccessControlSchema.self])
    let columns = try await authOnly.read { db in
      (
        blocked: try db.columns(in: "blocked_client").map(\.name),
        failures: try db.columns(in: "auth_failure").map(\.name),
        hasDevice: try db.tableExists("device")
      )
    }
    // Renamed, even though `device` (which the same migration also renames) is absent.
    #expect(columns.blocked.contains("first_seen_at"))
    #expect(columns.blocked.contains("last_seen_at"))
    #expect(columns.failures.contains("occurred_at"))
    #expect(!columns.failures.contains("at"))
    #expect(!columns.hasDevice)
  }

  // MARK: - The timestamp rename's place

  /// A module adding a migration after the rename shipped. It reads a column by its renamed
  /// name, which only works if it runs after the rename on a FRESH install too.
  private enum LateAuth: SchemaContributor {
    static let schemaNamespace = "lateauth"
    static func registerSchema(in migrator: inout DatabaseMigrator) {
      migrator.registerMigration("lateauth.readRenamedColumn") { db in
        _ = try Row.fetchAll(db, sql: "SELECT first_seen_at FROM blocked_client LIMIT 0")
      }
    }
  }

  /// A module trying to slot a new migration in before the rename.
  private enum Smuggler: SchemaContributor {
    static let schemaNamespace = "smuggler"
    static func registerSchemaBeforeTimestampRename(in migrator: inout DatabaseMigrator) {
      migrator.registerMigration("smuggler.addColumn") { _ in }
    }
  }

  @Test("The rename comes after exactly the migrations released before it")
  func renameHasAFixedPlace() throws {
    let plan = try AppDatabase.migrationPlan(contributors: AppSchema.contributors)
    let rename = try #require(plan.firstIndex(of: "normaliseTimestampColumnNames"))
    #expect(Set(plan[..<rename]) == AppDatabase.migrationsBeforeTimestampRename)
  }

  /// The failure the fixed place prevents. Registered after every contributor, the rename
  /// ran AFTER a migration appended to a contributor on a fresh install and BEFORE it on an
  /// upgraded one, so that migration read different column names on different machines.
  @Test("A migration added since runs after the rename on a fresh install")
  func laterMigrationSeesRenamedColumns() async throws {
    let plan = try AppDatabase.migrationPlan(contributors: [
      AccessControlSchema.self, LateAuth.self,
    ])
    #expect(plan.last == "lateauth.readRenamedColumn")
    // Fresh: it reads `first_seen_at`, which exists only once the rename has run.
    _ = try AppDatabase.inMemory(contributors: [AccessControlSchema.self, LateAuth.self])
  }

  @Test("Nothing new may be registered before the rename")
  func beforeTheRenameIsClosed() throws {
    do {
      _ = try AppDatabase.migrationPlan(contributors: [Smuggler.self])
      Issue.record("a migration was accepted before the timestamp rename")
    } catch SchemaContributionError.registeredBeforeTimestampRename(let identifier) {
      #expect(identifier == "smuggler.addColumn")
    }
  }

  /// The whole point of the exercise: the foundation layer declares no tables.
  @Test("AppDatabase contributes no schema of its own")
  func appDatabaseOwnsNoTables() async throws {
    let bare = try AppDatabase.inMemory()
    let tables = try await bare.read { db in
      try String.fetchAll(
        db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'grdb_%'")
    }
    #expect(tables.isEmpty, "AppDatabase created: \(tables)")
  }

  @Test("A fresh database gets every table, whoever declared it")
  func freshDatabaseIsComplete() async throws {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let tables = try await database.read { db in
      try String.fetchAll(
        db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name")
    }
    for expected in [
      "alert", "allowed_client", "audit_event", "auth_failure", "backup", "blocked_client",
      "contact", "contact_address", "device", "paired_client", "scheduled_message", "setting",
      "webhook",
    ] {
      #expect(tables.contains(expected), "missing table: \(expected)")
    }
  }

  /// A contributor that names only its own module's schema can be used on its own, which is
  /// what lets `BBSettingsTests` stand up a `setting` table without the rest of the server.
  @Test("A contributor can be used without the others")
  func contributorsAreIndependent() async throws {
    let database = try AppDatabase.inMemory(contributors: [SettingsSchema.self])
    let tables = try await database.read { db in
      try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    #expect(tables.contains("setting"))
    #expect(!tables.contains("contact"))
    #expect(!tables.contains("device"))
  }

  // MARK: - The rules the seam enforces

  private enum Unnamespaced: SchemaContributor {
    static let schemaNamespace = "widget"
    static func registerSchema(in migrator: inout DatabaseMigrator) {
      // No `widget.` prefix, and not grandfathered.
      migrator.registerMigration("createThing") { _ in }
    }
  }

  private enum Namespaced: SchemaContributor {
    static let schemaNamespace = "widget"
    static func registerSchema(in migrator: inout DatabaseMigrator) {
      migrator.registerMigration("widget.createThing") { db in
        try db.create(table: "widget_thing") { $0.column("id", .text).primaryKey() }
      }
    }
  }

  /// Identifiers are global. Without this, two modules both reaching for `createIndex` would
  /// have the second silently recorded as already applied and never run.
  @Test("A migration without its namespace is rejected")
  func namespaceIsEnforced() {
    #expect(throws: SchemaContributionError.self) {
      _ = try AppDatabase.migrationPlan(contributors: [Unnamespaced.self])
    }
  }

  @Test("Two contributors cannot claim the same namespace")
  func duplicateNamespaceRejected() throws {
    let database = try AppDatabase.inMemory()
    #expect(throws: SchemaContributionError.self) {
      try database.migrate(contributors: [Namespaced.self, Namespaced.self])
    }
  }

  /// The seam is real, not decorative: a module that did not exist when the baseline was
  /// written can create a table without anyone editing BBPersistence.
  @Test("A new contributor can create its own table")
  func newContributorCreatesTable() async throws {
    let database = try AppDatabase.inMemory(contributors: [Namespaced.self])
    let tables = try await database.read { db in
      try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    }
    #expect(tables.contains("widget_thing"))
  }
}
