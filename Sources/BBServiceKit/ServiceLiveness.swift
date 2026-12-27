//  ServiceLiveness
//  The constants and the error behind the registry's liveness poll.
//
//  In their own non-generic type because `ServiceRegistry` is generic over its host, and Swift
//  does not allow static stored properties there. Keeping them together also puts the cost
//  budget in one readable place.

import BBCore
import Foundation

package enum ServiceLiveness {

  /// How often running services are asked whether their own work is still going.
  ///
  /// Chosen against what a tick COSTS rather than how fast anyone needs to know: one actor hop
  /// per running service reading a `Task?` for nil, with no syscall, file system, database,
  /// subprocess or allocation beyond the hop.
  ///
  /// That budget is why `Service.isAlive` exists separately from `health`:
  /// `WebhookDeliveryService.health` runs a database query, so polling `health` would put real
  /// work on a permanent timer. A minute is also the right order for what is detected: a dead
  /// pump means messages have stopped arriving, and ten seconds is not worth a sixfold cost.
  package static let interval: Duration = .seconds(60)

  /// How many times a service may be revived before the registry stops trying.
  ///
  /// A service that dies the moment it starts would otherwise be restarted for ever, once a
  /// minute — the crash loop `RestartPolicy` exists to bound, except that this path bypasses
  /// that policy entirely because it is not a `start()` that threw. Three is enough to ride
  /// out something transient and few enough that a genuinely broken service is abandoned
  /// within minutes rather than hammered for the life of the process.
  package static let maximumRevivals = 3
}

/// A service that stopped on its own and would not stay up.
package struct ServiceLivenessError: BBError, Equatable, CustomStringConvertible {
  package let id: ServiceIdentifier
  package let attempts: Int

  package init(id: ServiceIdentifier, attempts: Int) {
    self.id = id
    self.attempts = attempts
  }

  package var code: String { "service.not_staying_up" }
  package var domain: Subsystem { .services }
  package var title: String { "A part of the server keeps stopping" }
  package var description: String { body }

  package var body: String {
    "\(id.rawValue) stopped on its own and did not stay up after \(attempts) attempts to "
      + "restart it. Whatever it does is not happening. Restarting the server is worth trying; "
      + "if it recurs, the server log holds what it printed on the way out."
  }
}
