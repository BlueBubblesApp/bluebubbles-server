//  WebhookSigningKeyring
//  Where webhook signing secrets are kept: the Keychain, one item each, named by a reference
//  the `webhook` row holds.
//
//  **Not a column.** `app.db` is a plain file that any process running as this user can read,
//  and `SecretStore`'s threat model is exactly that process. A signing secret in the clear
//  there is the one thing an attacker needs to forge a delivery the receiver will trust.
//
//  **A random reference, not the row id.** SQLite reuses a deleted row's id, so an item named
//  after the id would attach a deleted webhook's secret to whatever is registered next if
//  the delete had failed to remove it. A reference is never reused, and a new secret always
//  gets a new one: the cache below is keyed by reference and therefore can never be stale.
//
//  **Cached, because delivery reads it per event.** `targets()` runs for every event the bus
//  routes to the webhook sink, a Keychain read costs a round trip to `securityd`, and on the
//  legacy keychain a read can raise an access panel. A secret is read once per process.

import BBCore
import BBEvents
import BBSettings
import Foundation

package final class WebhookSigningKeyring: Sendable {

  private let secrets: any SecretStore
  private let cache = Locked<[String: String]>([:])

  package init(secrets: any SecretStore) {
    self.secrets = secrets
  }

  /// The Keychain account an item is stored under.
  static func key(for reference: String) -> String {
    "webhook_signing_secret.\(reference)"
  }

  /// Stores a secret under a new reference and returns the reference.
  package func store(_ secret: String) throws -> String {
    let reference = UUID().uuidString.lowercased()
    try secrets.set(Self.key(for: reference), value: secret)
    cache.withLock { $0[reference] = secret }
    return reference
  }

  /// The secret a reference names, or nil when there is no such item.
  package func secret(for reference: String) throws -> String? {
    if let cached = cache.withLock({ $0[reference] }) { return cached }
    guard let secret = try secrets.get(Self.key(for: reference)) else { return nil }
    cache.withLock { $0[reference] = secret }
    return secret
  }

  /// Restores a secret under the reference an archive carried, so the restored row finds it.
  package func restore(_ secret: String, for reference: String) throws {
    try secrets.set(Self.key(for: reference), value: secret)
    cache.withLock { $0[reference] = secret }
  }

  /// Removes an item. A missing one is not an error: the outcome asked for is "not there".
  package func remove(_ reference: String) throws {
    cache.withLock { $0[reference] = nil }
    try secrets.delete(Self.key(for: reference))
  }

  /// How a target with this reference signs: what `WebhookTarget.signing` carries.
  ///
  /// Never throws: a failure becomes `unavailable`, which fails that one webhook's
  /// deliveries with the reason rather than the whole sink's.
  package func signing(for reference: String?) -> WebhookSigning {
    guard let reference else { return .unsigned }
    do {
      guard let secret = try secret(for: reference) else {
        return .unavailable("Signing secret is missing from the Keychain")
      }
      return .secret(secret)
    } catch {
      return .unavailable("Signing secret could not be read from the Keychain")
    }
  }
}
