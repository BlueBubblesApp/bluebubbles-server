//  MigrationUpgradeTests
//  An install stopped at any released migration upgrades to the current schema with its rows.
//
//  Every other suite builds `app.db` from empty, so the migrator only ever runs over tables
//  with nothing in them, and a step that loses rows passes them all: an ALTER that SQLite
//  refuses on a populated table, a rebuild whose copy misses a column, a drop that cascades
//  through a foreign key, a rename that leaves a value behind. Those are found on a user's
//  database, once, with no way back.
//
//  So for EVERY step in the plan, in order: a database is migrated up to and including that
//  step, as an install that last ran the build releasing it; a row is written into every table
//  that exists at that point, through the columns that exist at that point; and the rest of the
//  plan is run over it. Each row is then read back, column by column, from the current schema:
//  each value it was written with, under the column's current name, and each column added
//  after it was written at its default or its backfill.
//
//  Fake data only (`someone@example.com`, `+12025550143`, `chat000000000000000001`).
//
//  WHAT IS NOT SEEDED, AND WHY. `auth_failure` is written only once `auth.relaxAuthFailureAddress`
//  has run: that step drops and recreates the table by design, on the ground (stated beside it)
//  that nothing ever wrote to the table before it. A contact whose id is NULL, which
//  `contacts.requireContactID` deletes, is pinned by `ContactsArchiveTests`.

import BBCore
import BlueBubblesServerCore
import Foundation
import GRDB
import Testing

@testable import BBPersistence

@Suite("Migrations upgrade a populated database")
struct MigrationUpgradeTests {

  // MARK: - What a row is expected to read back as

  private enum Expected: Equatable, CustomStringConvertible {
    case value(DatabaseValue)
    /// A JSON document, compared parsed, because a migration that re-serializes one is free
    /// to order its keys differently.
    case json(String)

    var description: String {
      switch self {
      case .value(let value): value.description
      case .json(let text): "JSON \(text)"
      }
    }
  }

  /// One row in one table.
  private struct Seed {
    let table: String
    /// The column the row is found by after the upgrade, under its current name.
    let key: String
    let keyValue: DatabaseValue
    /// The cells written, under the names the columns had when the table was CREATED. A
    /// column renamed since is written under whichever name the database has at the time;
    /// see `renamed`.
    let cells: [(String, DatabaseValue)]
    /// Whether this row is written at a stop with these migrations applied. Every seed also
    /// requires its table to exist.
    var writtenWhen: @Sendable (Set<String>) -> Bool = { _ in true }
    /// What every column of the upgraded table holds for this row, by current name, given the
    /// migrations applied when it was written; nil for a row the upgrade is meant to delete.
    let expected: @Sendable (Set<String>) -> [String: Expected]?
  }

  /// The one released rename: `normaliseTimestampColumnNames`, old name to new.
  private static let renamed = [
    "first_seen": "first_seen_at", "last_seen": "last_seen_at", "last_active": "last_active_at",
    "at": "occurred_at",
  ]

  private static let time = "2026-01-02 03:04:05.678".databaseValue
  private static let laterTime = "2026-02-03 04:05:06.789".databaseValue

  /// The cells as `expected` reads them: every written value under its current name.
  private static func current(_ cells: [(String, DatabaseValue)]) -> [String: Expected] {
    Dictionary(uniqueKeysWithValues: cells.map { (renamed[$0.0] ?? $0.0, .value($0.1)) })
  }

  private static let null = Expected.value(.null)
  private static let falseFlag = Expected.value(Int64(0).databaseValue)
  private static let trueFlag = Expected.value(Int64(1).databaseValue)

  // MARK: - The seeds, in an order that satisfies the foreign keys

  private static var seeds: [Seed] {
    var seeds: [Seed] = []

    let setting: [(String, DatabaseValue)] = [
      ("key", "bb.test.setting".databaseValue), ("value", Data("true".utf8).databaseValue),
      ("type_tag", "bool".databaseValue), ("is_secret", Int64(1).databaseValue),
      ("updated_at", time),
    ]
    seeds.append(
      Seed(
        table: "setting", key: "key", keyValue: "bb.test.setting".databaseValue, cells: setting,
        expected: { _ in current(setting) }))

    let contact: [(String, DatabaseValue)] = [
      ("id", "macos:test-contact".databaseValue), ("source", Int64(0).databaseValue),
      ("first_name", "Test".databaseValue), ("last_name", "Contact".databaseValue),
      ("display_name", "Test Contact".databaseValue), ("nickname", "BB".databaseValue),
      ("birthday", "2000-01-01".databaseValue), ("external_id", "external-0001".databaseValue),
      ("updated_at", time),
    ]
    seeds.append(
      Seed(
        table: "contact", key: "id", keyValue: "macos:test-contact".databaseValue,
        cells: contact,
        expected: { _ in
          current(contact).merging(
            [
              "account_kind": null, "account_name": null, "search_haystack": null,
              "content_hash": null, "has_avatar": falseFlag, "avatar_hash": null,
            ], uniquingKeysWith: { written, _ in written })
        }))

    // Refers to the contact above, through a cascading foreign key: the rebuild of `contact`
    // in `contacts.requireContactID` is where this row would go.
    let address: [(String, DatabaseValue)] = [
      ("normalized", "12025550143".databaseValue), ("reversed", "34105520221".databaseValue),
      ("kind", Int64(0).databaseValue), ("contact_id", "macos:test-contact".databaseValue),
    ]
    seeds.append(
      Seed(
        table: "contact_address", key: "normalized", keyValue: "12025550143".databaseValue,
        cells: address,
        expected: { _ in current(address).merging(["raw": null]) { written, _ in written } }))

    let disabled: [(String, DatabaseValue)] = [
      ("contact_id", "macos:test-contact".databaseValue), ("disabled_at", time),
    ]
    seeds.append(
      Seed(
        table: "contact_disabled", key: "contact_id",
        keyValue: "macos:test-contact".databaseValue, cells: disabled,
        expected: { _ in current(disabled) }))

    seeds.append(contentsOf: alertSeeds)
    seeds.append(contentsOf: interfaceSeeds)
    seeds.append(contentsOf: accessControlSeeds)
    seeds.append(contentsOf: laterSeeds)
    return seeds
  }

  private static var alertSeeds: [Seed] {
    func alert(id: Int64, dedupeKey: String) -> [(String, DatabaseValue)] {
      [
        ("id", id.databaseValue),
        ("uuid", "00000000-0000-0000-0000-00000000000\(id)".databaseValue),
        ("severity", "warning".databaseValue), ("title", "BB test alert".databaseValue),
        ("body", "BB test body".databaseValue), ("source", "test".databaseValue),
        ("diagnostics", Data("{}".utf8).databaseValue), ("dedupe_key", dedupeKey.databaseValue),
        ("occurrence_count", Int64(3).databaseValue), ("created_at", time),
        ("last_occurred_at", laterTime), ("read_at", laterTime), ("dismissed_at", .null),
      ]
    }
    let kept = alert(id: 1, dedupeKey: "bb.test.current-key")
    // A dedupe key `interfaces.deleteRetiredProxyAlerts` retires: written only where that
    // step is still to run, and gone after it.
    let retired = alert(id: 2, dedupeKey: "proxy.gave-up.app.bluebubbles.proxy.cloudflare")
    return [
      Seed(
        table: "alert", key: "id", keyValue: Int64(1).databaseValue, cells: kept,
        expected: { _ in current(kept).merging(["is_durable": trueFlag]) { written, _ in written } }
      ),
      Seed(
        table: "alert", key: "id", keyValue: Int64(2).databaseValue, cells: retired,
        writtenWhen: { !$0.contains("interfaces.deleteRetiredProxyAlerts") },
        expected: { _ in nil }),
    ]
  }

  private static var interfaceSeeds: [Seed] {
    var seeds: [Seed] = []

    let device: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("name", "BB test device".databaseValue),
      ("identifier", "device-0001".databaseValue), ("last_active", time),
      ("supported_codecs", "legacy-v1".databaseValue),
      ("public_key", Data([1, 2, 3]).databaseValue),
    ]
    seeds.append(
      Seed(
        table: "device", key: "id", keyValue: Int64(1).databaseValue, cells: device,
        expected: { _ in current(device) }))

    let webhook: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("url", "https://example.com/hook".databaseValue),
      ("events", #"["*"]"#.databaseValue), ("created_at", time),
    ]
    seeds.append(
      Seed(
        table: "webhook", key: "id", keyValue: Int64(1).databaseValue, cells: webhook,
        expected: { _ in
          // `true` for a webhook that predates the redirect switch: see the migration.
          current(webhook).merging(["follow_redirects": trueFlag, "signing_secret_ref": null]) {
            written, _ in written
          }
        }))

    let scheduled: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("type", "send-message".databaseValue),
      ("payload", Data(#"{"chatGuid":"chat000000000000000001"}"#.utf8).databaseValue),
      ("scheduled_for", laterTime), ("schedule", Data("{}".utf8).databaseValue),
      ("status", "pending".databaseValue), ("error", .null), ("sent_at", .null),
      ("created_at", time),
    ]
    seeds.append(
      Seed(
        table: "scheduled_message", key: "id", keyValue: Int64(1).databaseValue,
        cells: scheduled,
        expected: { applied in
          // Backfilled from `scheduled_for` for a row that was there when the column arrived;
          // a row written after it says its own anchor, and this one wrote none.
          let anchor =
            applied.contains("interfaces.addScheduledMessageAnchor") ? null : .value(laterTime)
          return current(scheduled).merging([
            "first_scheduled_for": anchor, "mcp_client_id": null,
          ]) { written, _ in written }
        }))

    // A backup written before `interfaces.unwrapBackupRequestBodies` holds the request body
    // it came in; one written after holds the document. Either way it reads as the document.
    let document = #"{"theme":"dark","name":"BB test backup"}"#
    for wrapped in [true, false] {
      let payload = wrapped ? #"{"name":"BB test backup","data":{"theme":"dark"}}"# : document
      let backup: [(String, DatabaseValue)] = [
        ("id", Int64(1).databaseValue), ("kind", "theme".databaseValue),
        ("name", "BB test backup".databaseValue), ("payload", Data(payload.utf8).databaseValue),
        ("created_at", time),
      ]
      seeds.append(
        Seed(
          table: "backup", key: "id", keyValue: Int64(1).databaseValue, cells: backup,
          writtenWhen: { $0.contains("interfaces.unwrapBackupRequestBodies") != wrapped },
          expected: { _ in current(backup).merging(["payload": .json(document)]) { _, new in new } }
        ))
    }
    return seeds
  }

  private static var accessControlSeeds: [Seed] {
    var seeds: [Seed] = []

    let blocked: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("address", "192.0.2.10".databaseValue),
      ("reason", "BB test".databaseValue), ("failure_count", Int64(5).databaseValue),
      ("first_seen", time), ("last_seen", laterTime), ("blocked_at", laterTime),
      ("expires_at", .null), ("is_permanent", Int64(1).databaseValue),
    ]
    seeds.append(
      Seed(
        table: "blocked_client", key: "id", keyValue: Int64(1).databaseValue, cells: blocked,
        expected: { _ in
          current(blocked).merging(["offence_count": .value(Int64(1).databaseValue)]) {
            written, _ in written
          }
        }))

    let allowed: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("cidr", "198.51.100.0/24".databaseValue),
      ("note", "BB test".databaseValue), ("created_at", time),
    ]
    seeds.append(
      Seed(
        table: "allowed_client", key: "id", keyValue: Int64(1).databaseValue, cells: allowed,
        expected: { _ in current(allowed) }))

    // Only once the table has been recreated; see the header. Before the rename its timestamp
    // is still `at`, which is the case `auth.relaxAuthFailureAddress` preserves.
    let failure: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("address", "192.0.2.11".databaseValue), ("at", time),
      ("path", "/api/v1/ping".databaseValue), ("reason", "BB test".databaseValue),
    ]
    seeds.append(
      Seed(
        table: "auth_failure", key: "id", keyValue: Int64(1).databaseValue, cells: failure,
        writtenWhen: { $0.contains("auth.relaxAuthFailureAddress") },
        expected: { _ in current(failure) }))

    let paired: [(String, DatabaseValue)] = [
      ("client_id", "client-0001".databaseValue), ("secret_hash", "hash".databaseValue),
      ("device_name", "BB test phone".databaseValue), ("platform", "android".databaseValue),
      ("scopes", "read".databaseValue), ("public_key", Data([4, 5, 6]).databaseValue),
      ("created_at", time), ("last_seen", laterTime), ("revoked_at", .null),
    ]
    seeds.append(
      Seed(
        table: "paired_client", key: "client_id", keyValue: "client-0001".databaseValue,
        cells: paired,
        expected: { applied in
          // Backfilled from `client_id` for a row present when the migration ran; a row
          // written afterwards without `device_id` leaves it null.
          let deviceID =
            applied.contains("auth.addPairedClientIdentityAndCodecs")
            ? null : .value("client-0001".databaseValue)
          return current(paired).merging([
            "device_id": deviceID, "supported_codecs": null,
          ]) { written, _ in written }
        }))
    return seeds
  }

  private static var laterSeeds: [Seed] {
    var seeds: [Seed] = []

    let minute: [(String, DatabaseValue)] = [
      ("metric", "requests".databaseValue), ("minute_at", time), ("value", 12.5.databaseValue),
    ]
    seeds.append(
      Seed(
        table: "metric_minute", key: "metric", keyValue: "requests".databaseValue,
        cells: minute, expected: { _ in current(minute) }))

    let span: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("subject", "server".databaseValue),
      ("started_at", time), ("ended_at", laterTime),
    ]
    seeds.append(
      Seed(
        table: "availability_span", key: "id", keyValue: Int64(1).databaseValue, cells: span,
        expected: { _ in current(span) }))

    let audit: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue),
      ("uuid", "00000000-0000-0000-0000-000000000009".databaseValue), ("occurred_at", time),
      ("category", "auth".databaseValue), ("kind", "auth.login".databaseValue),
      ("outcome", "success".databaseValue), ("severity", "info".databaseValue),
      ("actor_kind", "client".databaseValue), ("actor_id", .null),
      ("source", "http".databaseValue), ("request_id", "request-0001".databaseValue),
      ("route", "/api/v1/ping".databaseValue), ("subject_kind", .null), ("subject_id", .null),
      ("summary", "BB test".databaseValue), ("metadata", "{}".databaseValue),
      ("schema_version", Int64(1).databaseValue),
    ]
    seeds.append(
      Seed(
        table: "audit_event", key: "id", keyValue: Int64(1).databaseValue, cells: audit,
        expected: { _ in current(audit) }))

    let mcpClient: [(String, DatabaseValue)] = [
      ("id", Int64(1).databaseValue), ("name", "BB test assistant".databaseValue),
      ("token_hash", Data([7, 8, 9]).databaseValue), ("token_hint", "abcd".databaseValue),
      ("grants", "read".databaseValue),
      ("allowed_chats", #"["chat000000000000000001"]"#.databaseValue), ("created_at", time),
      ("expires_at", .null), ("last_used_at", .null), ("last_used_from", .null),
      ("revoked_at", .null),
    ]
    seeds.append(
      Seed(
        table: "mcp_client", key: "id", keyValue: Int64(1).databaseValue, cells: mcpClient,
        expected: { _ in
          // A list made to confine sending goes on confining only that.
          current(mcpClient).merging(["is_reading_limited": .value(false.databaseValue)]) {
            _, new in new
          }
        }))
    return seeds
  }

  // MARK: - The walk

  @Test("A database stopped at each migration upgrades with every row and value intact")
  func everyStepUpgradesItsRows() throws {
    let migrator = try AppDatabase.migrator(contributors: AppSchema.contributors)
    let plan = migrator.migrations
    #expect(plan.count >= ReleasedMigrationTests.released.count)

    for (index, stop) in plan.enumerated() {
      let applied = Set(plan[...index])
      var configuration = Configuration()
      configuration.foreignKeysEnabled = true
      let queue = try DatabaseQueue(configuration: configuration)
      try migrator.migrate(queue, upTo: stop)

      let written = try queue.write { db in try Self.write(Self.seeds, in: db, applied: applied) }

      try migrator.migrate(queue)

      try queue.read { db in
        for seed in written {
          try Self.check(seed, in: db, applied: applied, stop: stop)
        }
      }
    }
  }

  /// Every table the current schema holds has a seed, so a new table is not skipped by this
  /// walk without anyone deciding it should be.
  @Test("Every table in the current schema is seeded")
  func everyTableIsSeeded() async throws {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let tables = try await database.read { db in
      try String.fetchAll(
        db,
        sql: """
          SELECT name FROM sqlite_master
          WHERE type = 'table' AND name NOT LIKE 'sqlite_%' AND name != 'grdb_migrations'
          """)
    }
    #expect(Set(tables) == Set(Self.seeds.map(\.table)))
  }

  // MARK: - Writing and reading

  /// Writes each seed whose table exists and whose condition holds, through the column names
  /// the table has now. Returns the seeds written.
  private static func write(_ seeds: [Seed], in db: Database, applied: Set<String>) throws
    -> [Seed]
  {
    var written: [Seed] = []
    for seed in seeds where seed.writtenWhen(applied) {
      guard try db.tableExists(seed.table) else { continue }
      let present = Set(try db.columns(in: seed.table).map(\.name))
      let names = seed.cells.map { present.contains($0.0) ? $0.0 : (renamed[$0.0] ?? $0.0) }
      let placeholders = SQLPlaceholders.list(names.count)
      try db.execute(
        sql:
          "INSERT INTO \(seed.table) (\(names.joined(separator: ", "))) VALUES (\(placeholders))",
        arguments: StatementArguments(seed.cells.map(\.1)))
      written.append(seed)
    }
    return written
  }

  private static func check(_ seed: Seed, in db: Database, applied: Set<String>, stop: String)
    throws
  {
    let context = "\(seed.table) written after \(stop)"
    let found = try DatabaseValue.fetchOne(
      db, sql: "SELECT count(*) FROM \(seed.table) WHERE \(seed.key) = ?",
      arguments: [seed.keyValue])
    guard let expected = seed.expected(applied) else {
      #expect(found == Int64(0).databaseValue, "\(context): the upgrade was to delete this row")
      return
    }
    guard found == Int64(1).databaseValue else {
      Issue.record("\(context): the row did not survive the upgrade")
      return
    }

    let columns = try db.columns(in: seed.table).map(\.name)
    #expect(
      Set(columns) == Set(expected.keys),
      """
      \(context): the upgraded table's columns are not the ones this test expects. A column \
      added to a table with rows needs its value for an existing row stated here.
      """)
    for column in columns {
      guard let want = expected[column] else { continue }
      let cell =
        try DatabaseValue.fetchOne(
          db, sql: "SELECT \(column) FROM \(seed.table) WHERE \(seed.key) = ?",
          arguments: [seed.keyValue]) ?? .null
      #expect(Self.matches(cell, want), "\(context): \(column) is \(cell), expected \(want)")
    }
  }

  private static func matches(_ cell: DatabaseValue, _ expected: Expected) -> Bool {
    switch expected {
    case .value(let value):
      return cell == value
    case .json(let text):
      let stored: Data? =
        switch cell.storage {
        case .blob(let data): data
        case .string(let string): Data(string.utf8)
        default: nil
        }
      guard let stored,
        let actual = try? JSONSerialization.jsonObject(with: stored) as? NSDictionary,
        let wanted = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? NSDictionary
      else { return false }
      return actual == wanted
    }
  }
}
