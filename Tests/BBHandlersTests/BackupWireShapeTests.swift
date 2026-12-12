//  BackupWireShapeTests
//  The theme and settings backup routes hand back the document the client saved.
//
//  A save is `{name, data}` and a read answers with the `data` documents, each carrying
//  `name`. Storing the whole body made every read one level too deep: a client restoring a
//  theme found `{name, data: {…}}` where it expected the theme. The recorded fixtures cannot
//  catch that, because the read fixtures were recorded against an empty store and the
//  parity diff compares an empty array with an empty array.
//
//  Also pinned: `?name=` answers ONE object rather than an array of one, a name that is not
//  stored answers with no `data` key, and deleting a name that is not stored is a 200.

import BBAppStore
import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBPersistence
import BBSettings
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Backup wire shape")
struct BackupWireShapeTests {

  private struct Host: AdminInterfaceProviding {
    let admin: AdminInterface
  }

  private func registry() async throws -> HandlerRegistry {
    let database = try AppDatabase.inMemory(contributors: [
      SettingsSchema.self, InterfacesSchema.self,
    ])
    let admin = AdminInterface(
      database: database,
      alerts: AlertCenter(),
      settings: try await TestSettings.store(database: database),
      countReads: nil
    )
    var registry = HandlerRegistry()
    AdminHandlers.registerBackups(into: &registry, context: Host(admin: admin))
    return registry
  }

  private func call(
    _ registry: HandlerRegistry, _ id: HandlerID, _ method: HTTPMethod,
    query: [String: String] = [:], body: JSONValue? = nil
  ) async throws -> RouteResult {
    let handler = try #require(registry.handler(for: id))
    return try await handler(
      APIRequestContext(
        method: method, path: "/api/v1/backup/theme", queryParameters: query,
        headers: ["content-type": "application/json"],
        body: try body?.serialize()))
  }

  private func data(_ result: RouteResult) -> JSONValue? {
    guard case .data(let data, _, _) = result else { return nil }
    return data
  }

  private static let theme: JSONValue = .object([
    "surfaceColor": .string("#1e1e1e"), "primaryColor": .string("#4990e2"),
  ])

  @Test("A listing returns the saved document with its name, not the request body")
  func listingIsTheDocument() async throws {
    let registry = try await registry()
    _ = try await call(
      registry, .backupCreateTheme, .post,
      body: .object(["name": .string("Fixture Theme"), "data": Self.theme]))

    let listed = data(try await call(registry, .backupGetTheme, .get))
    #expect(
      listed
        == .array([
          .object([
            "name": .string("Fixture Theme"),
            "surfaceColor": .string("#1e1e1e"), "primaryColor": .string("#4990e2"),
          ])
        ]))
  }

  @Test("A document that names itself keeps its own name")
  func ownNameWins() async throws {
    let registry = try await registry()
    let settings: JSONValue = .object(["name": .string("Kept"), "autoStart": .bool(false)])
    _ = try await call(
      registry, .backupCreateSettings, .post,
      body: .object(["name": .string("Fixture Settings"), "data": settings]))

    let listed = data(try await call(registry, .backupGetSettings, .get))
    #expect(listed == .array([settings]))
  }

  @Test("?name= answers one object, and nothing at all for a name not stored")
  func namedReadIsOneObject() async throws {
    let registry = try await registry()
    _ = try await call(
      registry, .backupCreateTheme, .post,
      body: .object(["name": .string("Fixture Theme"), "data": Self.theme]))

    let one = try await call(
      registry, .backupGetTheme, .get, query: ["name": "Fixture Theme"])
    #expect(data(one)?["name"] == .string("Fixture Theme"))
    #expect(data(one)?["surfaceColor"] == .string("#1e1e1e"))

    let none = try await call(registry, .backupGetTheme, .get, query: ["name": "Absent Theme"])
    guard case .data(let body, _, let message) = none else {
      Issue.record("expected a data result, got \(none)")
      return
    }
    #expect(body == nil)
    #expect(message == "No theme found!")
  }

  @Test("Deleting a name that is not stored succeeds")
  func deleteIsIdempotent() async throws {
    let registry = try await registry()
    let result = try await call(
      registry, .backupDeleteTheme, .delete, body: .object(["name": .string("Absent Theme")]))
    #expect(data(result) == nil)
  }

  /// `InterfacesSchema` without `registerSchema`, so a database can stop just short of the
  /// unwrap and hold rows in the shape a released save route wrote.
  private enum InterfacesBeforeUnwrap: SchemaContributor {
    static let schemaNamespace = InterfacesSchema.schemaNamespace
    static let legacyMigrationIdentifiers = InterfacesSchema.legacyMigrationIdentifiers
    static func registerSchemaBeforeTimestampRename(in migrator: inout DatabaseMigrator) {
      InterfacesSchema.registerSchemaBeforeTimestampRename(in: &migrator)
    }
  }

  @Test("Upgrading unwraps every stored request body and leaves unreadable rows alone")
  func migrationUnwrapsStoredBodies() async throws {
    let queue = try DatabaseQueue()
    try AppDatabase(queue: queue).migrate(contributors: [InterfacesBeforeUnwrap.self])

    let wrappedTheme: JSONValue = .object(["name": .string("Fixture Theme"), "data": Self.theme])
    let wrappedSettings: JSONValue = .object([
      "name": .string("Fixture Settings"),
      "data": .object(["name": .string("Kept"), "sendDelay": .int(0)]),
    ])
    let unreadable = Data("{not json".utf8)
    try await queue.write { db in
      for (kind, name, payload) in [
        ("theme", "Fixture Theme", try wrappedTheme.serialize()),
        ("settings", "Fixture Settings", try wrappedSettings.serialize()),
        ("theme", "Broken Theme", unreadable),
      ] {
        try db.execute(
          sql: "INSERT INTO backup (kind, name, payload, created_at) VALUES (?, ?, ?, ?)",
          arguments: [kind, name, payload, Date()])
      }
    }

    try AppDatabase(queue: queue).migrate(contributors: [InterfacesSchema.self])

    let stored = try await queue.read { db in
      try Row.fetchAll(db, sql: "SELECT name, payload FROM backup").reduce(into: [:]) {
        (rows: inout [String: Data], row) in rows[row["name"]] = row["payload"]
      }
    }
    #expect(
      try JSONValue.parse(try #require(stored["Fixture Theme"]))
        == .object([
          "name": .string("Fixture Theme"),
          "surfaceColor": .string("#1e1e1e"), "primaryColor": .string("#4990e2"),
        ]))
    // The document's own `name` survives; the route's is not written over it.
    let settings = try JSONValue.parse(try #require(stored["Fixture Settings"]))
    #expect(Set(settings.objectKeys) == ["name", "sendDelay"])
    #expect(settings["name"] == .string("Kept"))
    #expect(stored["Broken Theme"] == unreadable)
  }
}
