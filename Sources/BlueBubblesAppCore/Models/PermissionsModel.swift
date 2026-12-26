//  PermissionsModel
//  Live permission state for the Permissions page and onboarding, and the SIP reading the
//  Private API tab's note draws from it (which has no need of the fast cadence below; see
//  `PrivateAPIPrerequisite`).
//
//  Polled rather than pushed: macOS does not notify on a TCC change, so there is nothing to
//  subscribe to. Two seconds is fast enough to feel immediate when the user tabs back from
//  System Settings.
//
//  A tick is NOT cheap: it opens chat.db, spawns a thread
//  for an XPC round trip to `tccd`, and `dlopen`s a framework. So the fast cadence is spent
//  only while a page that DISPLAYS the answer is on screen and the app is frontmost. Those
//  are two different facts and the model carries both: `beginObservingActivation` reports
//  frontmost, and `beginWatching`/`endWatching` report whether anything is rendering status.
//
//  Frontmost alone over-approximates badly: the dashboard, the log viewer and every
//  unrelated settings tab hold the app frontmost while displaying no permission status at
//  all, and each would pay a probe every two seconds for it.

import AppKit
import BBCore
import BBServiceKit
import BBSystem
import Foundation
import Logging
import Observation

@Observable
@MainActor
package final class PermissionsModel {

  @ObservationIgnored private let logger = Logger(label: "bluebubbles.permissions")

  /// Live: a permission granted in System Settings is reflected without navigating away and
  /// back. Otherwise people grant a permission, see no change, and conclude it did not work.
  package private(set) var statuses: [PermissionID: PermissionStatus] = [:]
  /// Which protections are on, which `statuses` has only as one answer.
  package private(set) var systemIntegrity: SIPConfiguration?
  package private(set) var checkedAt: Date?
  /// The declared permission list, in onboarding order. Empty until a server is attached.
  package private(set) var list: [Permission] = []
  package private(set) var hasMessageAccess: Bool?

  package init() {}

  private var service: PermissionsService?
  private var messageAccess: (@Sendable () async -> Bool)?
  private let pollTask = OwnedTask()
  private let activationTask = OwnedTask()
  /// Tells the service whether a page is watching, one write at a time and the last value
  /// last. A task per change let two quick toggles (a page leaving as another arrives) land
  /// out of order and leave the service on the wrong cadence. See `PreferenceWriter`.
  @ObservationIgnored package let watchingWriter = PreferenceWriter<Bool>()

  /// The views displaying permission status, by view identity.
  ///
  /// A set of tokens rather than a counter, because `onAppear` is not guaranteed to fire
  /// exactly once per presentation. A counter that gets an extra increment pins the fast
  /// cadence on for the life of the process with no page on screen; re-inserting a token
  /// the view already owns is a no-op, which is the failure mode this wants.
  private var watchers: Set<UUID> = []

  /// Unmet required permissions. Drives the sidebar badge and the banner.
  package var unsatisfiedRequiredCount: Int {
    list.filter { permission in
      permission.requirement.isRequired
        && (statuses[permission.id] ?? .notDetermined) != .granted
    }.count
  }

  /// Whether Full Disk Access reads as granted and `chat.db` is still shut.
  ///
  /// A grant the probe can see opens the database by itself: the registry's gate does it, and
  /// the watcher and the index start behind it. So this is what is left over, a database the
  /// grant did not open. A relaunch is the one thing left to offer, and not saying so is how
  /// "I granted it and nothing happened" happens.
  package var needsRelaunch: Bool {
    statuses[.fullDiskAccess] == .granted && hasMessageAccess == false
  }

  package func attach(
    _ service: PermissionsService,
    hasMessageAccess: @escaping @Sendable () async -> Bool
  ) {
    self.service = service
    self.messageAccess = hasMessageAccess
    list = service.permissions
    // Observe, do not poll. `PermissionsMonitorService` already runs the probe loop, and a
    // second one here meant every check ran twice, including the automation probe, which
    // spawns a thread to ask TCC and is the one worth not doubling.
    pollTask.run { @MainActor [weak self] in
      for await states in await service.stream() {
        if Task.isCancelled { return }
        guard let self else { return }
        self.statuses = states
        self.systemIntegrity = await service.systemIntegrity()
        self.checkedAt = Date()
        // Beside the statuses, so `needsRelaunch` is never read from a grant and a stale
        // answer about the database. The monitor broadcasts again once a grant has opened it.
        self.hasMessageAccess = await self.messageAccess?()
      }
    }
    beginObservingActivation(service)
    // Seeded, because a page can already be on screen when the server finishes starting:
    // the permissions tab left open across a stop/start, or the onboarding step that is
    // showing while the first launch sets itself up.
    pushWatching(to: service)
  }

  /// Registers a view that displays permission status.
  ///
  /// Idempotent per view: the token comes from the view's own `@State`, so the repeat
  /// `onAppear` SwiftUI is entitled to send re-inserts what is already there.
  package func beginWatching(_ token: UUID) {
    guard watchers.insert(token).inserted else { return }
    if watchers.count == 1, let service { pushWatching(to: service) }
  }

  package func endWatching(_ token: UUID) {
    guard watchers.remove(token) != nil else { return }
    if watchers.isEmpty, let service { pushWatching(to: service) }
  }

  private func pushWatching(to service: PermissionsService) {
    watchingWriter.submit(!watchers.isEmpty) { await service.setWatching($0) }
  }

  /// Tells the service whether the app is frontmost, which is what picks its probe cadence.
  ///
  /// Seeded with the current state rather than waiting for the first notification, because
  /// the app is usually already active by the time a server finishes starting, and the
  /// first `didBecomeActive` after that could be minutes away.
  private func beginObservingActivation(_ service: PermissionsService) {
    activationTask.cancel()
    let isActive = NSApplication.shared.isActive
    activationTask.run { @MainActor in
      await service.setForeground(isActive)
      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          for await _ in NotificationCenter.default.notifications(
            named: NSApplication.didBecomeActiveNotification)
          {
            await service.setForeground(true)
          }
        }
        group.addTask {
          for await _ in NotificationCenter.default.notifications(
            named: NSApplication.willResignActiveNotification)
          {
            await service.setForeground(false)
          }
        }
      }
    }
  }

  package func detach() async {
    await pollTask.stop()
    await activationTask.stop()
    // Told before the reference goes, so a service that outlives this attachment is not
    // left believing a page is on screen. `watchers` itself is KEPT: the views that
    // registered are still mounted, and the next `attach` seeds from them. Awaited, behind
    // any toggle still being written, so nothing this model followed writes after it has
    // cleared.
    if let service { watchingWriter.submit(false) { await service.setWatching($0) } }
    await watchingWriter.settled()
    service = nil
    messageAccess = nil
    list = []
    statuses = [:]
    systemIntegrity = nil
    hasMessageAccess = nil
    checkedAt = nil
  }

  package func refresh() async {
    guard let service else { return }
    statuses = await service.checkAll()
    systemIntegrity = await service.systemIntegrity()
    hasMessageAccess = await messageAccess?()
    checkedAt = Date()
  }

  package func request(_ id: PermissionID) async {
    await service?.request(id)
  }

  /// What this service declares and does not have. See `PermissionGuidance.unmet`.
  package func unmet(by manifest: ServiceManifest) -> [Permission] {
    PermissionGuidance.unmet(by: manifest, in: list, statuses: statuses)
  }

  package func isAwaitingRequired(_ manifest: ServiceManifest) -> Bool {
    PermissionGuidance.isAwaitingRequired(manifest, statuses: statuses)
  }

  /// Records that setup proceeded without a required permission.
  ///
  /// So a later support conversation can distinguish "was never asked" from "was asked and
  /// chose to continue", which are different problems with different fixes. In the LOG,
  /// because that is what a support conversation reads: this wrote two `UserDefaults` keys
  /// that nothing in the app, the diagnostics report or the log ever read back.
  package func recordOnboardingSkip(_ ids: [String]) {
    logger.info(
      "Setup continued without required permissions",
      metadata: ["permissions": .string(ids.sorted().joined(separator: ","))])
  }
}
