//  ScopedSettings
//  A service's settings store, narrowed to what its manifest declares.
//
//  The manifest says what a service may touch; this is what makes saying it matter. Handed to
//  a service at construction, it answers reads and writes that are permitted and THROWS on the
//  ones that are not, never returning nil, because a nil is indistinguishable from "unset"
//  and would put the caller straight back into the silent-inertness failure this whole model
//  exists to end.
//
//  **Every service is checked, built-in or not.** There is no trusted tier. A built-in that
//  reads a setting it never declared makes its permissions list a description of a different
//  program, and that list is the only thing a person has to go on when deciding whether to
//  trust a service at all.
//
//  Two honest limits, stated here rather than discovered later:
//
//    - **A secret is never readable, by anyone.** `checkRead` refuses it before it considers
//      entitlements at all, and `ManifestValidator` refuses a manifest that names one. A
//      service that needs a credential checked asks the host to check it.
//    - **This is a declaration that is checked, not a sandbox.** In-process code can open
//      `app.db` directly, so for the services compiled into this binary the enforcement
//      keeps the manifest HONEST rather than containing it. It would be a real boundary only
//      for an out-of-process service, where the host answers each request over RPC and can
//      decline, and nothing loads one: every manifest is a built-in.
//
//  Here in BBServiceKit, beside the manifest and the validator it enforces, because this is
//  the enforcement point of the service model rather than a piece of built-in data. BBServiceKit
//  links BBSettings already (`ConfigurableService.apply(_:)` takes a `SettingsChange`), and in
//  BBBuiltIns, the built-in services as data, the check that makes a manifest mean anything
//  would sit in the module it polices.
//
//  See `docs/agents/architecture.md` and `docs/EVENTS.md`.

import BBCore
import BBSettings
import Foundation
import Logging

package struct ScopedSettings: Sendable {

  /// What an access the manifest does not cover does, where the caller has no error channel.
  ///
  /// A read with no channel (`valueOrDefault`, `own`) cannot throw, and the refusal is a
  /// MANIFEST BUG rather than an outcome to handle: the service reads something it never
  /// declared, or a handle from a field set its manifest was not built from. `.trap` stops a debug build and the
  /// test suite at the read, where the bug is cheap; a release build compiles the assertion
  /// out and keeps the logged, safe answer. `.report` is that release behavior on purpose,
  /// for the one test that asserts what a release build does.
  package enum UndeclaredAccess: Sendable {
    case trap
    case report
  }

  private let store: SettingsStore
  private let scope: SettingsScope
  private let manifest: ServiceManifest
  /// Carried rather than passed per call: a refusal is reported against the SERVICE, and
  /// the scope is the only thing that knows which one without being told.
  private let logger: Logger
  private let undeclaredAccess: UndeclaredAccess
  /// Every write through this scope is tagged with it, so the registry does not hand the
  /// change back to the service that made it. See `SettingsChange.writers`.
  private var writer: SettingsWriter { SettingsWriter(manifest.id.rawValue) }

  package init(
    store: SettingsStore,
    manifest: ServiceManifest,
    secretKeys: Set<String>,
    logger: Logger = Logger(label: "bluebubbles.settings.scope"),
    undeclaredAccess: UndeclaredAccess = .trap
  ) {
    self.store = store
    self.manifest = manifest
    self.logger = logger
    self.undeclaredAccess = undeclaredAccess
    self.scope = SettingsScope(
      owner: manifest.id,
      entitlements: manifest.entitlements,
      secretKeys: secretKeys
    )
  }

  // MARK: - This service's own fields

  /// One of this service's own fields, named by its handle (`\ZrokFields.accountToken`) and
  /// read as the handle's type. No entitlement needed, and none possible to forget:
  /// ownership is the key's prefix, so a service cannot reach another's field here even by
  /// naming it.
  ///
  /// A field its field set does not declare does not compile. What the compiler cannot see,
  /// which set THIS scope's manifest was built from and whether the form kept every handle,
  /// is checked here (the second also by `ManifestValidator` at launch). A read that fails
  /// answers an unset value, traps in debug and tests, and logs at error level in release
  /// (see `UndeclaredAccess`), since it makes a configured service look unconfigured.
  package func own<Fields: ServiceFields, Value>(
    _ field: KeyPath<Fields, ManifestField<Value>>
  ) async -> Value {
    let handle = Fields.handle(field)
    guard declares(handle, of: Fields.self) else {
      undeclared(
        "A service read a field its manifest does not declare; it reads as unset",
        ["field": .string(handle.key), "field_set": .string("\(Fields.self)")])
      return handle.decode("")
    }
    return handle.decode(await store.string(forKey: manifest.storageKey(for: handle.key)) ?? "")
  }

  /// Stores one of this service's own fields, AS this service: the change it announces names
  /// this service as the writer, so the registry does not route it back here. A value a
  /// service stores for itself (zrok's reserved token) is not an edit, and restarting on it
  /// would restart the tunnel that had just reserved it. The same field edited by a person
  /// carries no writer, and still restarts.
  ///
  /// Throws for a field the manifest does not declare: unlike a read, a write has an error
  /// channel, and a value stored under a key nothing declares is one nothing will read.
  package func setOwn<Fields: ServiceFields, Value>(
    _ value: Value, field: KeyPath<Fields, ManifestField<Value>>
  ) async throws {
    let handle = Fields.handle(field)
    guard declares(handle, of: Fields.self),
      let declared = manifest.fields.first(where: { $0.key == handle.key })
    else {
      throw SettingsAccessError.undeclaredField(service: manifest.id, field: handle.key)
    }
    try await actingAsService {
      try await store.set(
        handle.encode(value), forKey: manifest.storageKey(for: handle.key),
        isSecret: declared.isSecret, as: writer)
    }
  }

  /// Whether `handle` is one of this manifest's form fields, from the set it was built from.
  private func declares(_ handle: any AnyManifestField, of fields: any ServiceFields.Type) -> Bool {
    manifest.declaresFields(fields) && manifest.fields.contains { $0.key == handle.key }
  }

  /// A write through this scope is the SERVICE's doing, and the audit log is told so.
  ///
  /// Without this a service's own writes (a tunnel publishing its address, push recording
  /// the last restart it honored) would be attributed to whoever the task-local happened to name, which
  /// outside a request is the person at the window. See `AuditContext`.
  private func actingAsService<T>(_ body: () async throws -> T) async rethrows -> T {
    try await AuditContext.acting(as: .system(component: manifest.id.rawValue), body)
  }

  // MARK: - Someone else's settings

  /// A core setting this service declared an entitlement for. Throws when it did not, so a
  /// manifest bug is found at the first read rather than when a change seems to do nothing.
  package func get<Value: SettingValue>(_ setting: Setting<Value>) async throws -> Value {
    try scope.checkRead(setting.key)
    return await store.get(setting)
  }

  /// For a caller that cannot throw: a `health` getter, or a closure the framework hands
  /// no error channel.
  ///
  /// A refusal here is a MANIFEST BUG, and a refused read that quietly became a default would
  /// look like a setting nobody configured. So it traps in a debug build and in the tests, and
  /// in a release build yields the default and says so at error level (see `UndeclaredAccess`).
  package func valueOrDefault<Value: SettingValue>(_ setting: Setting<Value>) async -> Value {
    do {
      return try await get(setting)
    } catch {
      undeclared(
        "A service read a setting it never declared; using the default",
        [
          "setting": .string(setting.key),
          "default": .string(String(describing: setting.defaultValue)),
        ])
      return setting.defaultValue
    }
  }

  /// Writes a declared core setting, as this service; see `setOwn` for why the write names
  /// its writer.
  ///
  /// - Returns: what moved, which is nothing when the value was already stored.
  @discardableResult
  package func set<Value: SettingValue>(
    _ setting: Setting<Value>, to value: Value
  ) async throws -> SettingsChange {
    try scope.checkWrite(setting.key)
    return try await actingAsService {
      try await store.write(as: writer) { batch in try batch.set(setting, to: value) }
    }
  }

  /// The write counterpart to `valueOrDefault`, for a closure with no error channel.
  ///
  /// Reports rather than swallows, for the same reason: a refused write that returns
  /// quietly leaves the caller believing it persisted something.
  @discardableResult
  package func trySet<Value: SettingValue>(
    _ setting: Setting<Value>, to value: Value
  ) async -> Bool {
    do {
      try await set(setting, to: value)
      return true
    } catch let error as SettingsAccessError {
      logger.error(
        "A service wrote a setting it never declared; the value was not stored",
        metadata: [
          "service": .string(manifest.id.rawValue),
          "setting": .string(setting.key),
          "reason": .string(DiagnosticText.sentence(for: error)),
        ])
      return false
    } catch {
      logger.error(
        "A service could not store a setting",
        metadata: [
          "service": .string(manifest.id.rawValue),
          "setting": .string(setting.key),
          "error": .string(DiagnosticText.sentence(for: error)),
        ])
      return false
    }
  }

  /// Whether a read would be allowed, for a caller deciding what to offer rather than
  /// what to do.
  package func canRead(_ key: String) -> Bool { scope.canRead(key) }

  /// Reports an access the manifest does not cover, as `undeclaredAccess` says to.
  private func undeclared(_ message: Logger.Message, _ metadata: Logger.Metadata) {
    logger.error(
      message, metadata: metadata.merging(["service": .string(manifest.id.rawValue)]) { $1 })
    if undeclaredAccess == .trap {
      assertionFailure("\(manifest.id.rawValue): \(message) \(metadata)")
    }
  }
}
