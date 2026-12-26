//  SettingsScope
//  What one service is actually allowed to read and write.
//
//  The manifest declares; this enforces. Without it the declaration is documentation, and
//  documentation does not stop a plugin from reading the server password; it only records
//  that it was not supposed to.
//
//  Three rules, in order:
//
//    1. A service may always read and write its OWN namespace (`<id>.*`). No entitlement
//       needed; that is what owning a namespace means.
//    2. Anything outside it requires a matching `readSettings` / `writeSettings` entitlement,
//       naming the exact key. No wildcards ("read everything under ngrok_" is not a thing a
//       user can meaningfully consent to).
//    3. Secrets are never readable, entitlement or not. `ManifestValidator` refuses a manifest
//       that asks, and this refuses again at the point of access, because the two run at
//       different times and a manifest can be edited after it was validated.
//
//  Denial THROWS rather than returning nil. That is deliberate and load-bearing: a nil would
//  be indistinguishable from "unset", which is exactly the silent-inertness failure this
//  project keeps finding: a setting that reads as absent, so the code takes its default and
//  nobody learns the access was refused.
//
//  See `docs/agents/architecture.md` and `docs/EVENTS.md`.

import BBCore
import BBSettings
import Foundation

package enum SettingsAccessError: BBError, Equatable, CustomStringConvertible {
  case notEntitledToRead(service: ServiceIdentifier, key: String)
  case notEntitledToWrite(service: ServiceIdentifier, key: String)
  case secretsAreNeverReadable(service: ServiceIdentifier, key: String)
  /// A service wrote one of its own fields that its manifest does not declare.
  case undeclaredField(service: ServiceIdentifier, field: String)

  package var description: String {
    switch self {
    case .notEntitledToRead(let service, let key):
      "\(service) tried to read '\(key)' without declaring it. Add "
        + "it to the `readSettings` entitlement in its manifest."
    case .notEntitledToWrite(let service, let key):
      "\(service) tried to write '\(key)' without declaring it. Add "
        + "it to the `writeSettings` entitlement in its manifest."
    case .secretsAreNeverReadable(let service, let key):
      "\(service) tried to read the secret '\(key)'. Secrets are never handed to a "
        + "service; ask the host to perform the operation instead."
    case .undeclaredField(let service, let field):
      "\(service) tried to store '\(field)', which its manifest does not declare as a field. "
        + "Add it to the manifest's `fields`."
    }
  }
}

/// One service's view of the settings store.
package struct SettingsScope: Sendable {

  package let owner: ServiceIdentifier
  private let readable: Set<String>
  private let writable: Set<String>
  private let secretKeys: Set<String>

  /// The same checks for every service, built in or not.
  ///
  /// A service compiled into this binary can read `app.db` directly, so containing it would
  /// be theater: true as a SECURITY argument and beside the point. The entitlement list is
  /// what a person is shown, and a built-in reading a setting it never declared makes that
  /// list a description of a different program. Enforcing it for everyone is what keeps the
  /// list true; this was never a sandbox.
  package init(
    owner: ServiceIdentifier,
    entitlements: [Entitlement],
    secretKeys: Set<String>
  ) {
    self.owner = owner
    self.secretKeys = secretKeys

    var readable: Set<String> = []
    var writable: Set<String> = []
    for entitlement in entitlements {
      switch entitlement {
      case .readSettings(let keys): readable.formUnion(keys)
      case .writeSettings(let keys): writable.formUnion(keys)
      default: break
      }
    }
    // Writing implies reading. A service that may change a value but cannot read it back
    // can only ever clobber it, never adjust it.
    self.readable = readable.union(writable)
    self.writable = writable
  }

  package func ownsKey(_ key: String) -> Bool {
    key.hasPrefix(owner.settingsNamespace)
  }

  package func canRead(_ key: String) -> Bool {
    (try? checkRead(key)) != nil
  }

  package func canWrite(_ key: String) -> Bool {
    (try? checkWrite(key)) != nil
  }

  /// Throws unless this service may read `key`.
  package func checkRead(_ key: String) throws {
    if ownsKey(key) { return }

    // Checked before the entitlement, so a built-in cannot read a secret either. The
    // trust extended to built-ins is about the CORE CONFIGURATION, not about credentials:
    // a service that needs the password gets `.authenticateRequests`.
    if secretKeys.contains(key) {
      throw SettingsAccessError.secretsAreNeverReadable(service: owner, key: key)
    }
    if readable.contains(key) { return }
    throw SettingsAccessError.notEntitledToRead(service: owner, key: key)
  }

  /// Throws unless this service may write `key`.
  package func checkWrite(_ key: String) throws {
    if ownsKey(key) { return }
    if secretKeys.contains(key) {
      throw SettingsAccessError.notEntitledToWrite(service: owner, key: key)
    }
    if writable.contains(key) { return }
    throw SettingsAccessError.notEntitledToWrite(service: owner, key: key)
  }

}

extension Entitlement {
  /// Read these core settings, named by their declarations.
  ///
  /// How a built-in manifest spells the entitlement: a key that no `Setting` declares cannot
  /// be written here. The storage key is still what the entitlement holds and what the
  /// permissions list shows; see `userFacingDescription`.
  package static func readSettings(_ settings: [any DeclaredSetting]) -> Entitlement {
    .readSettings(keys: Set(settings.map(\.key)))
  }

  /// Write these core settings, named by their declarations.
  package static func writeSettings(_ settings: [any DeclaredSetting]) -> Entitlement {
    .writeSettings(keys: Set(settings.map(\.key)))
  }
}

extension SettingsAccessError {
  package var code: String {
    switch self {
    case .notEntitledToRead: "settings.not_entitled_to_read"
    case .notEntitledToWrite: "settings.not_entitled_to_write"
    case .secretsAreNeverReadable: "settings.secret_not_readable"
    case .undeclaredField: "settings.undeclared_field"
    }
  }

  package var domain: Subsystem { .services }

  package var title: String { "A service asked for a setting it may not touch" }

  package var body: String { description }
}
