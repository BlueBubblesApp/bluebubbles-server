//  ServerAddressPublisher
//  Where a connection method says where this server can now be reached.
//
//  The address is two things at once, and they have different owners. It is a SETTING,
//  `server_address`, which Firebase, the app, `server/info` and the TLS certificate read; and
//  it is an EVENT, `new-server`, which tells connected clients and Firebase that it moved.
//  This is the one place both happen: the address is stored through the publishing method's
//  own scope, and announced here if the stored value moved.
//
//  Not derived from the change stream. An announcement made by whatever happened to watch
//  `server_address` would send runtime state through the persisted store and the service
//  router to reach the one consumer that cares, and would hold only for as long as nothing
//  upstream coalesced or deferred the change. Here the rule is the same (only an address
//  that MOVED is announced) and nothing is routed: the write returns what moved, and that is
//  the decision.
//
//  The announcement is handed to `ServerLifecycle.announce(serverAddress:)`, which returns
//  at once; the durable half waits on Firebase, and the caller here is a tunnel coming up.
//
//  See `.claude/docs/architecture.md`.

import BBServiceKit
import BBSettings
import Foundation
import Logging

/// Stores a published address and announces it when it moved.
struct ServerAddressPublisher: Sendable {

  /// Read back after the write rather than taken from the caller, so what is announced is
  /// what every reader of the setting sees, an override included.
  let settings: SettingsStore
  /// The announcement, through `ServiceControl`. Before the server is wired there is no
  /// lifecycle to announce through: the address is still stored, and the early call is
  /// logged as an error.
  let announce: @Sendable (String) async -> Void
  let logger: Logger

  /// Stores `address` as the publishing service, and announces it if the stored value moved.
  ///
  /// - Parameter scoped: the publishing service's scope, which checks that its manifest
  ///   declares the write, records the write as that service's in the audit log, and tags
  ///   the change with it as the writer.
  /// - Returns: whether the address is stored. False is an outage with no symptom on this
  ///   side (the tunnel is up and nobody will be told where), so the caller raises it.
  func publish(_ address: String, through scoped: ScopedSettings) async -> Bool {
    let change: SettingsChange
    do {
      change = try await scoped.set(Settings.serverAddress, to: address)
    } catch {
      logger.error(
        "The server address could not be stored",
        metadata: ["error": .string(String(describing: error))])
      return false
    }
    // A republish of the address already stored: every reconnect does this, and telling
    // every client the server moved when it did not is the failure this rule prevents.
    guard change.contains(Settings.serverAddress.key) else { return true }
    await announce(await settings.get(Settings.serverAddress))
    return true
  }
}
