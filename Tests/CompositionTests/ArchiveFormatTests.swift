//  ArchiveFormatTests
//  The four table sections an export writes, held to the bytes a released exporter wrote.
//
//  `ArchiveFixtures/format-1/` is what the exporter wrote, before the sections were given
//  archive rows of their own, for the rows `seed` inserts: every optional present in one row
//  and absent in another, so each key the format can hold appears. Three things are held to
//  it:
//
//    - the exporter today writes those files BYTE FOR BYTE. The encoder sorts keys and the
//      rows have a fixed order, so the output is deterministic and nothing weaker is needed;
//    - the importer today reads those files back into the rows they were written from, so a
//      backup taken by a released build still restores;
//    - each section's keys are the ones recorded for `ExportManifest.currentSchemaVersion`.
//      An archive row whose keys change has changed the format: the version goes up, and a
//      new entry goes in `keysByFormat`, in the same change.
//
//  A column rename changes none of this, by construction: the archive rows spell their keys
//  as literals (`InterfacesArchive`). If one of these fails after a migration, the mapping
//  in that file is what to fix, never the fixture.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAppStore
import BBBuiltIns
import BBPersistence
import BBSettings
import BBTestCore
import BBTestSupport
import BlueBubblesServerCore
import Foundation
import GRDB
import Logging
import Testing

@testable import BBExport

@Suite("Archive format", .serialized)
struct ArchiveFormatTests {

  private let logger = Logger(label: "bluebubbles.test.archive-format")

  static let sections: [ExportSection] = [.webhooks, .scheduledMessages, .devices, .clientBackups]

  /// Every key each table section can hold, by format version. Append a version; never edit
  /// one, which is what archives in the field were written in.
  static let keysByFormat: [Int: [ExportSection: [String]]] = [
    1: [
      .webhooks: [
        "created_at", "events", "follow_redirects", "id", "signing_secret_ref", "url",
      ],
      .scheduledMessages: [
        "created_at", "error", "first_scheduled_for", "id", "payload", "schedule",
        "scheduled_for", "sent_at", "status", "type",
      ],
      .devices: [
        "id", "identifier", "last_active_at", "name", "public_key", "supported_codecs",
      ],
      .clientBackups: ["created_at", "id", "kind", "name", "payload"],
    ]
  ]

  private static func fixture(_ section: ExportSection) throws -> Data {
    try Data(
      contentsOf: Repository.url(
        "Tests/CompositionTests/ArchiveFixtures/format-1/\(section.fileName)"))
  }

  private func harness() async throws -> (AppDatabase, SettingsStore, URL) {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let settings = try await TestSettings.store(database: database)
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-archive-format-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (database, settings, root)
  }

  // MARK: The bytes

  @Test("The exporter writes the released format byte for byte")
  func exportMatchesTheReleasedFormat() async throws {
    let (source, settings, root) = try await harness()
    defer { try? FileManager.default.removeItem(at: root) }
    try await Self.seed(source)

    let report = try await ServerExporter(
      database: source, settings: settings, services: BuiltInManifests.all,
      serverVersion: "test", logger: logger
    ).export(sections: Set(Self.sections), to: root)
    let importer = ServerImporter(
      database: source, settings: settings, services: BuiltInManifests.all, logger: logger)
    let inspection = try await importer.inspect(report.url)
    defer { try? FileManager.default.removeItem(at: inspection.directory) }

    for section in Self.sections {
      let written = try Data(
        contentsOf: inspection.directory.appendingPathComponent(section.fileName))
      let released = try Self.fixture(section)
      #expect(
        written == released,
        """
        \(section.rawValue) is not the released format. Written:
        \(String(decoding: written, as: UTF8.self))
        """)
      #expect(inspection.counts[section] == 2)
    }
  }

  @Test("An archive in the released format restores into the rows it was written from")
  func releasedFormatRestores() async throws {
    let (source, _, root) = try await harness()
    defer { try? FileManager.default.removeItem(at: root) }
    try await Self.seed(source)

    // An archive of the four sections, from an empty server, with each file replaced by the
    // released one: the manifest is today's, and the sections are what is under test.
    let (target, targetSettings, _) = try await harness()
    let report = try await ServerExporter(
      database: target, settings: targetSettings, services: BuiltInManifests.all,
      serverVersion: "test", logger: logger
    ).export(sections: Set(Self.sections), to: root)
    let importer = ServerImporter(
      database: target, settings: targetSettings, services: BuiltInManifests.all,
      logger: logger)
    let inspection = try await importer.inspect(report.url)
    defer { try? FileManager.default.removeItem(at: inspection.directory) }
    for section in Self.sections {
      try Self.fixture(section).write(
        to: inspection.directory.appendingPathComponent(section.fileName))
    }
    _ = try await importer.apply(inspection, sections: Set(Self.sections))

    for (table, query) in Self.rowQueries {
      let expected = try await Self.rows(query, in: source)
      let restored = try await Self.rows(query, in: target)
      #expect(expected.count == 2, "\(table): the seed is not what this test reads")
      #expect(restored == expected, "\(table) did not restore to the rows it was written from")
    }
  }

  // MARK: The keys

  @Test("Each table section's keys are the ones recorded for the current format version")
  func keysMatchTheFormatVersion() throws {
    let recorded = try #require(
      Self.keysByFormat[ExportManifest.currentSchemaVersion],
      "format \(ExportManifest.currentSchemaVersion) has no recorded keys: add them here")
    #expect(Set(recorded.keys) == Set(ServerExporter.tables.keys))
    for (section, table) in ServerExporter.tables {
      #expect(
        table.keys == recorded[section],
        """
        \(section.rawValue)'s archive keys changed. That is a new format: bump \
        `ExportManifest.currentSchemaVersion` and record the new keys under it, keeping the \
        old entry, or put the keys back.
        """)
    }
  }

  @Test("The released fixture holds every key the format can, and no other")
  func fixtureCoversEveryKey() throws {
    let recorded = try #require(Self.keysByFormat[1])
    for section in Self.sections {
      let rows = try #require(
        try JSONSerialization.jsonObject(with: Self.fixture(section)) as? [[String: Any]])
      let keys = Set(rows.flatMap(\.keys))
      #expect(keys == Set(recorded[section] ?? []), "\(section.rawValue): \(keys.sorted())")
    }
  }

  // MARK: The rows

  /// Each table's columns other than `id`, which a restore does not carry over, in an order
  /// that does not depend on it.
  private static let rowQueries: [(String, String)] = [
    (
      "webhook",
      "SELECT url, events, created_at, follow_redirects, signing_secret_ref FROM webhook ORDER BY url"
    ),
    (
      "scheduled_message",
      """
      SELECT type, payload, scheduled_for, first_scheduled_for, schedule, status, error,
             sent_at, created_at
      FROM scheduled_message ORDER BY created_at
      """
    ),
    (
      "device",
      """
      SELECT name, identifier, last_active_at, supported_codecs, public_key
      FROM device ORDER BY identifier
      """
    ),
    ("backup", "SELECT kind, name, payload, created_at FROM backup ORDER BY kind, name"),
  ]

  private static func rows(_ sql: String, in database: AppDatabase) async throws
    -> [[String: DatabaseValue]]
  {
    try await database.read { db in
      try Row.fetchAll(db, sql: sql).map { row in
        Dictionary(row.map { ($0, $1) }, uniquingKeysWith: { first, _ in first })
      }
    }
  }

  private static func date(_ text: String) throws -> Date {
    try #require(ISO8601DateFormatter().date(from: text))
  }

  /// The rows the fixture was written from. Raw SQL rather than the repositories, so the
  /// seed does not move when the records do. Whole seconds throughout: the archive's dates
  /// are second-resolution ISO 8601.
  static func seed(_ database: AppDatabase) async throws {
    let dates = try [
      "2026-01-01T00:00:00Z", "2026-01-02T03:04:05Z", "2026-02-01T09:00:00Z",
      "2026-01-15T12:30:00Z", "2026-01-14T12:30:00Z", "2026-01-10T08:00:00Z",
      "2026-01-04T05:06:07Z", "2026-01-05T00:00:00Z", "2026-01-06T00:00:00Z",
    ].map(date)
    try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO webhook (id, url, events, created_at, follow_redirects, signing_secret_ref)
          VALUES (?, ?, ?, ?, ?, ?), (?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          1, "https://hooks.example.com/a", #"["new-message"]"#, dates[0], false, nil,
          2, "https://hooks.example.com/b", #"["*"]"#, dates[1], true, "webhook-signing-0001",
        ])
      try db.execute(
        sql: """
          INSERT INTO scheduled_message
            (id, type, payload, scheduled_for, schedule, status, error, sent_at, created_at,
             first_scheduled_for)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?), (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          1, "send-message",
          Data(#"{"chatGuid":"any;-;chat000000000000000001","message":"BB test scheduled"}"#.utf8),
          dates[2], nil, "pending", nil, nil, dates[0], dates[2],
          2, "send-message",
          Data(#"{"chatGuid":"any;-;chat000000000000000001","message":"BB test recurring"}"#.utf8),
          dates[3], Data(#"{"type":"recurring","interval":1,"intervalType":"daily"}"#.utf8),
          "failed", "BB test failure", dates[4], dates[5], nil,
        ])
      try db.execute(
        sql: """
          INSERT INTO device (id, name, identifier, last_active_at, supported_codecs, public_key)
          VALUES (?, ?, ?, ?, ?, ?), (?, ?, ?, ?, ?, ?)
          """,
        arguments: [
          1, "Test Phone", "fcm-token-0001", dates[6], #"["legacy-v1"]"#, Data([0, 1, 2, 3]),
          2, "Test Tablet", "fcm-token-0002", nil, nil, nil,
        ])
      try db.execute(
        sql: """
          INSERT INTO backup (id, kind, name, payload, created_at)
          VALUES (?, ?, ?, ?, ?), (?, ?, ?, ?, ?)
          """,
        arguments: [
          1, "theme", "Test Theme", Data(#"{"name":"Test Theme","colors":{}}"#.utf8), dates[7],
          2, "settings", "Test Settings",
          Data(#"{"name":"Test Settings","finalizeTheme":true}"#.utf8), dates[8],
        ])
    }
  }
}
