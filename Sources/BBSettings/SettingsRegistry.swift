//  SettingsRegistry
//  Every setting, declared once with its type, default, secrecy and presentation.
//
//  Keys are UNCHANGED from the Electron server, and renaming one is a breaking change: it
//  orphans the row a user's value already lives in, and it breaks both the config-file name
//  and the mapping `LegacyConfigMigration` reads the Electron `config.db` with. They are not
//  wire names: nothing serves the settings map to a client. See `Setting.key`.
//
//  Two things declaring here buys:
//    - Every value has a declared type, so `start_delay` is a real Double. (The Electron
//      server stores it as the STRING "0.0" so its type inference does not read it as a
//      boolean; see `LegacyConfigMigration`.)
//    - Secrets are declared as such, so they route to the Keychain and are redacted in
//      diagnostics automatically rather than at each call site.
//
//  The declarations are by section: `SettingsRegistry+Connection.swift`,
//  `SettingsRegistry+PrivateAPI.swift`, `SettingsRegistry+Behavior.swift`,
//  `SettingsRegistry+UpdatesAndSetup.swift`, `SettingsRegistry+Legacy.swift`,
//  `SettingsRegistry+SwiftOnly.swift` and `SettingsRegistry+Subscription.swift`. This file
//  holds the small enums, the lists that make a setting exist, and the lookups over them.
//
//  See `docs/agents/database.md`.

import Foundation
import Logging

package enum AutoStartMethod: String, SettingValue, CaseIterable, Sendable {
  case none, unset
  case loginItem = "login-item"
  package static var typeTag: String { "string" }

  /// What a user should see. The raw values are storage, and two of them (`none` and
  /// `unset`) are the same answer to a person.
  package var label: String {
    switch self {
    case .none, .unset: "Don't start automatically"
    case .loginItem: "When I log in"
    }
  }

  /// `launch-agent` is the Electron server's per-user launch agent,
  /// `~/Library/LaunchAgents/com.bluebubbles.server.plist`, which that server writes and
  /// bootstraps. Nothing here removes that plist.
  ///
  /// It maps to `.loginItem` rather than to `.none`, which is a deliberate choice about
  /// INTENT. Someone holding this row asked for the server to start at login; the difference
  /// between the two options was supervision, which the launcher provides for the login
  /// item anyway. Defaulting them to "off" would answer a question they already answered.
  /// Registration still surfaces: macOS puts a new login item in `requiresApproval` and the
  /// service alerts, so this is not a silent enrollment.
  package static func parse(loose raw: String) -> AutoStartMethod? {
    if raw == "launch-agent" { return .loginItem }
    return AutoStartMethod(rawValue: raw)
  }

  /// The options a picker offers.
  ///
  /// `unset` is deliberately absent: it is a legacy sentinel meaning "never decided", and
  /// offering it would let someone choose a value that means nothing. Existing rows holding
  /// it still parse and read as off.
  package static var choices: [AutoStartMethod] { [.none, .loginItem] }
}

/// Authentication mode. `password` is the default and, per the compatibility contract, the
/// only active mechanism unless deliberately changed.
package enum AuthMode: String, SettingValue, CaseIterable, Sendable {
  case password, token, both
  package static var typeTag: String { "string" }

  /// What the picker shows. The raw values are storage.
  package var label: String {
    switch self {
    case .password: "Password"
    case .token: "Token"
    case .both: "Password or Token"
    }
  }
}

/// Event payload format. `legacyV1` is byte-identical to the v1 output.
package enum PayloadCodecID: String, SettingValue, CaseIterable, Sendable {
  case legacyV1 = "legacy-v1"
  case referenceV2 = "reference-v2"
  case sealedV2 = "sealed-v2"
  package static var typeTag: String { "string" }

  /// What the picker shows. The raw values are storage, and the wire name a client
  /// negotiates with.
  package var label: String {
    switch self {
    case .legacyV1: "Full Message"
    case .referenceV2: "Identifiers Only"
    case .sealedV2: "End-to-End Encrypted"
    }
  }
}

package enum Settings {

  /// Every setting, for migration and for the coverage checks.
  ///
  /// DERIVED from the declarations rather than listed a second time as strings: `renderable`
  /// is every setting with a presentation, `hidden` is the bookkeeping the UI never shows,
  /// and a key that is in neither list does not exist. Uniqueness is asserted by
  /// `SettingsStoreTests`.
  package static var allKeys: [String] { all.map(\.key) }

  /// `allKeys` as a set, for the string-keyed door in `SettingsStore` to refuse: a declared
  /// key is read and written through its declaration, never by spelling it.
  package static let declaredKeys: Set<String> = Set(all.map(\.key))

  package static let all: [AnySetting] = renderable + hidden

  /// Settings with no presentation: read by the server, never shown.
  ///
  /// Several exist only so `LegacyConfigMigration` can read the Electron server's row and
  /// so the key stays reserved; they are read by nothing else. See `Legacy` in
  /// `SettingsRegistry+Legacy.swift`.
  static let hidden: [AnySetting] =
    [
      licenseKey.erased,
      licenseToken.erased,
      licenseLastCheck.erased,
      licenseRevoked.erased,
      remoteRestartEnabled.erased,
      rateLimitBlockSeconds.erased,
      lastFcmRestart.erased,
      lastRunVersion.erased,
      legacyConfigImported.erased,
      migrationSettingsState.erased,
      migrationPushState.erased,
      migrationSavedRecordsState.erased,
      onboardingComplete.erased,
      onboardingSelections.erased,
      homeDetail.erased,
      migrationCertificatesState.erased,
      migrationPlaintextSecretsState.erased,
      tlsCertificateOrigin.erased,
      tlsCertificateExpiresAt.erased,
      disabledServices.erased,
    ] + Legacy.all

  /// Keys whose values must never appear in a log, an alert, or an exported diagnostic.
  ///
  /// DERIVED from `isSecret` rather than listed a second time. A literal set could miss a
  /// setting declared secret later, silently and in the worst direction: the value would go
  /// to the Keychain, but `SettingsScope` and the redaction both consult this set, so a
  /// service could read it and nothing would redact it.
  package static let secretKeys: Set<String> = Set(all.filter(\.isSecret).map(\.key))

  /// Keys whose values are withheld from anything built to leave this Mac. Derived from
  /// `isConfidential` for the reason `secretKeys` is derived from `isSecret`.
  package static let confidentialKeys: Set<String> = Set(all.filter(\.isConfidential).map(\.key))
}

// MARK: - The renderable list

extension Settings {

  /// Every setting the generated UI renders, in presentation order. Listed because Swift
  /// cannot enumerate a type's static members; the `SettingsRegistryTests` coverage check
  /// fails when a setting declares a presentation and is missing here.
  package static let renderable: [AnySetting] =
    [
      socketPort.erased,
      chatDatabaseReaders.erased,
      serverAddress.erased,
      password.erased,
      connectionMethod.erased,
      bindAddress.erased,
      useCustomCertificate.erased,
      corsAllowedOrigin.erased,
      enablePrivateAPI.erased,
      enableFaceTimePrivateAPI.erased,
      faceTimeIncomingHandoff.erased,
      faceTimeOutgoingCalls.erased,
      faceTimeIdleCameraOff.erased,
      faceTimeLinkTTLHours.erased,
      searchIndexEnabled.erased,
      // General › Features in this order: what most people set (starting at login, the
      // window and the Dock) above what only a Mac nobody sits at wants. A section draws its
      // rows in this list's order.
      autoStartMethod.erased,
      startMinimized.erased,
      hideDockIcon.erased,
      dockBadge.erased,
      autoCaffeinate.erased,
      autoLockMac.erased,
      startDelay.erased,
      dbPollInterval.erased,
      openFindMyOnStartup.erased,
      rootPathResponse.erased,
      landingPagePath.erased,
      checkForUpdates.erased,
      autoInstallUpdates.erased,
      autoInstallHour.erased,
      receiveBetaUpdates.erased,
      authMode.erased,
      eventPayloadCodec.erased,
      logLevel.erased,
      rateLimitEnabled.erased,
      rateLimitFailureThreshold.erased,
      trustLocalNetwork.erased,
      trustedProxies.erased,
      ntfyTopic.erased,
      ntfyServer.erased,
      ntfyToken.erased,
      ntfyEvents.erased,
      // Appended rather than listed one by one: `Features.all` is already the single
      // declaration, and transcribing it here is the mistake the coverage check exists to
      // catch. A new flag reaches the settings screen by being declared, and by nothing else.
    ] + Features.all.map(\.setting.erased)

  /// The stored `log_level` as a swift-log level.
  ///
  /// Here rather than at the call site because the picker's option values and the parse have
  /// to agree, and they are two lines apart when they live together.
  package static func logLevel(from raw: String) -> Logger.Level {
    Logger.Level(rawValue: raw.lowercased()) ?? .info
  }

  /// The label the settings screen uses for a key, or the key itself.
  ///
  /// For a sentence about a setting the person has JUST EDITED: the restart notice, which
  /// says "Local Port is saved, but the server reads it while starting up". They chose that
  /// value on a row with that heading a moment ago, so the heading is what they recognize.
  ///
  /// NOT for the permissions list: see `Entitlement.userFacingDescription` for why a list
  /// about capability wants the storage key instead.
  ///
  /// Falls back to the key rather than to nothing, so the restart notice has a test that
  /// every structural key resolves to something other than itself.
  package static func label(forKey key: String) -> String {
    renderable.first { $0.key == key }?.presentation.label ?? key
  }

  /// The declared setting a key names, or nil.
  ///
  /// Over `all` rather than `renderable`, so a caller resolving a `requires` key gets the
  /// same answer whether or not the parent happens to have a screen.
  package static func setting(forKey key: String) -> AnySetting? {
    all.first { $0.key == key }
  }

  /// The switches a setting hangs off, nearest first. A walk rather than a lookup because
  /// `auto_install_hour` depends on the automatic install, which depends on the daily check.
  ///
  /// Cycle-guarded even though `SettingDependencyTests` proves the declarations contain no
  /// cycle: a settings screen that hangs is a worse failure than a row that is wrong.
  package static func requirementChain(for setting: AnySetting) -> [AnySetting] {
    var chain: [AnySetting] = []
    var seen: Set<String> = [setting.key]
    var next = setting.presentation.requires
    while let key = next, !seen.contains(key), let parent = self.setting(forKey: key) {
      chain.append(parent)
      seen.insert(key)
      next = parent.presentation.requires
    }
    return chain
  }

  /// The switch to tell somebody to turn on, or nil when the setting is live.
  ///
  /// **The OUTERMOST one that is off, not the nearest**: with both update switches off, the
  /// nearest for the install hour is Install Updates Automatically, itself grayed out, so the
  /// row would name a control the person cannot click.
  ///
  /// - Parameter isOn: the current value of a switch, by storage key. A key the caller
  ///   could not read answers `true`, so an unreadable parent leaves the row usable rather
  ///   than locking it on a failed read.
  package static func blockingRequirement(
    for setting: AnySetting, isOn: (String) -> Bool
  ) -> AnySetting? {
    requirementChain(for: setting).last { !isOn($0.key) }
  }

  /// Renderable settings grouped into their sections, ready for a `Form`.
  package static var renderableSections: [(section: SettingSection, settings: [AnySetting])] {
    let visible = renderable.filter { !$0.presentation.isInternal }
    var order: [SettingSection] = []
    var grouped: [SettingSection: [AnySetting]] = [:]
    for setting in visible {
      let section = setting.presentation.section
      if grouped[section] == nil { order.append(section) }
      grouped[section, default: []].append(setting)
    }
    return order.map { ($0, grouped[$0] ?? []) }
  }
}
