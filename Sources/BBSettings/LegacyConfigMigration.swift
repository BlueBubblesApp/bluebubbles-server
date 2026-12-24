//  LegacyConfigMigration
//  Imports the Electron server's config.db into the typed store, once.
//
//  The old table is (name TEXT, value TEXT) with types inferred on read:
//
//      if (input === "1" || input === "0") return Boolean(Number(input));
//      if (/^-{0,1}\d+$/.test(input)) return Number(input);
//      return input;
//
//  So the migration cannot ask the old store what type a value is: it has to consult the
//  DECLARED type for each key and coerce from the raw string. That is the whole point: this
//  is the moment the guessing stops.
//
//  The old file is left untouched by `run`, so downgrading to the Electron server during a
//  beta still works.
//
//  That includes the secrets. Both connections are opened `readonly = true`; the only write
//  to the old database is `removePlaintextSecrets` below, a SEPARATE and consented step the
//  migration wizard offers after the copy into the Keychain has succeeded. Separate because
//  it is the one irreversible thing here, and because deleting those rows is exactly what
//  breaks the downgrade path promised above. Nobody should get that as a side effect of
//  importing their settings.
//
//  See `docs/agents/database.md` and § Security.

import BBCore
import Foundation
import GRDB
import Logging

package struct LegacyConfigMigration: Sendable {

  package struct Result: Sendable {
    /// A legacy key that was recognized and could not be carried over, and why. The reason is
    /// a sentence for a person; the value is deliberately not kept, since the row may hold a
    /// credential.
    package struct NotCarriedOver: Sendable, Equatable {
      package let key: String
      package let reason: String
    }

    package var imported: [String] = []
    package var secretsMoved: [String] = []
    package var skippedUnknown: [String] = []
    /// Known keys whose value did not land. Not a failure of the import, which commits the
    /// rest, but never silent either: the migration step names each one.
    package var notCarriedOver: [NotCarriedOver] = []
  }

  private let logger = Logger(label: "bluebubbles.settings.migration")

  package init() {}

  package static var legacyDatabaseURL: URL { ApplicationSupport.electronConfigDatabase }

  package enum Source: Sendable, Equatable {
    /// No file, or a database with no `config` table: nothing to adopt.
    case absent
    /// A readable Electron `config` table.
    case present
    /// A file that could not be opened or read, and why. NOT absent: it may be the very
    /// installation to adopt, behind a permission, a lock or damage.
    case unreadable(String)
  }

  /// What is at `url`, telling "nothing there" from "something there that cannot be read".
  ///
  /// Checks for the `config` TABLE, not just the file: the Swift server's own directory sits
  /// at the same path, so a `config.db` can exist that never belonged to the Electron server,
  /// and importing it would fail without recording the marker, on every launch.
  ///
  /// An open or a read that fails is `.unreadable`, never `.absent`: absent would bring the
  /// server up on defaults with no password beside an installation it could not open, and
  /// record the settings step done with nothing imported, the outcome
  /// `MigrationStep.isBlocking` exists to prevent.
  package func source(at url: URL = legacyDatabaseURL) -> Source {
    guard FileManager.default.fileExists(atPath: url.path) else { return .absent }

    var configuration = Configuration()
    configuration.readonly = true
    do {
      let queue = try DatabaseQueue(path: url.path, configuration: configuration)
      return try queue.read { db in try db.tableExists("config") } ? .present : .absent
    } catch {
      return .unreadable(DiagnosticText.sentence(for: error))
    }
  }

  /// Whether there is a readable legacy database here. See `source(at:)`, which is the
  /// question to ask when "absent" and "unreadable" lead to different places.
  package func hasLegacyDatabase(at url: URL = legacyDatabaseURL) -> Bool {
    source(at: url) == .present
  }

  /// Throws for a database that is there and cannot be read; true when there is one to read.
  private func requireReadable(at url: URL) throws -> Bool {
    switch source(at: url) {
    case .absent: false
    case .present: true
    case .unreadable(let reason): throw LegacyDatabaseUnreadable(reason: reason)
    }
  }

  /// Reads the legacy config table and writes it into `store` as typed values.
  ///
  /// Opened READ-ONLY. `run` never modifies the Electron server's database, including the
  /// plaintext secrets, which survive the copy into the Keychain. Removing them is
  /// `removePlaintextSecrets`, a separate step the user accepts.
  ///
  /// - Parameter recording: Written into the SAME batch as the import, so the caller's "done"
  ///   marker commits atomically with the values. A process that died between two writes
  ///   would re-run the import, which writes every key unconditionally and so reverts
  ///   whatever the user changed in between.
  package func run(
    from url: URL = legacyDatabaseURL,
    into store: SettingsStore,
    secrets: any SecretStore,
    recording: (@Sendable (inout SettingsBatch) throws -> Void)? = nil
  ) async throws -> Result {
    var result = Result()
    guard try requireReadable(at: url) else { return result }
    let raw = try await Self.values(at: url)

    // Secrets first, so a failure part-way leaves them in the Keychain rather than
    // half-migrated in plaintext, and REVERSIBLY, because the batch below can still throw:
    // a failed batch leaves the marker unrecorded, the import re-runs, and a kept secret write
    // would revert a password changed here. `SettingsStore.write` rolls back the same way.
    var undoSecrets: [SecretUndo] = []
    try Self.moveSecrets(from: raw, into: secrets, undo: &undoSecrets, result: &result)
    do {
      try await store.write { batch in
        Self.apply(raw, to: &batch, result: &result)
        // Last, inside the same transaction. See `recording` above.
        try recording?(&batch)
      }
    } catch {
      Self.rollBack(undoSecrets, in: secrets)
      throw error
    }
    log(result)
    return result
  }

  /// The `config` table's rows, name to value.
  private static func values(at url: URL) async throws -> [String: String] {
    var configuration = Configuration()
    configuration.readonly = true
    let legacy = try DatabaseQueue(path: url.path, configuration: configuration)

    // Mapped INSIDE the closure so the result is Sendable, which selects GRDB's async
    // overload. Returning `Row` values would resolve to the synchronous one and block
    // while looking asynchronous.
    return try await legacy.read { db in
      var values: [String: String] = [:]
      for row in try Row.fetchAll(db, sql: "SELECT name, value FROM config") {
        let name: String = row["name"]
        let value: String? = row["value"]
        values[name] = value ?? ""
      }
      return values
    }
  }

  /// A secret written by the import, with what it replaced, so a failed import can put it
  /// back.
  private struct SecretUndo {
    let key: String
    let previous: String?
  }

  /// Writes every legacy secret to the secret store, recording each write in `undo`.
  private static func moveSecrets(
    from raw: [String: String], into secrets: any SecretStore, undo: inout [SecretUndo],
    result: inout Result
  ) throws {
    // Secrets that belong to a service go under their NEW name: see
    // `Legacy.secretDestinations`.
    let destinations =
      Settings.secretKeys.map { (legacyKey: $0, destination: $0) }
      + Legacy.secretDestinations.map { (legacyKey: $0.key, destination: $0.value) }
    for (legacyKey, destination) in destinations {
      guard let value = raw[legacyKey], !value.isEmpty else { continue }
      // What it replaces, for `rollBack` alone: one that cannot be read is recorded as
      // none, and a rollback removes what the import wrote in its place.
      undo.append(SecretUndo(key: destination, previous: try? secrets.get(destination)))
      try secrets.set(destination, value: value)
      result.secretsMoved.append(destination)
    }
  }

  /// Puts back every secret the import wrote, newest first.
  private static func rollBack(_ undo: [SecretUndo], in secrets: any SecretStore) {
    for entry in undo.reversed() {
      if let previous = entry.previous {
        try? secrets.set(entry.key, value: previous)
      } else {
        try? secrets.delete(entry.key)
      }
    }
  }

  /// Applies each legacy value through its rule, sorting every key into imported, not
  /// carried over, or unknown.
  private static func apply(
    _ raw: [String: String], to batch: inout SettingsBatch, result: inout Result
  ) {
    for (key, value) in raw.sorted(by: { $0.key < $1.key }) {
      guard let rule = Legacy.rules[key] else {
        // A key the registry declares and no rule reads is reported, never dropped as
        // unknown and never counted as imported. None can appear while every declared
        // key without a rule is a Swift-only setting that no Electron `config.db` holds;
        // this is what says so the day that stops being true.
        if Settings.allKeys.contains(key) {
          result.notCarriedOver.append(
            Result.NotCarriedOver(
              key: key,
              reason: DiagnosticText.sentence(for: LegacyMigrationError.noRuleForKey(key))))
        } else {
          result.skippedUnknown.append(key)
        }
        continue
      }
      do {
        try rule.apply(value, &batch)
        result.imported.append(key)
      } catch {
        result.notCarriedOver.append(
          Result.NotCarriedOver(key: key, reason: DiagnosticText.sentence(for: error)))
      }
    }
  }

  private func log(_ result: Result) {
    logger.info(
      "Imported legacy configuration",
      metadata: [
        "imported": .stringConvertible(result.imported.count),
        "secretsMovedCount": .stringConvertible(result.secretsMoved.count),
        "skipped": .stringConvertible(result.skippedUnknown.count),
        "notCarriedOver": .stringConvertible(result.notCarriedOver.count),
      ])
    if !result.notCarriedOver.isEmpty {
      // Setting KEYS only, which name a setting and never a person; the values stay out.
      logger.warning(
        "Some legacy settings were not carried over",
        metadata: ["keys": .string(result.notCarriedOver.map(\.key).joined(separator: ", "))])
    }
  }

  /// Deletes the plaintext credential rows from the Electron `config.db`.
  ///
  /// **The only thing in this file that writes to the old database, and the only
  /// irreversible step in the whole migration.** Without it, moving a secret to the
  /// Keychain leaves the readable copy behind.
  ///
  /// Two things it deliberately does NOT do:
  ///
  ///   - It does not check that the Keychain copy exists. That is the CALLER's job, and the
  ///     migration wizard enforces it by refusing to offer this step until the settings step
  ///     has completed. Deleting first would destroy the only copy of a password.
  ///   - It does not remove the file, or any non-secret row. A downgrade to the Electron
  ///     server still finds its configuration; what it will not find is the credentials,
  ///     which is the point and is why the user is asked first.
  ///
  /// - Returns: the keys actually removed, so the caller can say what happened.
  @discardableResult
  package func removePlaintextSecrets(at url: URL = legacyDatabaseURL) throws -> [String] {
    // Unreadable THROWS rather than reporting nothing removed: "no readable credentials
    // were left" recorded as done would never offer the step again, with them still there.
    guard try requireReadable(at: url) else { return [] }

    // Read-WRITE, uniquely. Everything else here opens `readonly = true`.
    let legacy = try DatabaseQueue(path: url.path)
    let keys = Legacy.plaintextSecretKeys

    return try legacy.write { db in
      var removed: [String] = []
      for key in keys.sorted() {
        // `changes` rather than a prior SELECT: one statement, and it reports whether the
        // row was actually there so an empty result is distinguishable from a no-op.
        try db.execute(sql: "DELETE FROM config WHERE name = ?", arguments: [key])
        if db.changesCount > 0 { removed.append(key) }
      }
      return removed
    }
  }

  /// Whether any credential is still sitting in the clear.
  ///
  /// A database that cannot be read answers TRUE: this cannot say there are none, and the
  /// step it gates reports the reason when it runs. Answering false would hide the step
  /// while the credentials it exists to remove may still be readable to anyone else.
  package func hasPlaintextSecrets(at url: URL = legacyDatabaseURL) -> Bool {
    switch source(at: url) {
    case .absent: return false
    case .unreadable: return true
    case .present: break
    }
    var configuration = Configuration()
    configuration.readonly = true
    let keys = Legacy.plaintextSecretKeys
    do {
      let legacy = try DatabaseQueue(path: url.path, configuration: configuration)
      return try legacy.read { db in
        for key in keys {
          let value = try String.fetchOne(
            db, sql: "SELECT value FROM config WHERE name = ?", arguments: [key])
          if let value, !value.isEmpty { return true }
        }
        return false
      }
    } catch {
      return true
    }
  }
}

/// An Electron `config.db` that is there and could not be read.
///
/// Thrown rather than treated as "no installation": see `LegacyConfigMigration.source(at:)`.
/// The migration step records `.failed` with this sentence, which keeps a blocking step
/// blocking and tells the person why, and what to do if the file is not an installation.
package struct LegacyDatabaseUnreadable: BBError, Equatable, CustomStringConvertible {
  package let reason: String

  package init(reason: String) { self.reason = reason }

  package var code: String { "migration.legacy_database_unreadable" }
  package var domain: Subsystem { .migration }
  package var title: String { "The previous installation could not be read" }
  package var body: String {
    "The previous installation's settings (config.db) are there but could not be read, so "
      + "nothing was imported. If that file is not from a BlueBubbles server, move it out "
      + "of the folder and try again. (\(reason))"
  }
  package var description: String { body }
}

/// A legacy key this migration recognizes but has no rule for. See `LegacyConfigMigration.run`.
///
/// Reported in `Result.notCarriedOver`, which the migration step puts in front of the person
/// through `MigrationRunner`'s detail line.
enum LegacyMigrationError: BBError, CustomStringConvertible {
  case noRuleForKey(String)

  var code: String { "settings.legacy_key_without_rule" }
  var domain: Subsystem { .migration }
  var title: String { "A setting could not be carried over" }
  var description: String { body }
  var context: [String: DiagnosticValue] {
    switch self {
    case .noRuleForKey(let key): ["key": .string(key)]
    }
  }

  var body: String {
    switch self {
    case .noRuleForKey:
      "It is a known setting with no migration rule, so its value was not carried over"
    }
  }
}

/// What one Electron `config` row becomes.
///
/// A rule rather than a case in a switch, so the whole mapping is one table that can be read,
/// reviewed and tested as a unit, and so every destination is a typed `Setting` or a service
/// field named in `Legacy`, never a key spelled as a string at the point of use.
struct LegacyRule: Sendable {
  let apply: @Sendable (_ raw: String, _ batch: inout SettingsBatch) throws -> Void

  /// The declared type wins. The Electron coercion returns `"0"` and `"1"` as booleans, so a
  /// numeric setting whose value happens to be 0 or 1 has to be read by its declaration.
  static func int(_ setting: Setting<Int>, fallback: Int) -> LegacyRule {
    LegacyRule { raw, batch in try batch.set(setting, to: Int(raw) ?? fallback) }
  }

  static func double(_ setting: Setting<Double>, fallback: Double) -> LegacyRule {
    LegacyRule { raw, batch in try batch.set(setting, to: Double(raw) ?? fallback) }
  }

  /// `ifEmpty` replaces an empty row, which the Electron store wrote for "never chosen".
  static func string(_ setting: Setting<String>, ifEmpty: String? = nil) -> LegacyRule {
    LegacyRule { raw, batch in
      try batch.set(setting, to: raw.isEmpty ? (ifEmpty ?? raw) : raw)
    }
  }

  static func bool(_ setting: Setting<Bool>) -> LegacyRule {
    LegacyRule { raw, batch in try batch.set(setting, to: legacyBool(raw)) }
  }

  /// An enum, tolerating a value this version does not know by falling back to `fallback`.
  static func choice<Value: SettingValue & RawRepresentable>(
    _ setting: Setting<Value>, fallback: Value
  ) -> LegacyRule where Value.RawValue == String {
    LegacyRule { raw, batch in try batch.set(setting, to: Value(rawValue: raw) ?? fallback) }
  }

  /// A setting that now belongs to a connection-method service. Written with `setDynamic`
  /// because the destination is a manifest field rather than a compiled-in descriptor:
  /// `zrok_reserved_name` becomes `app.bluebubbles.proxy.zrok.reserved_name`, which no
  /// `Setting<Value>` declares.
  static func serviceField(_ key: String, ifEmpty: String? = nil) -> LegacyRule {
    LegacyRule { raw, batch in
      batch.setDynamic(raw.isEmpty ? (ifEmpty ?? raw) : raw, forKey: key, isSecret: false)
    }
  }

  /// A service-owned switch, stored as the `"true"`/`"false"` a manifest form reads.
  static func serviceSwitch(_ key: String) -> LegacyRule {
    LegacyRule { raw, batch in
      batch.setDynamic(legacyBool(raw) ? "true" : "false", forKey: key, isSecret: false)
    }
  }

  /// Recognized, so it is not reported as unknown, and deliberately written nowhere: a secret
  /// already moved to the Keychain, or a retired setting.
  static let writtenElsewhere = LegacyRule { _, _ in }

  private static func legacyBool(_ raw: String) -> Bool { Bool(loose: raw) ?? false }
}

/// Where the Electron server's keys land.
///
/// One table, because this is the ONE mapping in the settings layer that has to keep working
/// forever: an Electron install's values were typed once (an ngrok token, a reserved zrok
/// share name), and landing one in the wrong place is a tunnel that silently stops working
/// after an upgrade. Adding a service means adding rows here.
package enum Legacy {

  // MARK: - Destinations
  //
  // Fully qualified, matching each service's manifest. Written out literally rather than
  // assembled from `BuiltInManifests`, because this module cannot see that one, and
  // because a constant is what a migration should be: if an identifier ever changes, this
  // file must be updated deliberately rather than following along silently.
  package static let ngrokAuthToken = "app.bluebubbles.proxy.ngrok.auth_token"
  package static let ngrokRegion = "app.bluebubbles.proxy.ngrok.region"
  package static let ngrokCustomDomain = "app.bluebubbles.proxy.ngrok.custom_domain"
  /// Retained even though the manifest declares no field for it: `ngrok_protocol` is
  /// meaningful to an existing install and dropping it silently would lose a choice the
  /// user made. It is migrated and simply unread until the field exists.
  package static let ngrokProtocol = "app.bluebubbles.proxy.ngrok.protocol"

  package static let zrokAccountToken = "app.bluebubbles.proxy.zrok.account_token"
  package static let zrokReserveTunnel = "app.bluebubbles.proxy.zrok.reserve_tunnel"
  package static let zrokReservedName = "app.bluebubbles.proxy.zrok.reserved_name"
  package static let zrokReservedToken = "app.bluebubbles.proxy.zrok.reserved_token"

  // MARK: - Rules

  /// Every Electron `config` key this migration carries over, and what each becomes.
  ///
  /// The KEYS are Electron spellings, and literals for that reason: they name rows in the old
  /// database. The destinations are typed settings or the service fields above and never a
  /// literal, because a destination spelled as a string is a setting that silently stops being
  /// written the day it is renamed. `SettingKeyLiteralTests` holds this file to that: a declared
  /// key may appear here only as a table key.
  static let rules: [String: LegacyRule] = [
    "socket_port": .int(Settings.socketPort, fallback: 1234),
    // The Electron poll period becomes the backup-check period, which has a 30-second floor.
    // A user who set it HIGHER keeps their value; everyone else is raised to it.
    "db_poll_interval": LegacyRule { raw, batch in
      try batch.set(Settings.dbPollInterval, to: max(30_000, Int(raw) ?? 30_000))
    },
    "last_fcm_restart": .int(Settings.lastFcmRestart, fallback: 0),
    // Stored by the Electron server as the STRING "0.0" so its coercion would not read it as a
    // boolean. A Double here.
    "start_delay": .double(Settings.startDelay, fallback: 0),

    // Secrets: the real value already went to the Keychain, and must not be written back into
    // the database. Deliberately NOT run through `batch.set`, and that is the point for the
    // password: one carried over from the Electron server predates any entropy policy, and
    // applying the policy to it would fail the migration and lock the install out of every
    // client it has. An existing password is adopted as-is; the UI reports on its strength.
    "password": .writtenElsewhere,
    "ngrok_key": .writtenElsewhere,
    "zrok_token": .writtenElsewhere,
    "zrok_reserved_token": .writtenElsewhere,

    "server_address": .string(Settings.serverAddress),
    // An operator's own page keeps being served, which is what they set it for. Only a path
    // `LandingPageFile` accepts is carried: an Electron server served any file at the root,
    // and one that is not HTML is dropped rather than failing the migration, leaving the root
    // on its default of not found.
    "landing_page_path": LegacyRule { raw, batch in
      guard !raw.isEmpty, LandingPageFile.refusal(forPath: raw) == nil else { return }
      try batch.set(Settings.landingPagePath, to: raw)
      try batch.set(Settings.rootPathResponse, to: .customPage)
    },
    "private_api_mode": .string(Settings.Legacy.privateAPIMode, ifEmpty: "process-dylib"),
    "log_level": .string(Settings.logLevel, ifEmpty: "info"),

    // Settings that belong to a connection-method service rather than to the core.
    "ngrok_protocol": .serviceField(ngrokProtocol, ifEmpty: "http"),
    "ngrok_region": .serviceField(ngrokRegion, ifEmpty: "us"),
    "ngrok_custom_domain": .serviceField(ngrokCustomDomain),
    "zrok_reserved_name": .serviceField(zrokReservedName),
    "zrok_reserve_tunnel": .serviceSwitch(zrokReserveTunnel),
    // Renamed as well as translated: `proxy_service` is `connection_method` here, and its VALUE
    // is a service identifier rather than an enum case. Without this rule an upgrading install
    // would come back on the default connection method: the one setting most likely to make
    // the server unreachable.
    "proxy_service": LegacyRule { raw, batch in
      try batch.set(Settings.connectionMethod, to: connectionMethod(forLegacyProxyService: raw))
    },

    "auto_start_method": .choice(Settings.autoStartMethod, fallback: .none),
    "auth_mode": .choice(Settings.authMode, fallback: .password),
    "event_payload_codec": .choice(Settings.eventPayloadCodec, fallback: .legacyV1),

    "use_custom_certificate": .bool(Settings.useCustomCertificate),
    "enable_private_api": .bool(Settings.enablePrivateAPI),
    "enable_ft_private_api": .bool(Settings.enableFaceTimePrivateAPI),
    "auto_caffeinate": .bool(Settings.autoCaffeinate),
    "start_minimized": .bool(Settings.startMinimized),
    "hide_dock_icon": .bool(Settings.hideDockIcon),
    "dock_badge": .bool(Settings.dockBadge),
    "auto_lock_mac": .bool(Settings.autoLockMac),
    "open_findmy_on_startup": .bool(Settings.openFindMyOnStartup),
    "start_via_terminal": .bool(Settings.Legacy.startViaTerminal),
    "headless": .bool(Settings.Legacy.headless),
    "disable_gpu": .bool(Settings.Legacy.disableGPU),
    "check_for_updates": .bool(Settings.checkForUpdates),
    "auto_install_updates": .bool(Settings.autoInstallUpdates),
    "tutorial_is_done": .bool(Settings.Legacy.tutorialIsDone),
    "rate_limit_enabled": .bool(Settings.rateLimitEnabled),
    "trust_local_network": .bool(Settings.trustLocalNetwork),

    // Retired: force-disabled at startup and superseded by the sealed-v2 codec.
    "encrypt_coms": .writtenElsewhere,
    // Retired: the Electron UI painted its own chrome and needed telling to go pure black.
    // This app uses the system appearance, so the flag would control nothing.
    "use_oled_dark_mode": .writtenElsewhere,
  ]

  /// Legacy secret key -> namespaced destination.
  ///
  /// Moved into the Keychain first, and under the NEW name: under the old one the service
  /// would find nothing and report itself unconfigured while the value looked migrated.
  package static let secretDestinations: [String: String] = [
    "ngrok_key": ngrokAuthToken,
    "zrok_token": zrokAccountToken,
    "zrok_reserved_token": zrokReservedToken,
  ]

  /// Every row in the Electron `config.db` that holds a credential in the clear.
  ///
  /// Exposed as a list because callers outside this file may not name legacy keys: a test
  /// scans `Sources/` and fails on any other file that does, so that a legacy spelling
  /// cannot quietly become a second name for a live setting.
  package static var plaintextSecretKeys: Set<String> {
    Set(secretDestinations.keys).union(Settings.secretKeys)
  }

  /// The Electron `proxy_service` value -> the service that replaces it.
  package static func connectionMethod(forLegacyProxyService value: String) -> String {
    switch value.lowercased() {
    case "ngrok": "app.bluebubbles.proxy.ngrok"
    case "zrok": "app.bluebubbles.proxy.zrok"
    case "lan-url", "lan url", "lanurl": "app.bluebubbles.proxy.lan"
    case "dynamic-dns", "dynamic dns", "dns": "app.bluebubbles.proxy.dynamic-dns"
    case "cloudflare": "app.bluebubbles.proxy.cloudflare"
    // Unknown values land on Cloudflare, which needs no account and no configuration:
    // the safest place for someone whose old choice no longer exists.
    default: "app.bluebubbles.proxy.cloudflare"
    }
  }
}
