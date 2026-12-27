//  LegacyMigrationTests
//  Migrating an existing install must never lock it out.
//
//  The password is the case that matters. Every client in the field authenticates with the
//  password it was given, and installs that predate any entropy policy are exactly the ones
//  being migrated, so applying the policy at import time would refuse the migration and
//  leave a working server unable to accept its own clients. The password is adopted as-is
//  and reported on afterwards, never rejected.

import BBCore
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBPersistence
@testable import BBSettings

@Suite("Legacy config migration")
struct LegacyMigrationTests {

  @Test("A weak legacy password migrates rather than failing the import")
  func weakLegacyPasswordIsAdopted() async throws {
    // "1" fails every rule the policy has. It still has to come across: the alternative
    // is an upgrade that throws, imports nothing, and leaves the user with a server that
    // rejects the password printed in their phone.
    let url = try LegacyConfigDatabase.make([
      "password": "1",
      "socket_port": "45001",
      "auto_caffeinate": "1",
    ])
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    let result = try await LegacyConfigMigration().run(
      from: url, into: store, secrets: secrets
    )

    #expect(result.secretsMoved.contains("password"))
    #expect(try secrets.get("password") == "1")
    // And the rest of the batch landed, which it would not have if the password had
    // thrown out of the shared write.
    #expect(await store.get(Settings.socketPort) == 45001)
    #expect(await store.get(Settings.autoCaffeinate) == true)
  }

  /// A batch that fails leaves the marker unrecorded, so the import runs again; a secret it
  /// had already written would then revert one changed in between. Each one is put back.
  @Test("A failed import puts back every secret it wrote")
  func failedImportRestoresSecrets() async throws {
    struct Refused: Error {}
    let url = try LegacyConfigDatabase.make(["password": "legacy-password", "socket_port": "45001"])
    defer { try? FileManager.default.removeItem(at: url) }
    let secrets = InMemorySecretStore()
    try secrets.set("password", value: "current-password")
    let store = try await TestSettings.store(secrets: secrets)

    await #expect(throws: Refused.self) {
      try await LegacyConfigMigration().run(
        from: url, into: store, secrets: secrets, recording: { _ in throw Refused() })
    }

    #expect(try secrets.get("password") == "current-password")
    #expect(await store.get(Settings.socketPort) != 45001)
  }

  @Test("The Electron auto-install answer carries across to the live setting")
  func autoInstallUpdatesIsAdopted() async throws {
    // `auto_install_updates` was a reserved legacy row until Sparkle read it. An upgraded
    // install that had opted in keeps installing without a person at the Mac.
    let url = try LegacyConfigDatabase.make(["auto_install_updates": "1"])
    defer { try? FileManager.default.removeItem(at: url) }
    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    #expect(await store.get(Settings.autoInstallUpdates) == true)
  }

  /// An operator who set a page keeps it, since the root now defaults to not found; a path
  /// the HTML rule refuses is dropped rather than failing the import, and the root stays not
  /// found.
  @Test("An Electron landing page carries across only when it is an HTML file")
  func landingPageIsAdoptedWhenItIsAPage() async throws {
    for (path, expected) in [
      ("/Users/someone/Sites/index.html", RootPathResponse.customPage),
      ("/Users/someone/Library/Messages/chat.db", .notFound),
    ] {
      let url = try LegacyConfigDatabase.make(["landing_page_path": path])
      defer { try? FileManager.default.removeItem(at: url) }
      let secrets = InMemorySecretStore()
      let store = try await TestSettings.store(secrets: secrets)

      _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

      #expect(await store.get(Settings.rootPathResponse) == expected)
      #expect(await store.get(Settings.landingPagePath) == (expected == .customPage ? path : ""))
    }
  }

  @Test("A legacy poll interval is raised to the backup floor, never lowered")
  func pollIntervalIsRaisedToTheFloor() async throws {
    // The Electron key was a poll period, typically 1000. It now sets the backup check,
    // which must not run more often than every 30 seconds, but a user who chose a longer
    // period keeps it.
    for (legacy, expected) in [("1000", 30_000), ("500", 30_000), ("120000", 120_000)] {
      let url = try LegacyConfigDatabase.make(["db_poll_interval": legacy])
      defer { try? FileManager.default.removeItem(at: url) }
      let secrets = InMemorySecretStore()
      let store = try await TestSettings.store(secrets: secrets)

      _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

      #expect(await store.get(Settings.dbPollInterval) == expected, "legacy \(legacy)")
    }
  }

  @Test("A migrated password is visible to the store, not just to authentication")
  func migratedPasswordIsResolvable() async throws {
    // The migration puts secrets straight into the Keychain and writes no marker row.
    // Resolving through the row alone reported "no password set" on an install that
    // demonstrably had one: the auth path read the Keychain and worked, the UI read the
    // row and did not, and the two disagreed with nobody the wiser.
    let url = try LegacyConfigDatabase.make(["password": "legacy-password-value"])
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)
    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    #expect(await store.get(Settings.password) == "legacy-password-value")
    #expect(
      await store.secret(Settings.password)?.unsafeStringValue() == "legacy-password-value"
    )
  }

  @Test("A migrated weak password is still reported as weak")
  func weakPasswordIsReported() async throws {
    // Adopted, not endorsed. This is what the Settings screen renders under the field.
    let policy = PasswordPolicy()
    #expect(policy.assess("1").isConcerning)
    #expect(policy.assess("").advice != nil)
    #expect(policy.assess("bluebubbles").isConcerning)
    #expect(policy.assess(PasswordPolicy.generate()) == .strong)
  }

  @Test("A newly chosen weak password is refused")
  func newWeakPasswordIsRefused() async throws {
    // The other half of the same rule: adoption is for values that already exist, and
    // is not a way to set a new one.
    let store = try await TestSettings.store(secrets: InMemorySecretStore())
    await #expect(throws: (any Error).self) {
      try await store.set(Settings.password, to: "1")
    }
  }

  @Test("The entropy policy applies to the password and to nothing else")
  func onlyThePasswordIsPolicyGated() async throws {
    // The ngrok and zrok tokens are SECRETS, not passwords. They are issued by those
    // services and their shape is entirely theirs to decide: applying a
    // human-password entropy rule to them would reject perfectly valid credentials and
    // leave the user unable to configure a tunnel, with an error message about
    // "predictability" that makes no sense for a machine-generated token.
    let store = try await TestSettings.store(secrets: InMemorySecretStore())

    // Deliberately short and low-entropy. Every one of these must be accepted.
    try await store.set("1", forKey: Legacy.ngrokAuthToken, isSecret: true)
    try await store.set("aaa", forKey: Legacy.zrokAccountToken, isSecret: true)
    try await store.set("x", forKey: Legacy.zrokReservedToken, isSecret: true)
    try await store.set(Settings.ntfyToken, to: "tk_1")

    #expect(await store.string(forKey: Legacy.ngrokAuthToken) == "1")
    #expect(await store.string(forKey: Legacy.zrokAccountToken) == "aaa")
    #expect(await store.string(forKey: Legacy.zrokReservedToken) == "x")
    #expect(await store.secret(Settings.ntfyToken)?.unsafeStringValue() == "tk_1")

    // While the same value as a password is refused.
    await #expect(throws: (any Error).self) {
      try await store.set(Settings.password, to: "1")
    }
  }

  @Test("Only the password declares a validator among the secrets")
  func noOtherSecretDeclaresAValidator() {
    // Structural, so a future secret cannot pick up the policy by being added next to
    // the password in the registry.
    for setting in Settings.renderable where setting.isSecret {
      let isThePassword = setting.key == Settings.password.key
      #expect(
        setting.hasValidator == isThePassword,
        "\(setting.key) declares a validator it should not"
      )
    }
  }

  @Test("An empty password is allowed, because it is the shipped default")
  func emptyPasswordIsAllowed() async throws {
    // A fresh install starts here, and setup writes over it. Rejecting it would make the
    // server unconfigurable rather than more secure: the advisory covers it instead.
    let store = try await TestSettings.store(secrets: InMemorySecretStore())
    try await store.set(Settings.password, to: "")
    #expect(PasswordPolicy().assess("") == .unset)
  }

  @Test("A known setting with no rule is named, not counted as imported")
  func knownKeyWithoutRuleIsReported() async throws {
    // A Swift-only setting has no Electron row, so no rule reads it. If one ever appears in a
    // `config.db`, the person has to be told its value did not land: dropping it silently, or
    // counting it among the imported, is the failure this report exists to prevent.
    let key = Settings.connectionMethod.key
    let url = try LegacyConfigDatabase.make([key: "anything", "socket_port": "45999"])
    defer { try? FileManager.default.removeItem(at: url) }
    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    let result = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    #expect(result.notCarriedOver.map(\.key) == [key])
    #expect(!result.imported.contains(key))
    #expect(!result.skippedUnknown.contains(key))
    // A sentence for a person, not an enum case.
    #expect(result.notCarriedOver.first?.reason.contains("no migration rule") == true)
    // And the rest of the import still lands.
    #expect(await store.get(Settings.socketPort) == 45999)
  }

  @Test("Every setting kept only for the Electron import has a rule")
  func everyLegacySettingHasARule() {
    // `Settings.Legacy` exists so the import has somewhere to write; one with no rule is a
    // declaration nothing ever fills.
    for setting in Settings.Legacy.all {
      #expect(Legacy.rules[setting.key] != nil, "\(setting.key) has no migration rule")
    }
  }

  @Test("Out-of-range Electron settings land in notCarriedOver instead of aborting migration")
  func outOfRangeSettingsDoNotAbortMigration() async throws {
    let url = try LegacyConfigDatabase.make([
      "socket_port": "0",
      "db_poll_interval": "99999999",
      "log_level": "debug",
    ])
    defer { try? FileManager.default.removeItem(at: url) }

    let store = try await TestSettings.store()
    let result = try await LegacyConfigMigration().run(
      from: url, into: store, secrets: InMemorySecretStore())

    #expect(result.notCarriedOver.map(\.key) == ["socket_port"])
    #expect(await store.get(Settings.dbPollInterval) == 600_000)
    #expect(await store.get(Settings.logLevel) == "debug")
  }

  @Test("A Keychain read failure aborts migration without deleting live credentials")
  func keychainReadFailureDoesNotDeleteLiveSecret() async throws {
    final class FailingReadSecretStore: SecretStore, @unchecked Sendable {
      struct ReadError: Error {}
      private let state = Locked<[String: String]>(["password": "existing-live-password"])
      private let deletes = Locked<[String]>([])

      var deletedKeys: [String] { deletes.withLock { $0 } }

      func get(_ key: String) throws -> String? { throw ReadError() }
      func set(_ key: String, value: String) throws {
        state.withLock { $0[key] = value }
      }
      func delete(_ key: String) throws {
        deletes.withLock { $0.append(key) }
        _ = state.withLock { $0.removeValue(forKey: key) }
      }
      func contains(_ key: String) throws -> Bool {
        state.withLock { $0[key] != nil }
      }
    }

    let url = try LegacyConfigDatabase.make(["password": "old-electron-password"])
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = FailingReadSecretStore()
    let store = try await TestSettings.store()
    await #expect(throws: FailingReadSecretStore.ReadError.self) {
      _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)
    }
    #expect(secrets.deletedKeys.isEmpty)
  }
}

@Suite("Legacy database detection")
struct LegacyDatabaseDetectionTests {

  @Test("A database with no config table is not a legacy database")
  func requiresTheConfigTable() throws {
    // The Swift server's own Application Support directory is the SAME path the Electron
    // server used, so a `config.db` can exist there without ever having been one. Checking
    // only for the file made the import throw `no such table: config` on every launch:
    // and because the failure path never records the migrated marker, it retried forever.
    // Caught by booting the server, not by any test that existed.
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-notlegacy-\(UUID().uuidString).db")
    defer { try? FileManager.default.removeItem(at: url) }

    let queue = try DatabaseQueue(path: url.path)
    try queue.write { db in
      try db.execute(sql: "CREATE TABLE something_else (id INTEGER PRIMARY KEY)")
    }

    #expect(!LegacyConfigMigration().hasLegacyDatabase(at: url))
  }

  @Test("A real legacy database is detected")
  func detectsARealOne() throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-legacy-\(UUID().uuidString).db")
    defer { try? FileManager.default.removeItem(at: url) }

    let queue = try DatabaseQueue(path: url.path)
    try queue.write { db in
      try db.execute(sql: "CREATE TABLE config (name TEXT PRIMARY KEY, value TEXT)")
    }

    #expect(LegacyConfigMigration().hasLegacyDatabase(at: url))
  }

  /// A `config.db` that will not open or read must not answer "no legacy database", the same
  /// as no file at all: everything downstream would then believe there was nothing to adopt.
  @Test("A config.db that cannot be read is unreadable, not absent")
  func unreadableIsNotAbsent() async throws {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-unreadable-\(UUID().uuidString).db")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(repeating: 0x41, count: 4096).write(to: url)
    let migration = LegacyConfigMigration()

    guard case .unreadable(let reason) = migration.source(at: url) else {
      Issue.record("an unreadable config.db was reported as \(migration.source(at: url))")
      return
    }
    #expect(!reason.isEmpty)
    #expect(!migration.hasLegacyDatabase(at: url))
    // Cannot say there are none, so it does not.
    #expect(migration.hasPlaintextSecrets(at: url))

    let store = try await TestSettings.store()
    await #expect(throws: LegacyDatabaseUnreadable.self) {
      _ = try await migration.run(from: url, into: store, secrets: InMemorySecretStore())
    }
    #expect(throws: LegacyDatabaseUnreadable.self) {
      _ = try migration.removePlaintextSecrets(at: url)
    }
  }

  @Test("A missing file is not a legacy database")
  func missingFile() {
    #expect(
      !LegacyConfigMigration().hasLegacyDatabase(
        at: URL(fileURLWithPath: "/nonexistent/config.db")
      )
    )
  }
}

@Suite("Legacy migration into service namespaces")
struct LegacyNamespaceMigrationTests {

  /// A realistic Electron configuration: the values a long-running install actually holds.
  private func legacyDatabase() throws -> URL {
    try LegacyConfigDatabase.make([
      "proxy_service": "zrok",
      "zrok_token": "zrok-account-token-abc",
      "zrok_reserve_tunnel": "1",
      "zrok_reserved_name": "my-reserved-share",
      "zrok_reserved_token": "reserved-tok-xyz",
      "ngrok_key": "ngrok-authtoken-123",
      "ngrok_region": "eu",
      "ngrok_custom_domain": "example.ngrok.app",
      "password": "legacy-password",
      "socket_port": "45999",
    ])
  }

  @Test("An Electron install's tunnel configuration lands in the right namespaces")
  func tunnelSettingsAreNamespaced() async throws {
    // The whole point of the exercise. Swift-side settings can be reset at will; an
    // Electron install's cannot: these are values a user typed once and has not thought
    // about since. Landing them in the wrong place produces a tunnel that silently stops
    // working after the upgrade, with nothing to tell them what it used to be.
    let url = try legacyDatabase()
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    // Non-secret values, under the owning service.
    #expect(await store.string(forKey: Legacy.ngrokRegion) == "eu")
    #expect(await store.string(forKey: Legacy.ngrokCustomDomain) == "example.ngrok.app")
    #expect(await store.string(forKey: Legacy.zrokReservedName) == "my-reserved-share")
    #expect(await store.string(forKey: Legacy.zrokReserveTunnel) == "true")

    // Secrets, in the Keychain under their NEW names. Writing them under the old ones
    // would leave a credential sitting there looking migrated while the service (which
    // reads its own namespace) finds nothing and reports itself unconfigured.
    #expect(try secrets.get(Legacy.zrokAccountToken) == "zrok-account-token-abc")
    #expect(try secrets.get(Legacy.zrokReservedToken) == "reserved-tok-xyz")
    #expect(try secrets.get(Legacy.ngrokAuthToken) == "ngrok-authtoken-123")
  }

  @Test("The connection method becomes a service identifier")
  func proxyServiceBecomesAnIdentifier() async throws {
    // `proxy_service` held an enum case; the setting now names a service. An install that
    // was on zrok has to come back up on zrok, not on the default.
    let url = try legacyDatabase()
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    #expect(await store.get(Settings.connectionMethod) == "app.bluebubbles.proxy.zrok")
  }

  @Test("Every legacy proxy value maps to a real service")
  func everyLegacyProxyValueMaps() {
    // Including the spellings the Electron server used. An unmapped one silently becoming
    // the default is how someone's ngrok install comes back on Cloudflare.
    let known: Set<String> = [
      "app.bluebubbles.proxy.ngrok", "app.bluebubbles.proxy.zrok",
      "app.bluebubbles.proxy.lan", "app.bluebubbles.proxy.dynamic-dns",
      "app.bluebubbles.proxy.cloudflare",
    ]
    for value in ["ngrok", "zrok", "cloudflare", "lan-url", "dynamic-dns"] {
      let mapped = Legacy.connectionMethod(forLegacyProxyService: value)
      #expect(known.contains(mapped), "'\(value)' mapped to '\(mapped)'")
    }
    // Cloudflare needs no account and no configuration, so it is the safest landing place
    // for a value this version does not recognize.
    #expect(
      Legacy.connectionMethod(forLegacyProxyService: "something-new")
        == "app.bluebubbles.proxy.cloudflare")
  }

  @Test("Core settings still migrate unchanged")
  func coreSettingsAreUntouched() async throws {
    // The namespacing must not disturb what already worked. A password predating any
    // entropy policy is adopted as-is, which is the behavior the older tests pin.
    let url = try legacyDatabase()
    defer { try? FileManager.default.removeItem(at: url) }

    let secrets = InMemorySecretStore()
    let store = try await TestSettings.store(secrets: secrets)

    _ = try await LegacyConfigMigration().run(from: url, into: store, secrets: secrets)

    #expect(await store.get(Settings.socketPort) == 45999)
    #expect(try secrets.get("password") == "legacy-password")
  }
}

// MARK: - Legacy keys stay in the migration

@Suite("Legacy settings keys")
struct LegacySettingsKeyTests {

  static let legacyKeysStayInTheMigration = PolicyRule(
    rule: "An Electron-era settings key is spelled only in the registry and the one-time "
      + "migration: a legacy key read at runtime is a setting with two spellings.",
    fix: "Read the typed setting through `Settings.<name>` instead of the legacy key.",
    home: #"docs/agents/database.md, "Settings storage""#)

  /// The Electron server's keys exist here so the one-time import can read them. Nothing
  /// else may: a legacy key read at runtime is a setting with two spellings, and the UI
  /// renders neither.
  @Test("A legacy key is spelled only in the registry and the migration")
  func legacyKeysAreReadOnlyByTheMigration() throws {
    // The registry is `SettingsRegistry.swift` and its `SettingsRegistry+*.swift` sections.
    func isAllowed(_ file: SourceFile) -> Bool {
      file.name == "LegacyConfigMigration.swift" || file.name.hasPrefix("SettingsRegistry")
    }
    let keys = Settings.Legacy.all.map(\.key)

    var offenders: [String] = []
    for file in try SourceScanner.swiftFiles(under: "Sources") where !isAllowed(file) {
      let code = file.code
      for key in keys where code.contains("\"\(key)\"") || code.contains("Legacy.") {
        offenders.append("\(file.path): \(key)")
      }
    }
    #expect(offenders.isEmpty, Self.legacyKeysStayInTheMigration.comment(offenders))
  }
}
