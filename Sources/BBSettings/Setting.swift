//  Setting
//  Typed setting descriptors: a key, a value type, a default, and how a change is applied.
//
//  See `docs/agents/database.md`; Typed, secure, reactive settings.

import BBCore
import Foundation

/// A value that can round-trip through the settings store with its type preserved.
///
/// The stored representation carries an explicit type tag, so nothing is ever inferred: no
/// `"1"`/`"0"` → Bool collision, and a `Date` reads back rather than being write-only.
package protocol SettingValue: Codable, Sendable, Equatable {
  static var typeTag: String { get }

  /// What an override refusal says this type expected, following "not " (for instance,
  /// `"a int"` or `"one of password, token, both"`).
  static var expectedDescription: String { get }

  /// The value a string from the command line or the config file means, or nil when it
  /// means nothing of this type.
  ///
  /// Those two layers carry no type tag, so each value type says for itself what it accepts
  /// (`"1"`, `"true"` and `"yes"` are all a Bool) rather than the store switching on
  /// `type == Bool.self` and knowing every conformer by name.
  static func parse(loose raw: String) -> Self?
}

extension SettingValue {
  package static var expectedDescription: String { "a \(typeTag)" }
}

extension Bool: SettingValue {
  package static var typeTag: String { "bool" }
  package static func parse(loose raw: String) -> Bool? { Bool(loose: raw) }
}
extension Int: SettingValue {
  package static var typeTag: String { "int" }
  package static func parse(loose raw: String) -> Int? { Int(raw) }
}
extension Double: SettingValue {
  package static var typeTag: String { "double" }
  package static func parse(loose raw: String) -> Double? { Double(raw) }
}
extension String: SettingValue {
  package static var typeTag: String { "string" }
  package static func parse(loose raw: String) -> String? { raw }
}
extension Date: SettingValue {
  package static var typeTag: String { "date" }
  /// ISO 8601, the one spelling that survives a config file being copied between Macs.
  package static func parse(loose raw: String) -> Date? { ISO8601DateFormatter().date(from: raw) }
}

/// Enum-backed settings (`auth_mode`, the codec picker) parse from their raw value.
extension SettingValue where Self: RawRepresentable, RawValue == String {
  package static func parse(loose raw: String) -> Self? { Self(rawValue: raw) }
}

/// Enum-backed settings with a finite list of cases name their accepted values on refusal,
/// rather than reporting `"not a string"` for a valid string that is not one of the choices.
extension SettingValue where Self: RawRepresentable & CaseIterable, RawValue == String {
  package static var expectedDescription: String {
    "one of \(allCases.map(\.rawValue).joined(separator: ", "))"
  }
}

/// How a setting should be presented, declared alongside the setting itself, so the settings
/// screen is generated from the registry with one row view.
package struct SettingPresentation: Sendable {
  package struct Option: Sendable, Equatable {
    package let value: String
    package let label: String
    package init(value: String, label: String) {
      self.value = value
      self.label = label
    }
  }

  package enum Control: Sendable {
    case toggle
    case textField
    case secureField
    case number(range: ClosedRange<Int>?)
    case picker(options: [Option])
    /// A filesystem path, typed or chosen from a panel. `fileExtensions`, when not empty, is
    /// what the panel offers: only files with one of them, and no folders. The panel is a
    /// convenience, not the rule; a setting that must name a kind of file also refuses any
    /// other in `validate`, which binds every write path.
    case path(fileExtensions: [String] = [])
    /// Shown but not editable: a value this server DERIVES and the user reads.
    ///
    /// Distinct from `isInternal`, which hides a setting entirely. `server_address` has to
    /// be visible (it is the thing a user copies into a client) and must not be typed into:
    /// it is written by whichever connection method is running, so an edit is overwritten
    /// on the next publish, and in the meantime every keystroke is announced to Firebase as
    /// the server's new address.
    case readOnly
    /// Rendered by a bespoke view; not auto-generated.
    case custom
  }

  package let label: String
  package let help: String?
  package let section: SettingSection
  package let control: Control
  /// Hidden from the GENERATED settings page: either bookkeeping nobody should edit
  /// (`last_fcm_restart`, the helper dylib paths), or drawn by a BESPOKE screen
  /// (`bind_address` and `use_custom_certificate`, behind Configure HTTP Settings) with the
  /// same `SettingRow` the generated page uses, so each setting has one description.
  ///
  /// The failure this invites is a setting marked internal and drawn by nothing: the screen
  /// that draws one declares its list off the view so a test can hold the two together.
  package let isInternal: Bool

  /// Whether the UI should offer to generate a value.
  ///
  /// Opt-in, because "secret" does not imply "ours to invent". The server password is a
  /// shared secret this app defines, so generating a strong one is the best thing a user
  /// can do with the field. An ntfy access token is issued by ntfy: a generated one would
  /// be a valid-looking string that authenticates nothing.
  package let canGenerate: Bool

  /// The storage key of the Bool setting this one does nothing without. The generated page
  /// grays the row out and names the switch to turn on, so no screen has to know a group by
  /// name.
  ///
  /// **Presentation only.** It does NOT gate reads or writes: a setting whose parent is off is
  /// read by a service that never starts, and refusing a write would break `--set` on a
  /// config assembled before its switch. What it fixes is a row that looks live and is not.
  ///
  /// Must name a renderable `Setting<Bool>`. **Chains are allowed and cycles are not**:
  /// `Settings.requirementChain` walks a chain whole and nearest-first, and the row names the
  /// OUTERMOST switch that is off, because the ones under it are grayed out too.
  /// `SettingDependencyTests` fails the build on a parent that is missing, is not a switch,
  /// is unreachable, or closes a cycle.
  package let requires: String?

  package init(
    label: String,
    help: String? = nil,
    section: SettingSection,
    control: Control,
    isInternal: Bool = false,
    canGenerate: Bool = false,
    requires: String? = nil
  ) {
    self.label = label
    self.help = help
    self.section = section
    self.control = control
    self.isInternal = isInternal
    self.canGenerate = canGenerate
    self.requires = requires
  }
}

/// When a change to a setting takes effect.
///
/// Declared on the setting rather than listed by the propagation layer, so the list of
/// "restart to apply" keys is derived from the declarations and cannot drift from them.
package enum SettingApplication: Sendable, Equatable {
  /// Read live, or by a service that restarts itself when the value changes.
  case live
  /// Read once while the server is assembled: it decides which routes mount, which codec
  /// the socket negotiates, how chat.db is opened. A change needs a full restart, and the
  /// propagation layer says so rather than pretending to apply it.
  case composition
}

/// Any `Setting`, whatever its value type, for a list that NAMES settings rather than reading
/// them: a service manifest's `readSettings` and `writeSettings`.
///
/// Not `AnySetting`, which is the renderable erasure and needs a presentation that most of the
/// keys a service writes do not have. Naming the declaration rather than its key string means
/// a permissions list cannot name a key nothing declares.
package protocol DeclaredSetting: Sendable {
  var key: String { get }
}

extension Setting: DeclaredSetting {}

/// A single setting, declared once.
///
/// `key` is the STORAGE name and must not change. Renaming one orphans the row a user's
/// value is already in, so their setting silently reverts to its default; it also breaks the
/// name in their config file and in `--set`, and breaks the mapping `LegacyConfigMigration`
/// uses to read the Electron server's `config.db`.
///
/// It is not a wire name. Nothing serves the settings map to a client: the socket
/// `get-server-config` command these keys were named for has no dispatch path here, by
/// design. Renaming one is still a breaking change; the breakage is local rather than remote.
package struct Setting<Value: SettingValue>: Sendable {
  package let key: String
  package let defaultValue: Value

  /// Secrets live in the Keychain with an access control bound to the app's code
  /// signature; the database row holds only a reference. Anything true here is also
  /// automatically wrapped as `DiagnosticValue.secret` wherever it appears in diagnostics.
  package let isSecret: Bool

  /// Not a secret, but a value that must not leave this Mac: one that says how to reach this
  /// server (its public address, the ntfy topic anyone can subscribe to), or one that names
  /// who this server belongs to (the entitlement token's subject). It is stored and shown like
  /// any other setting; what changes is that a record built to be shipped elsewhere, an audit
  /// record and so its CSV and syslog copies, says that it changed and withholds the value.
  /// `Settings.confidentialKeys` is derived from it.
  package let isConfidential: Bool

  /// What a written value must satisfy. A `.number(range:)` control CONTRIBUTES its range
  /// here, so a bound the UI shows is a bound the server enforces. The override layers check
  /// the range only; see `rangeViolation`.
  package let validate: (@Sendable (Value) throws -> Void)?
  package let presentation: SettingPresentation?
  package let application: SettingApplication

  package init(
    _ key: String,
    default defaultValue: Value,
    isSecret: Bool = false,
    isConfidential: Bool = false,
    application: SettingApplication = .live,
    validate: (@Sendable (Value) throws -> Void)? = nil,
    presentation: SettingPresentation? = nil
  ) {
    // A secret is a String, and nothing else can be one: `SettingsBatch.set` hands the
    // Keychain `value as? String`, which for any other type is nil, and the secret would be
    // stored as the EMPTY STRING. A precondition, so it fires once, at launch, on the line
    // that made the mistake.
    precondition(
      !isSecret || Value.self == String.self,
      "\(key) is marked isSecret but its value is \(Value.self); only a String can be a secret"
    )
    self.key = key
    self.defaultValue = defaultValue
    self.isSecret = isSecret
    self.isConfidential = isConfidential
    self.application = application
    self.presentation = presentation
    // The declared validator first, because it can say something more specific than the
    // range ("minimum is 30 seconds" rather than "must be 30000-600000").
    if case .number(let range?)? = presentation?.control {
      self.validate = { value in
        try validate?(value)
        if let reason = Self.rangeViolation(value, in: range) {
          throw SettingsError.validationFailed(key: key, reason: reason)
        }
      }
    } else {
      self.validate = validate
    }
  }

  /// Why `value` is outside the range this setting's number control shows, or nil.
  ///
  /// The DOMAIN check, separate from `validate` because it is the one that also binds the
  /// override layers. A declared validator can be a set-time POLICY instead, and must not:
  /// the password's entropy rule exists only for a password being chosen, and applying it to
  /// a config file would lock out every client of a server whose legacy password is weak.
  package func rangeViolation(_ value: Value) -> String? {
    guard case .number(let range?)? = presentation?.control else { return nil }
    return Self.rangeViolation(value, in: range)
  }

  private static func rangeViolation(_ value: Value, in range: ClosedRange<Int>) -> String? {
    let number: Double? = (value as? Int).map(Double.init) ?? (value as? Double)
    guard let number else { return nil }
    guard number >= Double(range.lowerBound), number <= Double(range.upperBound) else {
      return "must be \(range.lowerBound)-\(range.upperBound)"
    }
    return nil
  }
}

/// Where a resolved value came from. Layers resolve in ascending order, so a CLI argument
/// beats the YAML file, which beats the persisted store, which beats the declared default.
///
/// A CLI value is never written into the database; it wins for this process and is gone
/// with it.
package enum SettingSource: Int, Sendable, Comparable, CaseIterable {
  case declaredDefault = 0
  case persistedStore = 1
  case configFile = 2
  case commandLine = 3

  package static func < (lhs: SettingSource, rhs: SettingSource) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// What is known about a secret without reading it.
///
/// Three cases rather than a `Bool`, for the reason `SecretRead` has three:
/// "the Keychain refused" is not "nothing is stored". A settings row that conflated them
/// would offer to generate a replacement for a password that is sitting in the Keychain
/// perfectly intact, and generating is the one irreversible thing on that screen.
package enum SecretPresence: Sendable, Equatable {
  case absent
  /// A value is stored, and this is the layer it comes from.
  case stored(SettingSource)
  /// The Keychain would not say. An alert has already been raised.
  case unreadable

  /// Where the value comes from, for a row deciding whether it may be edited here.
  /// `nil` when there is nothing to edit or nothing is known.
  package var source: SettingSource? {
    if case .stored(let source) = self { return source }
    return nil
  }
}

package enum SettingsError: BBError {
  case validationFailed(key: String, reason: String)
  case keychainUnavailable(key: String, status: Int32)
  case typeMismatch(key: String, expected: String, found: String)
  /// A key a `Setting` declares, written through the string-keyed door that exists for a
  /// manifest's own keys. Refused, because that door skips the declaration's validator.
  case declaredKey(key: String)

  package var code: String {
    switch self {
    case .validationFailed: "settings.validation_failed"
    case .keychainUnavailable: "settings.keychain_unavailable"
    case .typeMismatch: "settings.type_mismatch"
    case .declaredKey: "settings.declared_key"
    }
  }

  package var domain: Subsystem { .settings }

  package var title: String {
    switch self {
    case .validationFailed: "Invalid setting value"
    case .keychainUnavailable: "Could not reach the Keychain"
    case .typeMismatch: "Stored setting has the wrong type"
    case .declaredKey: "Setting written the wrong way"
    }
  }

  package var body: String {
    switch self {
    case .validationFailed(let key, let reason):
      // The reason leads, because it is the part that tells someone what to do. The key is
      // the raw storage name (`socket_port`), so it is only worth showing when the message
      // has to identify WHICH setting, and at a row that already carries its own label,
      // it does not.
      "\(reason.prefix(1).uppercased())\(reason.dropFirst()) (\(key))"
    case .keychainUnavailable(let key, _):
      "\(key) is stored in the Keychain, which could not be read. "
        + "Secrets such as your server password may be unavailable until this is resolved."
    case .typeMismatch(let key, let expected, let found):
      "\(key) was stored as \(found) but is declared as \(expected). The default will be used."
    case .declaredKey(let key):
      "\(key) is a declared setting and was written without its declaration, so it was not "
        + "stored."
    }
  }

  package var context: [String: DiagnosticValue] {
    switch self {
    case .validationFailed(let key, let reason):
      ["key": .string(key), "reason": .string(reason)]
    case .keychainUnavailable(let key, let status):
      ["key": .string(key), "os_status": .int(Int(status))]
    case .typeMismatch(let key, let expected, let found):
      ["key": .string(key), "expected": .string(expected), "found": .string(found)]
    case .declaredKey(let key):
      ["key": .string(key)]
    }
  }
}
