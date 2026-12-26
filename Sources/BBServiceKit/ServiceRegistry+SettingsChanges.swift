//  ServiceRegistry+SettingsChanges
//  Routing a settings change to the services that watch the key, and acting on what they ask.
//
//  Its own file so a reader chasing a restart loop reads the routing and nothing else. The
//  changes deferred during startup are declared in `ServiceRegistry.swift`.

import BBCore
import BBSettings
import Foundation
import Logging

extension ServiceRegistry {

  // MARK: - Settings changes

  /// Routes a change to the services that care, and acts on what they return.
  ///
  /// Restarts are coalesced by collecting every service's request first and acting once, so
  /// no latch is needed to keep a change from restarting one service twice.
  ///
  /// **A service is never handed its own write.** Each service sees the change without the
  /// keys it wrote itself (`SettingsChange.excludingWrites(by:)`): a value a service stores
  /// for itself is state, not an edit, and restarting it on that value is a loop with one
  /// hop. Every OTHER service that watches the key still hears about it, because one
  /// service's state can be another's configuration; `HTTPService.liveKeys` is the case where
  /// that is still a loop, one hop further out.
  package func apply(_ change: SettingsChange) async {
    guard !isStopped else { return }
    if var pending = startup {
      pending.change = pending.change.merged(with: change)
      startup = pending
      return
    }
    // `try?`: cancellation while waiting for the turn is the only error `OneAtATime.run` throws.
    try? await settingsApplyLane.run {
      guard !isStopped else { return }
      await performApply(change)
    }
  }

  private func performApply(_ change: SettingsChange) async {

    // Enablement first, and separately, because it is the one change that must reach a
    // service with NO INSTANCE. The loop below routes a change to an instance, so a service
    // switched off could not be told it has been switched back on.
    if change.intersects(enablementSettings) {
      await applyEnablement()
    }

    var toRestart: Set<ServiceIdentifier> = []

    for id in startOrder {
      let seen = change.excludingWrites(by: SettingsWriter(id.rawValue))
      guard let slot = slots[id],
        slot.registration.watchedSettings.isEmpty == false,
        seen.intersects(slot.registration.watchedSettings),
        let configurable = slot.machine.instance as? any ConfigurableService
      else { continue }

      do {
        switch try await configurable.apply(seen) {
        case .none, .reconfigure:
          break
        case .restart:
          toRestart.insert(id)
        }
      } catch {
        logger.error(
          "Service rejected settings change",
          metadata: [
            "service": .string(id.rawValue),
            "error": .string(String(describing: error)),
          ])
        await onAlert(id, error)
      }
    }

    // Services with NO INSTANCE whose gate reads one of the keys that just changed: a
    // `GatedService` that declined at startup has none, so without this turning the Private
    // API on would write `enable_private_api` and reach nothing until a full restart. A gate
    // reads settings, so the keys that can open it are the keys the service watches.
    //
    // `performStart` re-checks permissions, enablement and the gate, and returns early when
    // an instance exists, so an attempt that should still decline simply declines again,
    // and one `applyEnablement` has already started is a no-op.
    for id in startOrder
    where slots[id]?.machine.instance == nil
      && slots[id].map({ change.intersects($0.registration.watchedSettings) }) == true
    {
      await start(id)
    }

    // Expand to dependents once, so a socket_port change restarts the HTTP service and
    // the proxies that depend on it without anyone hand-coding that relationship.
    var expanded: Set<ServiceIdentifier> = []
    for id in toRestart { expanded.formUnion(dependents(of: id).union([id])) }

    let ordered = startOrder.filter { expanded.contains($0) }
    guard !ordered.isEmpty else { return }

    logger.info(
      "Restarting services for settings change",
      metadata: [
        "services": .string(ordered.map(\.rawValue).joined(separator: ", "))
      ])
    for id in ordered.reversed() { await stop(id) }
    for id in ordered { await start(id) }
  }

  /// Brings what is running into line with what the user has switched on.
  ///
  /// Stops in reverse order and starts in forward order, for the same reason `startAll`
  /// does: a service switched off may be one another depends on.
  ///
  /// `start` is attempted for anything not running rather than only for services
  /// known to have been switched off: it re-checks permissions and gates itself, so the
  /// worst case is that a service inactive for some other reason stays inactive.
  private func applyEnablement() async {
    var switchedOff: Set<ServiceIdentifier> = []
    for id in startOrder where await !enablementCheck(id) { switchedOff.insert(id) }

    // Everything switched off, plus everything that depends on it.
    var toStop: Set<ServiceIdentifier> = []
    for id in switchedOff { toStop.formUnion(dependents(of: id).union([id])) }

    // The REASON is recorded for everything in the set, and the stop only for what is
    // actually running. Those are different populations: switch off the HTTP API and its
    // socket together, then switch the SOCKET back on, and the socket is enabled but still
    // held off, because it cannot run without the listener. It is not running, so a pass over
    // running services alone would leave it saying "switched off" about itself when the truth
    // has moved to the thing it depends on.
    for id in startOrder.reversed() where toStop.contains(id) {
      if slots[id]?.machine.instance != nil {
        logger.info(
          "Stopping service: switched off",
          metadata: [
            "service": .string(id.rawValue)
          ])
        await stop(id)
      }
      feed(id, .switchedOff(switchedOff.contains(id) ? .switchedOff : .dependencySwitchedOff))
    }

    // Forward order, so a dependency is running again before its dependents are asked to
    // start.
    for id in startOrder where slots[id]?.machine.instance == nil && !toStop.contains(id) {
      feed(id, .unblocked)
      await start(id)
    }
    // Publish after enablement transitions even when no running instance was stopped or
    // started (for example, an already-stopped dependent whose reason moved to switched-off).
    requestHealthPublication()
  }
}
