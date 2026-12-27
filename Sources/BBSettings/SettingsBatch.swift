//  SettingsBatch
//  Writes accumulated so a batch is validated, applied and announced as one.
//
//  A batch is built inside `SettingsStore.write`'s closure and nothing is applied until it
//  returns, so every operation can be validated before ANY of them lands: validating inside
//  the apply loop instead would persist operations 1..n-1 and then throw on n, leaving the
//  store half-written, which is the failure batching exists to prevent.

import Foundation

package struct SettingsBatch {

  struct Operation {
    let key: String
    let typeTag: String
    let isSecret: Bool
    let encodedValue: Data
    let secretValue: String?
    let validate: () throws -> Void
  }

  private(set) var operations: [Operation] = []

  /// Runs every operation's validator, throwing the first refusal. Before anything is
  /// applied: see `SettingsStore.write`.
  func validateAll() throws {
    for operation in operations { try operation.validate() }
  }

  /// Writes a dynamically-keyed value: a service or plugin field from a manifest.
  ///
  /// No value validator, because a manifest field has none here to run: its constraints live
  /// in the `FieldKind` and `FieldValidation`, enforced by the form and the importer that
  /// produced the value. Anything stricter belongs in the service's own `start`, where it
  /// can report a reason. What IS checked is the key: a key a `Setting` declares is refused,
  /// because writing it here would skip that declaration's validator and type tag.
  package mutating func setDynamic(_ value: String, forKey key: String, isSecret: Bool) {
    operations.append(
      Operation(
        key: key,
        typeTag: String.typeTag,
        isSecret: isSecret,
        encodedValue: (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8),
        secretValue: isSecret ? value : nil,
        validate: {
          guard !Settings.declaredKeys.contains(key) else {
            throw SettingsError.declaredKey(key: key)
          }
        }
      )
    )
  }

  package mutating func set<Value: SettingValue>(_ setting: Setting<Value>, to value: Value) throws
  {
    let encoded = try JSONEncoder().encode(value)
    operations.append(
      Operation(
        key: setting.key,
        typeTag: Value.typeTag,
        isSecret: setting.isSecret,
        encodedValue: encoded,
        secretValue: setting.isSecret ? (value as? String) : nil,
        validate: { try setting.validate?(value) }
      )
    )
  }
}

extension SettingsBatch.Operation {

  /// The row this operation writes. Empty for a secret: the row records only THAT one
  /// exists, never its value.
  var row: StoredRow {
    StoredRow(
      key: key,
      value: StoredValue(
        json: isSecret ? Data() : encodedValue, typeTag: typeTag, isSecret: isSecret))
  }

  /// The Keychain write this operation makes, for a secret.
  var secretWrite: SecretSettings.Write? {
    isSecret ? SecretSettings.Write(key: key, value: secretValue ?? "") : nil
  }
}
