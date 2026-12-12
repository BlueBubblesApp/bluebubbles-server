//  AnySetting
//  A type-erased setting, so the UI can enumerate what it must render.
//
//  `Setting<Value>` is generic, which is right for the call sites: `settings.get(Settings.port)`
//  returns an Int with no cast. But a generated settings screen has to walk a heterogeneous
//  list, and a generic type cannot go in an array.
//
//  This is what makes "declared once in BBSettings, rendered generically" true rather than
//  aspirational. Without it the SwiftUI screen would hand-list every setting, which is the
//  ~35 near-identical Electron field components again with different syntax, and the same
//  failure mode, where adding a setting means remembering to add a row.
//
//  See `.claude/docs/architecture.md`.

import Foundation

/// A setting's value, in the shapes the controls actually produce.
///
/// `Date` is absent because every Date setting is internal bookkeeping (`last_fcm_restart`
/// and the like) with no presentation and therefore no row to render. `Double` is here
/// because `start_delay` is user-facing and is one.
package enum SettingBox: Sendable, Equatable {
  case bool(Bool)
  case int(Int)
  case double(Double)
  case string(String)

  package var boolValue: Bool? { if case .bool(let value) = self { value } else { nil } }
  package var stringValue: String? { if case .string(let value) = self { value } else { nil } }

  /// Accepts either numeric case, so a control that edits a whole number works against a
  /// `Double` setting without the caller knowing which it is.
  package var intValue: Int? {
    switch self {
    case .int(let value): value
    case .double(let value): Int(value)
    default: nil
    }
  }

  package var doubleValue: Double? {
    switch self {
    case .double(let value): value
    case .int(let value): Double(value)
    default: nil
    }
  }
}

package struct AnySetting: Sendable, Identifiable {

  package let key: String
  package let presentation: SettingPresentation
  package let isSecret: Bool
  /// See `Setting.isConfidential`.
  package let isConfidential: Bool
  /// Exposed so "only the server password is entropy-gated" can be asserted structurally: a
  /// service-issued token (ngrok, zrok, ntfy) has a shape that is the service's to decide.
  package let hasValidator: Bool
  /// When a change takes effect. See `SettingApplication`.
  package let application: SettingApplication
  /// The declared default, boxed. A secret's default is still a declaration (empty, for every
  /// one), but a reader of it should say "secret" rather than print it.
  package let defaultValue: SettingBox
  /// The stored type tag: `bool`, `int`, `double`, `string`.
  package let typeTag: String
  package var id: String { key }

  /// Reads the current value through the store, preserving the layered resolution: a
  /// value overridden on the command line reads back as the override, so the UI shows what
  /// is actually in effect rather than what is persisted.
  package let read: @Sendable (SettingsStore) async -> SettingBox

  /// Writes, validating first. Throws exactly what `SettingsStore.set` throws, so a
  /// rejected value surfaces its reason rather than a generic failure.
  package let write: @Sendable (SettingsStore, SettingBox) async throws -> Void

  /// Throws what `write` would throw for `value` before it reaches the store: a value of
  /// the wrong kind, or one the declaration's own rules refuse. Writes nothing.
  ///
  /// For a caller that has to tell a refused VALUE from a store that could not keep an
  /// acceptable one. `write` throws both, and a validator may throw any error type
  /// (`PasswordPolicy.Rejection` is not a `SettingsError`), so the error alone cannot say
  /// which happened; asking this first can.
  package let check: @Sendable (SettingBox) throws -> Void

  /// Where the effective value came from, so the UI can say "set on the command line" for
  /// a row the user cannot usefully change.
  ///
  /// NOT for a secret: resolving one reads it, and a screen that renders secrets on demand
  /// must not. Use `presence` there, which answers the same question without the read.
  package let source: @Sendable (SettingsStore) async -> SettingSource

  /// What is known about a secret without reading it.
  ///
  /// `.absent` for a setting that is not one, which is not a claim about its value: no
  /// caller asks. A row reaches for this instead of `read` and `source` precisely because
  /// it is the pair of calls that would materialize the secret.
  package let presence: @Sendable (SettingsStore) async -> SecretPresence

  init<Value: SettingValue>(
    _ setting: Setting<Value>,
    box: @escaping @Sendable (Value) -> SettingBox,
    unbox: @escaping @Sendable (SettingBox) -> Value?
  ) {
    // Only settings that declared a presentation are renderable. A setting without one
    // is internal by construction.
    self.key = setting.key
    // Internal, so the section is never shown; Advanced is where a stray would land anyway.
    self.presentation =
      setting.presentation
      ?? SettingPresentation(
        label: setting.key, section: .advanced, control: .custom, isInternal: true
      )
    self.isSecret = setting.isSecret
    self.isConfidential = setting.isConfidential
    self.hasValidator = setting.validate != nil
    self.application = setting.application
    self.defaultValue = box(setting.defaultValue)
    self.typeTag = Value.typeTag

    self.read = { store in box(await store.get(setting)) }
    self.write = { store, value in
      guard let typed = unbox(value) else {
        throw SettingsError.typeMismatch(
          key: setting.key, expected: Value.typeTag, found: String(describing: value)
        )
      }
      try await store.set(setting, to: typed)
    }
    self.check = { value in
      guard let typed = unbox(value) else {
        throw SettingsError.typeMismatch(
          key: setting.key, expected: Value.typeTag, found: String(describing: value)
        )
      }
      try setting.validate?(typed)
    }
    self.source = { store in await store.resolve(setting).source }
    let isSecret = setting.isSecret
    let key = setting.key
    self.presence = { store in
      guard isSecret else { return .absent }
      return await store.presence(ofSecretKey: key)
    }
  }
}

extension Setting where Value == Bool {
  package var erased: AnySetting { AnySetting(self, box: SettingBox.bool, unbox: \.boolValue) }
}

extension Setting where Value == Int {
  package var erased: AnySetting { AnySetting(self, box: SettingBox.int, unbox: \.intValue) }
}

extension Setting where Value == Double {
  package var erased: AnySetting { AnySetting(self, box: SettingBox.double, unbox: \.doubleValue) }
}

extension Setting where Value == String {
  package var erased: AnySetting { AnySetting(self, box: SettingBox.string, unbox: \.stringValue) }
}

/// A setting whose value is an enum with a String raw value: `auth_mode`, the codec picker.
///
/// Boxed as its raw value so the picker deals in strings and the store still round-trips the
/// real type.
extension Setting where Value: RawRepresentable, Value.RawValue == String, Value: SettingValue {
  package var erased: AnySetting {
    AnySetting(
      self,
      box: { .string($0.rawValue) },
      unbox: { $0.stringValue.flatMap(Value.init(rawValue:)) }
    )
  }
}
