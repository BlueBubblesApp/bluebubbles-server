//  SubscriptionPageModel
//  What the Subscription page reads, and its three actions, off the view.
//
//  Activate is a sequence with an order that matters: write the key, clear the field, exchange
//  it with the license service at once, then read the status again. The exchange is the point:
//  the service's timer would otherwise get to it up to a day later, and somebody who has just
//  pasted a key would watch the page go on saying "no subscription" with no way to tell whether
//  it worked. Check Now and Remove are the second and last steps of the same shape. That sat
//  on `SubscriptionSettings` as four `private func`s; `SubscriptionPageModelTests` drives it.
//
//  The status is the page's content, so it is a `ScreenModel`; the actions are an
//  `ActionRunner`, which runs them as the operator and holds what the license service said
//  when it was not a plain yes. Nothing on success: a page that announces every success trains
//  people to ignore it. What a refusal SAYS is `SubscriptionPolicy.message(for:)`.

import BBInterfaces
import BBLicenseRuntime
import Foundation
import Observation

@MainActor
@Observable
package final class SubscriptionPageModel {

  package struct Doors {
    /// What this server is entitled to; nil with no server.
    package let report: @MainActor () async -> SubscriptionReport?
    /// Stores the license key, as the operator. Throws when the write is refused.
    package let storeKey: @MainActor (String) async throws -> Void
    /// Exchanges the stored key now, as the operator; nil with no server.
    package let exchange: @MainActor () async -> RefreshOutcome?
    /// Removes the license from this Mac, as the operator.
    package let remove: @MainActor () async throws -> Void

    package init(
      report: @escaping @MainActor () async -> SubscriptionReport?,
      storeKey: @escaping @MainActor (String) async throws -> Void,
      exchange: @escaping @MainActor () async -> RefreshOutcome?,
      remove: @escaping @MainActor () async throws -> Void
    ) {
      self.report = report
      self.storeKey = storeKey
      self.exchange = exchange
      self.remove = remove
    }
  }

  private let doors: Doors

  package let screen: ScreenModel<SubscriptionReport>
  /// Every action's busy flag and what the license service said, run as the operator.
  package let runner = ActionRunner()
  /// What is being typed. Cleared the moment it is stored; the key never comes back.
  package var keyField = ""

  package init(doors: Doors) {
    self.doors = doors
    screen = ScreenModel { await doors.report() }
  }

  /// Whether Activate has anything to send.
  package var canActivate: Bool {
    !keyField.trimmingCharacters(in: .whitespaces).isEmpty && !runner.isRunning
  }

  /// Writes the key, then exchanges it immediately, then reads the status again.
  package func activate() async {
    let key = keyField.trimmingCharacters(in: .whitespaces)
    guard !key.isEmpty else { return }
    await runner.perform {
      // Never `try?`: a settings write that fails silently here leaves somebody believing
      // they have a subscription they have not got. A refusal is the runner's outcome, and
      // the key stays in the field to be corrected.
      try await doors.storeKey(key)
      keyField = ""
      return await exchange()
    }
    await screen.reload()
  }

  /// Exchanges the stored key, then reads the status again.
  package func check() async {
    await runner.perform { await exchange() }
    await screen.reload()
  }

  /// Removes the license, then reads the status again.
  package func remove() async {
    await runner.perform {
      try await doors.remove()
      return nil
    }
    await screen.reload()
  }

  /// Exchanges the stored key, and says what the license service answered when it is not
  /// a plain yes.
  private func exchange() async -> ActionOutcome? {
    let outcome = await doors.exchange()
    return outcome.flatMap(SubscriptionPolicy.message(for:)).map(ActionOutcome.failed)
  }
}
