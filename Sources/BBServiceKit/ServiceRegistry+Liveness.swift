//  ServiceRegistry+Liveness
//  The poll that finds a service which has stopped answering and revives it, within a limit.
//
//  Its own file so the revival rules are read together. The revival count is the service's
//  machine's (`ServiceMachine.revivals`), and the poll's task is declared in
//  `ServiceRegistry.swift`, because an extension cannot hold stored properties.

import BBCore
import BBSettings
import Foundation
import Logging

extension ServiceRegistry {

  // MARK: - Liveness

  /// Starts the liveness poll. Idempotent; called by `startAll`.
  ///
  /// The same tick asks for a health sweep (`requestHealthPublication`), the safety net under
  /// `noteHealthChanged()` for a service whose health moved without a report. Nothing
  /// downstream churns on it, because an unchanged snapshot is not published.
  func startLivenessPolling() {
    livenessTask.runPeriodically(
      every: ServiceLiveness.interval, after: ServiceLiveness.interval
    ) { [weak self] in
      await self?.checkLiveness()
      await self?.requestHealthPublication()
    }
  }

  func stopLivenessPolling() {
    livenessTask.cancel()
  }

  /// Asks every running service whether its own work is still going, and revives what is not.
  ///
  /// **`isAlive`, never `health`.** `SocketService.health` is `.degraded` whenever no client is
  /// connected and a connection method's is `.failed` while its tunnel reconnects on its own;
  /// both are ordinary states, and a supervisor acting on them would restart a working server
  /// all day. `health` is display only. `isAlive` answers the one question a supervisor can
  /// act on.
  func checkLiveness() async {
    for id in startOrder {
      // Only a service that is up. One part-way through a start or a stop is legitimately
      // between states, and one whose restart policy has it holds a stopped instance that
      // answers `isAlive == false`: reviving it there would cancel the supervisor and begin the
      // policy again from its second attempt, so the policy would bound nothing.
      guard let slot = slots[id], case .running(let instance) = slot.machine.phase else {
        continue
      }
      // Nor while its lane holds an operation somebody issued, which would race the revival,
      // or while a supervisor that brought it up is still returning.
      guard slot.lane.isIdle, !slot.supervisor.isRunning else { continue }
      guard await instance.isAlive == false else { continue }
      // Counted, and bounded, by the machine, which also refuses an instance a stop replaced
      // while `isAlive` was being read. Once the budget is spent, a later death emits a
      // one-shot `.livenessExhausted` effect so a service whose `start()` succeeded before
      // its work died still alerts.
      let effects = feed(id, .foundDead(instance))
      if effects.contains(.livenessExhausted) {
        await onAlert(id, ServiceLivenessError(id: id, attempts: ServiceLiveness.maximumRevivals))
        continue
      }
      guard effects.contains(.revive) else { continue }
      let count = slots[id]?.machine.revivals ?? 0

      logger.warning(
        "Service stopped on its own; restarting it",
        metadata: [
          "service": .string(id.rawValue),
          "attempt": .stringConvertible(count),
        ])
      await revive(id)

      // Told only when the budget is spent, so a service that dies once and comes back does
      // not put a notice in front of anyone. One that will not stay up is worth interrupting
      // for: its feature is gone until somebody acts.
      if slots[id]?.machine.revivals == ServiceLiveness.maximumRevivals,
        await slots[id]?.machine.instance?.isAlive != true
      {
        feed(id, .livenessAlertRaised)
        await onAlert(id, ServiceLivenessError(id: id, attempts: ServiceLiveness.maximumRevivals))
      }
    }
  }

  /// Whether a service's restart policy has it, for a test to wait on rather than guess.
  func isSupervising(_ id: ServiceIdentifier) -> Bool { slots[id]?.supervisor.isRunning == true }
}
