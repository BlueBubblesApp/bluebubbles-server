//  DeviceRegistrationTests
//  The push registration write path, which nothing had ever executed.
//
//  `DeviceRepository.register` is the statement behind `POST /api/v1/fcm/device`: the call
//  every client makes on launch and after every FCM token rotation. It inserted into
//  `device.last_active`, and no such column exists: `createDevices` creates that name and
//  `normaliseTimestampColumnNames`, which runs after it on every install, renames it to
//  `last_active_at`. The record's `CodingKeys` had followed the rename; the hand-written SQL
//  next to them had not. Every registration failed at prepare time.
//
//  It survived a full test suite because every test that touched this table went through
//  `tokens()`, `prune()` or `deleteAll()`: the three statements that do not name the column.
//  So the tests below exercise the WRITE, and pin the schema the write assumes.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md. Registration tokens here are obvious fakes.

import BBAppStore
import BBEvents
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBMedia
import BBPersistence
import BBPushKit
import BBSettings
import Foundation
import GRDB
import Testing

@Suite("Device registration")
struct DeviceRegistrationTests {

  private func database() throws -> AppDatabase {
    try AppDatabase.inMemory(contributors: [InterfacesSchema.self])
  }

  /// The regression, in the plainest form it has: the statement runs at all.
  @Test("Registering a device stores it")
  func registerStoresTheDevice() async throws {
    let database = try database()
    let devices = DeviceRepository(database: database)

    try await devices.register(name: "Test Phone", identifier: "fcm-token-aaa")

    #expect(try await devices.tokens() == ["fcm-token-aaa"])
  }

  /// A client re-registers on every launch, so the common path is a conflict, not an insert.
  /// A plain insert would fail the unique constraint and read to the user as the server
  /// rejecting their phone.
  @Test("Re-registering the same token updates the row rather than adding one")
  func reRegistrationUpserts() async throws {
    let database = try database()
    let devices = DeviceRepository(database: database)
    let first = Date(timeIntervalSince1970: 1_700_000_000)
    let second = first.addingTimeInterval(3600)

    try await devices.register(name: "Old Name", identifier: "fcm-token-bbb", at: first)
    try await devices.register(name: "New Name", identifier: "fcm-token-bbb", at: second)

    let rows = try await database.read { db in try Device.fetchAll(db) }
    #expect(rows.count == 1)
    #expect(rows.first?.name == "New Name")
    #expect(rows.first?.lastActive == second)
  }

  /// `supported_codecs` and `public_key` are negotiated on a different path from the one
  /// that registers a token. A registration that does not carry them must not blank them;
  /// which is the whole reason this is a targeted `DO UPDATE SET` and not a record upsert.
  @Test("A re-registration leaves negotiated capabilities alone")
  func negotiatedColumnsSurvive() async throws {
    let database = try database()
    let devices = DeviceRepository(database: database)
    let key = Data([0x01, 0x02, 0x03])

    try await database.write { db in
      try Device(
        name: "Test Phone",
        identifier: "fcm-token-ccc",
        lastActive: Date(timeIntervalSince1970: 1_700_000_000),
        supportedCodecs: "sealed-v2,legacy-v1",
        publicKey: key
      ).insert(db)
    }

    try await devices.register(name: "Test Phone Renamed", identifier: "fcm-token-ccc")

    let row = try await database.read { db in try Device.fetchOne(db) }
    #expect(row?.name == "Test Phone Renamed")
    #expect(row?.supportedCodecs == "sealed-v2,legacy-v1")
    #expect(row?.publicKey == key)
  }

  /// The check that would have caught the drift on its own. `register` names its column in a
  /// string, so nothing in the compiler connects it to the migration that renamed it, but
  /// the migrated schema is knowable, and this asserts what it actually is.
  @Test("The migrated device table carries last_active_at, not last_active")
  func migratedColumnName() async throws {
    let database = try database()

    let columns = try await database.read { db in
      try Row.fetchAll(db, sql: "PRAGMA table_info(device)")
        .compactMap { $0["name"] as String? }
    }

    #expect(columns.contains("last_active_at"))
    #expect(!columns.contains("last_active"))
  }

  // MARK: - A declaration on the registration

  private struct Host: DeviceDirectoryProviding & PushCredentialProviding {
    let deviceDirectory: DeviceDirectory
    let pushCredentials = PushCredentialStore(secrets: InMemorySecretStore())
  }

  /// Posts `body` to `fcm/device` through the real handler and answers the stored row.
  private func post(_ body: String, into database: AppDatabase) async throws -> Device? {
    var registry = HandlerRegistry()
    PushHandlers.register(
      into: &registry,
      context: Host(
        deviceDirectory: DeviceDirectory(repository: DeviceRepository(database: database))))
    let handler = try #require(registry.handler(for: .fcmRegisterDevice))
    _ = try await handler(
      APIRequestContext(
        method: .post, path: "/api/v1/fcm/device",
        headers: ["content-type": "application/json"], body: Data(body.utf8)))
    return try await database.read { db in try Device.fetchOne(db) }
  }

  private static let key = Data(repeating: 0x5A, count: 32)

  @Test("A registration that declares codecs and a key stores both, strongest first")
  func declarationIsStored() async throws {
    let database = try database()
    let row = try await post(
      #"{"name":"Test Phone","identifier":"fcm-token-ddd","supportedCodecs":["reference-v2","sealed-v2"],"publicKey":"\#(Self.key.base64EncodedString())"}"#,
      into: database)
    #expect(row?.supportedCodecs == "sealed-v2,reference-v2,legacy-v1")
    #expect(row?.publicKey == Self.key)
  }

  /// What every shipped client sends. The row must look exactly as it did before the
  /// fields were read: both columns null, which is legacy.
  @Test("A registration that declares nothing stores nothing")
  func plainRegistrationStoresNoDeclaration() async throws {
    let database = try database()
    let row = try await post(#"{"name":"Test Phone","identifier":"fcm-token-eee"}"#, into: database)
    #expect(row?.supportedCodecs == nil)
    #expect(row?.publicKey == nil)
  }

  /// The reference ignores both fields, so refusing a bad one would be a 400 where it
  /// answers 200. A key of the wrong length is no key; the list still stands.
  @Test("A malformed key is accepted and read as no key")
  func malformedKeyDegrades() async throws {
    let database = try database()
    let row = try await post(
      #"{"name":"Test Phone","identifier":"fcm-token-fff","supportedCodecs":"sealed-v2","publicKey":"AQID"}"#,
      into: database)
    #expect(row?.supportedCodecs == "sealed-v2,legacy-v1")
    #expect(row?.publicKey == nil)
  }

  @Test("A later declaration replaces the earlier one, key included; a bare one keeps it")
  func laterDeclarationReplaces() async throws {
    let database = try database()
    _ = try await post(
      #"{"name":"Test Phone","identifier":"fcm-token-ggg","supportedCodecs":["sealed-v2"],"publicKey":"\#(Self.key.base64EncodedString())"}"#,
      into: database)

    let bare = try await post(
      #"{"name":"Test Phone","identifier":"fcm-token-ggg"}"#, into: database)
    #expect(bare?.supportedCodecs == "sealed-v2,legacy-v1")
    #expect(bare?.publicKey == Self.key)

    let replaced = try await post(
      #"{"name":"Test Phone","identifier":"fcm-token-ggg","supportedCodecs":["reference-v2"]}"#,
      into: database)
    #expect(replaced?.supportedCodecs == "reference-v2,legacy-v1")
    #expect(replaced?.publicKey == nil)
  }

  /// The read the delivery path makes: what was declared comes back as capabilities.
  @Test("The directory hands the delivery path each device's declaration")
  func directoryReadsDeclarations() async throws {
    let database = try database()
    let directory = DeviceDirectory(repository: DeviceRepository(database: database))
    try await directory.register(name: "Plain", identifier: "fcm-token-hhh")
    try await directory.register(
      name: "Sealed", identifier: "fcm-token-iii",
      declaration: TargetCapabilities(supportedCodecs: [.sealedV2, .legacyV1], publicKey: Self.key))

    let targets = await directory.pushTargets()
    #expect(targets.map(\.token) == ["fcm-token-hhh", "fcm-token-iii"])
    #expect(targets[0].capabilities.supportedCodecs == [.legacyV1])
    #expect(targets[0].capabilities.publicKey == nil)
    #expect(targets[1].capabilities.supportedCodecs == [.sealedV2, .legacyV1])
    #expect(targets[1].capabilities.publicKey == Self.key)
  }
}
