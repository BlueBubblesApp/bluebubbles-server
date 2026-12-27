//  SettingsResolver
//  Which layer a setting's value comes from, decided without touching any store.
//
//  The precedence is the command line, then the config file, then what is stored, then the
//  declared default, and every read shares it. It is a value here, apart from the actor that
//  does the I/O, so each case can be tested on its own. Folded into the store, the only way to
//  exercise "an override the setting refuses falls through to the next layer" or "a stored row
//  of the wrong type gives the default" was through a database and a Keychain fake, and the
//  cases nobody stood those up for were the ones nobody tested.
//
//  Pure. It is handed what the persisted layer holds and a way to read a secret, which it
//  calls only when no override wins, because a Keychain read can raise a system access panel
//  and an overridden secret must not cost one. It returns the value together with what it
//  saw on the way (an override refused, a stored row passed over); saying those once, in the
//  log, is the store's job, because only the store remembers what it has already said.

import Foundation

package struct ResolvedSetting<Value: SettingValue>: Sendable {
  package let value: Value
  package let source: SettingSource
}

/// The three distinct outcomes of reading a secret.
///
/// `try? secrets.get(key)` would collapse the last two: a locked Keychain would read as one
/// holding nothing, the password would resolve to "", and every client would be turned away
/// with an error naming a subsystem that is working perfectly.
enum SecretRead: Equatable {
  case value(String)
  /// No such item. A password that has genuinely never been set.
  case absent
  /// The Keychain refused. The value may well exist; we cannot see it.
  case unreadable
}

struct SettingsResolver: Sendable {

  /// The two layers above the persisted store. Read-only: nothing resolved from them is
  /// ever written back, so a `--set` value wins for this process and is gone with it.
  let commandLineValues: [String: String]
  let configFileValues: [String: String]

  /// Something seen while resolving that a person debugging the configuration should hear
  /// about. Never carries a value, which may be a credential.
  enum Observation: Equatable {
    /// An override that did not parse as the setting's type, or fell outside its range,
    /// and was passed over for the next layer.
    case refusedOverride(layer: SettingSource, reason: String)
    /// A stored row whose type tag is not the declared type. Recorded rather than coerced:
    /// coercion is the bug the type tag exists to remove.
    case storedTypeMismatch(found: String)
    /// A stored row of the right type whose value will not decode: damaged by hand or by a
    /// half-finished write.
    case storedUndecodable(error: String)
  }

  struct Resolution<Value: SettingValue> {
    let resolved: ResolvedSetting<Value>
    let observations: [Observation]
  }

  // MARK: - Overrides

  /// The raw override for `key` and the layer it came from, highest first; nil when neither
  /// layer names it. Taken as given: no type to check it against.
  func override(forKey key: String) -> (raw: String, source: SettingSource)? {
    for layer in overrideLayers {
      if let raw = layer.values[key] { return (raw, layer.source) }
    }
    return nil
  }

  /// The override layers, highest first.
  private var overrideLayers: [(source: SettingSource, values: [String: String])] {
    [(.commandLine, commandLineValues), (.configFile, configFileValues)]
  }

  /// Whether ANY layer holds a value for `key`: an override, or a stored row. False only for
  /// a key that has never been written and is not overridden, the state a one-time seed
  /// looks for.
  func hasValue(forKey key: String, stored: StoredValue?) -> Bool {
    override(forKey: key) != nil || stored != nil
  }

  // MARK: - Declared settings

  /// A declared setting's effective value.
  ///
  /// - Parameters:
  ///   - stored: the row the persisted layer holds for the key, if any.
  ///   - readSecret: reads the Keychain. Called only when no override wins, and only for a
  ///     secret or a row marked as one.
  func resolve<Value: SettingValue>(
    _ setting: Setting<Value>, stored: StoredValue?, readSecret: () -> SecretRead
  ) -> Resolution<Value> {
    var observations: [Observation] = []

    // Highest precedence first; a refused override falls through to the next layer.
    func resolved(_ value: Value, _ source: SettingSource) -> Resolution<Value> {
      Resolution(
        resolved: ResolvedSetting(value: value, source: source), observations: observations)
    }

    for layer in overrideLayers {
      guard let raw = layer.values[setting.key] else { continue }
      switch accepted(raw, for: setting) {
      case .success(let value): return resolved(value, layer.source)
      case .failure(let refusal):
        observations.append(.refusedOverride(layer: layer.source, reason: refusal.reason))
      }
    }

    // A declared secret is resolved from the Keychain WITHOUT requiring a marker row. The
    // legacy migration moves secrets straight into the Keychain and deliberately leaves the
    // database row out, so keying on the row would make a migrated install report that it
    // has no server password while authentication, which reads the Keychain directly, works
    // fine. The two views of the same value have to agree.
    if setting.isSecret {
      if case .value(let secret) = readSecret(), !secret.isEmpty, let value = secret as? Value {
        return resolved(value, .persistedStore)
      }
      // An unreadable secret still resolves to the default here, because a resolution has
      // nowhere to put "unknown"; the caller's read has recorded it as unreadable.
      return resolved(setting.defaultValue, .declaredDefault)
    }

    if let stored {
      if stored.isSecret {
        if case .value(let secret) = readSecret(), let value = secret as? Value {
          return resolved(value, .persistedStore)
        }
      } else if stored.typeTag == Value.typeTag {
        do {
          let value = try JSONDecoder().decode(Value.self, from: stored.json)
          return resolved(value, .persistedStore)
        } catch {
          observations.append(.storedUndecodable(error: String(describing: error)))
        }
      } else {
        observations.append(.storedTypeMismatch(found: stored.typeTag))
      }
    }
    return resolved(setting.defaultValue, .declaredDefault)
  }

  /// A declared secret's effective value, or nil when the Keychain could not be read.
  ///
  /// Differs from `resolve` in two ways a credential needs. An override is taken as given,
  /// with no range to check. And an unset secret is its declared default while an unreadable
  /// one is nil, because the authentication path rejects both but only one of them is the
  /// user's fault.
  func secret(_ setting: Setting<String>, readSecret: () -> SecretRead) -> String? {
    if let override = override(forKey: setting.key) { return override.raw }
    switch readSecret() {
    case .value(let value): return value
    case .absent: return setting.defaultValue
    case .unreadable: return nil
    }
  }

  // MARK: - Dynamic keys

  /// A dynamically-keyed value as a string, or nil when it has never been set.
  ///
  /// An override still wins, so a plugin's field can be overridden the way a core setting
  /// can. A row marked secret reads the Keychain; a row stored as another type still has a
  /// readable form (a toggle is "true"/"false" to a form, and nil would make a boolean field
  /// look unset the moment it was saved). With no row at all the Keychain is still asked,
  /// because that is the shape the legacy migration leaves a secret in.
  func string(forKey key: String, stored: StoredValue?, readSecret: () -> SecretRead) -> String? {
    if let override = override(forKey: key) { return override.raw }

    if let stored {
      if stored.isSecret {
        if case .value(let secret) = readSecret() { return secret }
        // Absent and unreadable both give back nil; the read has already recorded which.
        return nil
      }
      // Not decodable as a string: read on as raw text, the form a toggle has, below.
      if let value = try? JSONDecoder().decode(String.self, from: stored.json) {
        return value
      }
      return String(decoding: stored.json, as: UTF8.self)
        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    if case .value(let secret) = readSecret(), !secret.isEmpty { return secret }
    return nil
  }

  // MARK: - Override checking

  private struct Refusal: Error {
    let reason: String
  }

  /// An override value, if it parses and is inside the setting's declared range: the RANGE
  /// only, not the declared validators, which can be set-time policy; see
  /// `Setting.rangeViolation`. Loose decoding, because the string-shaped layers (YAML, CLI)
  /// have no type tags; the value type decides what it accepts, in `SettingValue.parse(loose:)`.
  private func accepted<Value: SettingValue>(
    _ raw: String, for setting: Setting<Value>
  ) -> Result<Value, Refusal> {
    guard let value = Value.parse(loose: raw) else {
      return .failure(Refusal(reason: "not \(Value.expectedDescription)"))
    }
    if let violation = setting.rangeViolation(value) { return .failure(Refusal(reason: violation)) }
    return .success(value)
  }
}
