//  AppDatabase
//  The server's own store. Ours to design, migrate and write.
//
//  Uses a proper linear DatabaseMigrator, fixing the reference's strategy where
//  `synchronize: !fs.existsSync(dbPath)` creates a fresh schema that NEVER records the
//  migrations as applied, with `migrationsRun` set to its inverse, so a new install and an
//  upgraded install end up in different states and neither knows it.
//
//  See `docs/agents/database.md`.

import BBCore
import Foundation
import GRDB

package struct AppDatabase: Sendable {

  /// Deliberately NOT public.
  ///
  /// `read` and `write` are the whole access surface, and the omission below them is the
  /// point: there is no `readSynchronously`. GRDB's `DatabaseQueue` offers both a sync and
  /// an async `read`, and the async one requires a `Sendable` result, so a closure
  /// returning `[Row]`, which borrows the statement's storage and is not `Sendable`,
  /// silently resolves to the SYNCHRONOUS overload and blocks the caller while still
  /// reading as `await`. Through here that same closure fails to compile instead.
  let queue: DatabaseQueue

  /// Wraps a queue this type did not open. `open` and `inMemory` are the usual entry
  /// points; this exists for callers that need their own `Configuration`.
  package init(queue: DatabaseQueue) {
    self.queue = queue
  }

  package static var defaultURL: URL { ApplicationSupport.appDatabase }

  /// How long a write waits for another connection before giving up.
  ///
  /// GRDB's default is `.immediateError`, which throws the instant `app.db` is held by anyone
  /// else. Nothing hits that in normal operation: `SingleInstanceLock` stops two servers, and
  /// `AppModel.start` hands the same `Storage` to `build` rather than opening a second
  /// connection, but there is one path that skips the lock ON PURPOSE:
  /// `bluebubbles-server clear-blocklist` opens the database before acquiring it, because an admin locked out by
  /// a bad access rule needs recovery to work while the server is up. Without a timeout that
  /// recovery fails with "database is locked" precisely when it is needed, and the person
  /// running it has no way to know it was a transient collision rather than a broken flag.
  ///
  /// Five seconds is far longer than any write here (settings rows and small deletes, all of
  /// them milliseconds) and short enough that a genuinely stuck database still reports rather
  /// than hanging. It is a ceiling, not a delay: an uncontended write does not wait at all.
  ///
  /// A timeout only covers `SQLITE_BUSY`. It does nothing for `SQLITE_IOERR_LOCK`, which is a
  /// different failure with a different cause; see `docs/agents/database.md` on the chat.db
  /// fixtures.
  static let busyTimeout: TimeInterval = 5

  /// Shared by `open` and `inMemory`, so the two cannot drift.
  ///
  /// The timeout is meaningless for an in-memory database, which no other connection can
  /// reach, and is applied anyway rather than maintaining two configurations that differ in a
  /// way nobody would remember to keep deliberate.
  static func configuration() -> Configuration {
    var configuration = Configuration()
    configuration.foreignKeysEnabled = true
    configuration.busyMode = .timeout(busyTimeout)
    return configuration
  }

  /// - Parameter contributors: The modules that own tables here, in a FIXED order. See
  ///   `migrate(contributors:)`: this order is part of the schema and must not be
  ///   rearranged once a release has shipped with it.
  package static func open(
    at url: URL = defaultURL,
    contributors: [any SchemaContributor.Type] = []
  ) throws -> AppDatabase {
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    let queue = try DatabaseQueue(path: url.path, configuration: configuration())
    let database = AppDatabase(queue: queue)
    try database.migrate(contributors: contributors)
    return database
  }

  /// In-memory, for tests.
  ///
  /// Takes contributors for the same reason `open` does: a test that needs a module's
  /// tables asks for that module's schema. A test target that names none gets the core
  /// baseline alone, which is what every existing caller wanted and still gets.
  package static func inMemory(
    contributors: [any SchemaContributor.Type] = []
  ) throws -> AppDatabase {
    let queue = try DatabaseQueue(configuration: configuration())
    let database = AppDatabase(queue: queue)
    try database.migrate(contributors: contributors)
    return database
  }

  /// Migrations are append-only and never edited once released: editing one means two
  /// installs on the same version have different schemas.
  ///
  /// Three phases, and the split is the point:
  ///
  ///   1. **What was released before the timestamp rename**: each contributor's
  ///      `registerSchemaBeforeTimestampRename`, in the order given. A CLOSED set, checked
  ///      against `migrationsBeforeTimestampRename` before anything runs.
  ///   2. **`normaliseTimestampColumnNames`**, the one migration that belongs to no module.
  ///      See `registerTimestampRename`.
  ///   3. **Everything since**: each contributor's `registerSchema`, in the order given.
  ///
  /// The rename sits at a fixed point in every install's history, and that is what the
  /// phases buy. Registered after ALL of every contributor's migrations, its place moved with
  /// each one appended: a new migration on `blocked_client` would run BEFORE the rename on a
  /// fresh install and AFTER it on every existing one, and read `first_seen` on one machine
  /// and `first_seen_at` on the next. `auth.relaxAuthFailureAddress` already has to read
  /// whichever name is present because of exactly that; phase 3 is where nothing has to.
  ///
  /// - Parameter contributors: Registered in the order supplied. That order is part of the
  ///   schema on a FRESH install and must stay stable across releases. It is safe to reorder
  ///   relative to an EXISTING install (GRDB applies by identifier and skips what is
  ///   recorded) but a fresh install would build its tables in the new order, so treat the
  ///   list as append-only too.
  package func migrate(contributors: [any SchemaContributor.Type] = []) throws {
    // Namespaces checked before anything runs: a collision would have one contributor's
    // migration recorded under another's identifier and silently never applied.
    var seen: Set<String> = []
    for contributor in contributors {
      guard seen.insert(contributor.schemaNamespace).inserted else {
        throw SchemaContributionError.duplicateNamespace(contributor.schemaNamespace)
      }
    }
    var migrator = DatabaseMigrator()
    try Self.register(contributors, in: &migrator)
    try migrator.migrate(queue)
  }

  /// Every migration this database would run, in order, without touching a database.
  ///
  /// Exists for the test that freezes the sequence. Reordering migrations across a release
  /// is invisible in review and changes what a fresh install builds.
  package static func migrationPlan(
    contributors: [any SchemaContributor.Type] = []
  ) throws -> [String] {
    var migrator = DatabaseMigrator()
    try register(contributors, in: &migrator)
    return migrator.migrations
  }

  /// The migrator `migrate` runs, unrun, for the test that applies it one step at a time and
  /// holds each released step's schema to a recorded digest.
  static func migrator(contributors: [any SchemaContributor.Type]) throws -> DatabaseMigrator {
    var migrator = DatabaseMigrator()
    try register(contributors, in: &migrator)
    return migrator
  }

  /// The three phases `migrate` describes, validated, onto one migrator. Shared by `migrate`
  /// and `migrationPlan`, so the plan a test freezes is the plan a database runs.
  private static func register(
    _ contributors: [any SchemaContributor.Type], in migrator: inout DatabaseMigrator
  ) throws {
    for contributor in contributors {
      try contributor.validateSchemaNamespace()
      for identifier in contributor.identifiersBeforeTimestampRename()
      where !migrationsBeforeTimestampRename.contains(identifier) {
        throw SchemaContributionError.registeredBeforeTimestampRename(identifier)
      }
    }
    for contributor in contributors {
      contributor.registerSchemaBeforeTimestampRename(in: &migrator)
    }
    registerTimestampRename(in: &migrator)
    for contributor in contributors {
      contributor.registerSchema(in: &migrator)
    }
  }

  /// Every migration that may run before `normaliseTimestampColumnNames`: the ones released
  /// before it, across every module, frozen.
  ///
  /// Identifiers of other modules' migrations, named here because the question "which side
  /// of the rename" is this type's to answer and a closed list is the only answer that cannot
  /// move. Nothing is ever added: a migration written later belongs in `registerSchema`.
  static let migrationsBeforeTimestampRename: Set<String> = [
    "createSettings",
    "createContactIndex", "addContactAddressRawAndAccount",
    "contacts.addContactSearchHaystack", "contacts.addContactEnablement",
    "createAlerts", "createDevices", "createWebhooks", "createScheduledMessages",
    "createBackups", "addAlertDurability",
    "interfaces.addScheduledMessageAnchor", "interfaces.addWebhookRedirectPolicy",
    "createAccessControl", "addBlockOffenceCount", "createPairedClients",
    "auth.relaxAuthFailureAddress",
    "metrics.createTables",
    "audit.createAuditEvent", "audit.indexCategoryByTime",
  ]

  /// The one migration that could not move to a module.
  ///
  /// `normaliseTimestampColumnNames` renames columns on `device` (BBInterfaces) and on
  /// `blocked_client`, `paired_client` and `auth_failure` (BBAuth) in a SINGLE step. It has
  /// shipped, so its identifier is recorded on every install and it cannot be split into one
  /// migration per module: there would be two new identifiers where one old one is on file,
  /// and both would re-run.
  ///
  /// So it stays here, between the migrations released before it and everything since, and
  /// each rename is guarded on the table being present. On any real database that guard is
  /// always true: every install ran the creates before this. What the guard buys is a
  /// PARTIAL contributor set: `BBAuthTests` can stand up the access-control tables alone and
  /// still get its renames, without also building the BBInterfaces schema to satisfy one
  /// `ALTER` it does not care about.
  ///
  /// Registered by `migrate` unconditionally rather than being a contributor callers pass.
  /// A caller who forgot it would get un-renamed columns and no error, which is a silent
  /// data bug, so it is not theirs to forget.
  private static func registerTimestampRename(in migrator: inout DatabaseMigrator) {
    // Every datetime column in the schema says WHEN something happened with an `_at`
    // suffix. This renames the ones that did not: `first_seen`, `last_seen`,
    // `last_active`, and a column literally called `at`. The inconsistency reaches
    // clients, because `blocked_client` is serialized field-for-field onto
    // `/api/v2/server/security/blocklist`.
    //
    // `scheduled_message.scheduled_for` is deliberately NOT renamed. `_at` records when an
    // event happened; `_for` states a time something is aimed at, which has not happened
    // and may never. See docs/NAMING.md.
    migrator.registerMigration("normaliseTimestampColumnNames") { db in
      if try db.tableExists("blocked_client") {
        try db.alter(table: "blocked_client") { table in
          table.rename(column: "first_seen", to: "first_seen_at")
          table.rename(column: "last_seen", to: "last_seen_at")
        }
      }
      if try db.tableExists("device") {
        try db.alter(table: "device") { table in
          table.rename(column: "last_active", to: "last_active_at")
        }
      }
      if try db.tableExists("paired_client") {
        try db.alter(table: "paired_client") { table in
          table.rename(column: "last_seen", to: "last_seen_at")
        }
      }
      if try db.tableExists("auth_failure") {
        try db.alter(table: "auth_failure") { table in
          table.rename(column: "at", to: "occurred_at")
        }
      }
    }
  }
  package func read<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
    try await queue.read(block)
  }

  package func write<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
    try await queue.write(block)
  }

  /// A read, re-run after every commit that touches what it read.
  ///
  /// GRDB tracks the region the fetch observed and re-fetches when a write lands on it, so
  /// this is how a screen follows a table instead of re-reading it on a timer, which is
  /// the rule the app holds itself to (`Sources/BlueBubblesApp/AGENTS.md`, "followed, never
  /// polled"). The first element is the current value, so a follower needs no seed read of
  /// its own. Any write path counts, including the HTTP API and the command line.
  package func observe<T: Sendable>(
    _ fetch: @escaping @Sendable (Database) throws -> T
  ) -> AsyncValueObservation<T> {
    ValueObservation.tracking(fetch).values(in: queue)
  }

  /// The same observation as a plain stream, so a follower outside the storage modules
  /// follows a table without importing GRDB.
  ///
  /// Every repository that offers `changes()` returns this, so the task that carries the
  /// observation into the stream is written once. That task has no owner to hand it to:
  /// its life is the stream's, and it is canceled when the follower stops iterating or is
  /// itself canceled. The stream ends when the observation does and throws what it throws.
  ///
  /// - Parameter buffering: `.newestOnly` when an element says only "something changed", so
  ///   a slow follower is owed the latest one and not every one it missed.
  package func changes<T: Sendable>(
    buffering: ChangeBuffering = .everyChange,
    _ fetch: @escaping @Sendable (Database) throws -> T
  ) -> AsyncThrowingStream<T, any Error> {
    let observation = observe(fetch)
    return AsyncThrowingStream(
      bufferingPolicy: buffering == .newestOnly ? .bufferingNewest(1) : .unbounded
    ) { continuation in
      let forwarding = Task {
        do {
          for try await value in observation { continuation.yield(value) }
          continuation.finish()
        } catch {
          continuation.finish(throwing: error)
        }
      }
      continuation.onTermination = { _ in forwarding.cancel() }
    }
  }

  /// Blocking write, for callers that genuinely cannot suspend.
  ///
  /// There is exactly one: the Contacts ingest runs inside
  /// `CNContactStore.enumerateContacts`, a synchronous callback we do not control and
  /// cannot await from. Without this the ingest has to buffer the whole address book to
  /// write it afterwards, which defeats the point of streaming it in the first place.
  ///
  /// Do not reach for this anywhere else. It blocks the calling thread on the database
  /// queue, and from inside an actor that stalls every other caller of that actor.
  package func writeSynchronously<T>(_ block: (Database) throws -> T) throws -> T {
    try queue.write(block)
  }
}

extension RowSource {
  /// The server's own database, for a reader that maps its rows through `MappedRow`.
  ///
  /// `app.db` is ours, and SQLite still does not enforce a column's declared type, nor a
  /// NOT NULL the schema never declared: a row written by another build of this server, a
  /// damaged file or a hand edit can hold a cell its reader cannot convert, and GRDB's
  /// typed subscript ends the process on one. A table an export carries is read back
  /// through a record's throwing decode; this is for the tables read with raw SQL. A bad
  /// cell is logged with the row's `id` when the result carries one.
  package static let appDatabase = RowSource(
    file: "app.db", summary: "the server's own database", keyColumn: "id")
}

/// What `AppDatabase.changes(buffering:_:)` holds for a follower that has fallen behind.
package enum ChangeBuffering: Sendable, Equatable {
  case everyChange
  case newestOnly
}
