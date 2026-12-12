//  AccessControlModel
//  Who is blocked, exempt, or failing, followed for the life of the server.
//
//  The Security page re-read these after its own actions and never otherwise, so an
//  automatic block that lapsed while the page was open stayed listed with "expired" beside
//  it and an Unblock button that acted on nothing. The service streams every change,
//  including expiry, and this is the follow: the page and Home read `snapshot`.
//
//  It is also the app's one door for CHANGING access control: the Security page's buttons
//  and an alert's Unblock (`unblock(address:)`, so an accidental lockout is one click where
//  the problem was reported). Every change runs as the operator, by construction rather
//  than by each call site remembering, and the page's buttons disable on `isChanging`.
//  `OperatorAttributionPolicyTests` checks every writer.

import BBAuth
import BBCore
import Foundation
import Observation

@Observable
@MainActor
package final class AccessControlModel {

  /// The service's state. Nil when there is no server.
  package private(set) var snapshot: AccessControlSnapshot?

  package init() {}

  @ObservationIgnored private var service: AccessControlService?

  private let stream = OwnedTask()

  /// The Security page's changes: their busy flag, attributed to the operator.
  private let runner = ActionRunner()

  /// A change is in flight. Every button on the page disables on it, so a second click on
  /// "Unblock & Allow" cannot run its two steps again over a row that is already gone.
  package var isChanging: Bool { runner.isRunning }

  /// Follows the service: subscribes, then seeds, then applies every change.
  package func attach(_ service: AccessControlService) {
    self.service = service
    stream.run { @MainActor [weak self] in
      let changes = await service.changes()
      guard let model = self else { return }
      model.snapshot = await service.snapshot()
      for await snapshot in changes {
        guard let model = self else { return }
        model.snapshot = snapshot
      }
    }
  }

  /// Stops following and clears the snapshot, after the follow has made its last write.
  package func detach() async {
    await stream.stop()
    service = nil
    snapshot = nil
  }

  /// Lifts a rate-limit block, for an alert's `.unblock` action. Does nothing with no server.
  package func unblock(address: String) async {
    guard let service else { return }
    await asOperator { await service.unblock(address: address) }
  }

  // MARK: - The Security page's changes
  //
  // No re-read after any of them: the service publishes the new state before the call
  // returns, and the page reads `snapshot`. None of them throws, because access control
  // answers "no" by returning a result rather than by failing. Each does nothing with no
  // server, where the page shows the stopped notice in place of the buttons.

  package func unblock(id: UUID) async {
    guard let service else { return }
    await runner.perform {
      _ = await service.unblock(id: id)
      return nil
    }
  }

  /// Lifts a block and allowlists the address, for one whose address keeps tripping the
  /// counter and should stop being counted. One change, so the two steps run together.
  package func unblockAndAllow(_ client: BlockedClient) async {
    guard let service else { return }
    await runner.perform {
      _ = await service.unblock(id: client.id)
      _ = await service.allow(cidr: client.address, note: "Unblocked from the Security tab")
      return nil
    }
  }

  package func clearAllBlocks() async {
    guard let service else { return }
    await runner.perform {
      await service.clearAllBlocks()
      return nil
    }
  }

  package func allow(cidr: String, note: String?) async {
    guard let service else { return }
    await runner.perform {
      _ = await service.allow(cidr: cidr, note: note)
      return nil
    }
  }

  package func disallow(id: UUID) async {
    guard let service else { return }
    await runner.perform {
      _ = await service.disallow(id: id)
      return nil
    }
  }

  package func trustLocalNetwork(_ enabled: Bool) async {
    guard let service else { return }
    await runner.perform {
      await service.trustLocalNetwork(enabled)
      return nil
    }
  }
}
