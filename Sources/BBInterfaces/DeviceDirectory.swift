//  DeviceDirectory
//  Registered push targets: registered by a client, read and pruned by the delivery path.
//
//  A thin layer over `DeviceRepository` whose job is the FAILURE policy. Every method the
//  delivery path calls logs and carries on rather than throwing: the notification loop
//  reacting to FCM's report of a dead token has nothing useful to do with an error. The one a
//  CLIENT calls, `register(name:identifier:)`, throws, because a phone told its registration
//  worked when it did not receives no notifications and never learns why. That split is why
//  this is a separate type rather than behavior added to the repository.
//
//  Not on `AppContext`: a dependency container holding a reference is one thing, and a
//  container that knows what to do when a delete fails is another.

import BBAppStore
import BBDiagnostics
import BBEvents
import BBPersistence
import BBPushKit
import Foundation
import Logging

/// The registered push tokens, with a "log and carry on" failure policy.
package struct DeviceDirectory: Sendable {

  private let repository: DeviceRepository
  private let logger: Logger

  package init(
    repository: DeviceRepository,
    logger: Logger = Logger(label: "bluebubbles.devices")
  ) {
    self.repository = repository
    self.logger = logger
  }

  /// Records a client's FCM token under the device name it gave, replacing an earlier
  /// registration of the same token. Throws: the client is waiting on the answer.
  ///
  /// `declaration` is what the request declared about the payloads it can read, or nil when
  /// it declared nothing, which leaves an earlier declaration in place.
  package func register(
    name: String, identifier: String, declaration: TargetCapabilities? = nil
  ) async throws {
    try await repository.register(
      name: name, identifier: identifier,
      codecs: declaration?.storedCodecList, publicKey: declaration?.publicKey)
  }

  /// Every registered push token, read fresh on each notification.
  ///
  /// An unreadable database gives back an empty list. The caller is a delivery loop with a
  /// message in hand and nothing useful to do about a failed read.
  package func tokens() async -> [String] {
    do {
      return try await repository.tokens()
    } catch {
      logger.warning(
        "Could not read registered devices",
        metadata: ["error": .string(String(describing: error))])
      return []
    }
  }

  /// Every registered device with what it declared, read fresh on each notification.
  ///
  /// An unreadable database gives back an empty list, for the reason `tokens()` does.
  package func pushTargets() async -> [PushTarget] {
    do {
      return try await repository.all().map {
        PushTarget(
          token: $0.identifier,
          capabilities: .stored(codecs: $0.supportedCodecs, publicKey: $0.publicKey))
      }
    } catch {
      logger.warning(
        "Could not read registered devices",
        metadata: ["error": .string(String(describing: error))])
      return []
    }
  }

  /// Removes devices FCM reported as unregistered.
  ///
  /// Immediate, rather than waiting for the 31-day sweep the reference relies on: every
  /// notification to a dead token in between is wasted work.
  package func prune(tokens: [String]) async {
    guard !tokens.isEmpty else { return }
    do {
      let removed = try await repository.prune(tokens: tokens)
      logger.info(
        "Pruned unregistered devices", metadata: ["count": .stringConvertible(removed)])
    } catch {
      logger.warning(
        "Could not prune unregistered devices",
        metadata: ["error": .string(String(describing: error))])
    }
  }

  /// Drops every registered device, after a Firebase project change.
  ///
  /// The tokens are scoped to the old project and would silently deliver nowhere, which is
  /// worse than having none: the count on screen would say push is reaching people.
  package func removeAll() async {
    do {
      try await repository.deleteAll()
      logger.info("Cleared registered devices after a Firebase project change")
    } catch {
      logger.warning(
        "Could not clear registered devices",
        metadata: ["error": .string(String(describing: error))])
    }
  }
}
