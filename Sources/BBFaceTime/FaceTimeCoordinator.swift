//  FaceTimeCoordinator
//  Everything the server has to remember about FaceTime while it runs.
//
//  The link ledger, the hand-offs in flight, and the cleanup that reads both. A subsystem with
//  its own state and its own rule (never hang up on a call a watcher is still waiting on) so
//  it is its own type rather than more members on the application context.
//
//  It OWNS the hand-off tasks. A detached task nothing holds cannot be canceled, and a
//  watcher that outlives the Private API service polls a helper that has gone. Holding them
//  here is what lets `stop()` end them.

import BBCore
import BBDiagnostics
import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Logging

package actor FaceTimeCoordinator {

  /// What a cleanup pass did.
  package struct CleanupResult: Sendable {
    package let links: [String]
    package let calls: [String]
    package let alerts: Int
    /// Nil when the pass ran. A string a person can act on when it could not.
    package let failure: String?
  }

  /// Links this server minted, so cleanup never touches the user's own.
  ///
  /// See `FaceTimeLinkLedger`: TelephonyUtilities cannot distinguish them, so the only way
  /// to avoid invalidating a link the user created by hand is to remember which ones we
  /// created.
  package nonisolated let links: FaceTimeLinkLedger

  /// Hand-off watchers running right now, by call UUID.
  ///
  /// Cleanup must never hang up on one of these: the watcher is mid-flight, waiting for a
  /// client to join, and leaving underneath it would drop a live conversation.
  /// A running watcher, and the token that says WHICH run it is.
  ///
  /// The token exists because a watcher's last act is to forget itself, and by the time it
  /// gets there the entry may belong to a different run: `beginHandOff` for the same call
  /// between the inner return and that hop replaces the entry, and the finished task then
  /// canceled its own replacement. Nobody was left admitting the joiner and the Mac stayed
  /// in the call until the five-minute timeout.
  private struct HandOff {
    let token: Int
    /// Released with its entry, the watcher is canceled with it.
    let task: OwnedTask
  }
  private var handOffs: [String: HandOff] = [:]
  /// Monotonic, so no two runs of the same call can be confused. Never reset.
  private var nextHandOffToken = 0

  private let logger: Logger
  /// Resolved per call rather than captured: the helper connects, drops and reconnects
  /// while the server keeps running, so a reference taken once would be stale within
  /// minutes of a helper restart.
  private let privateAPI: @Sendable () async -> (any FaceTimeControl)?

  package init(
    privateAPI: @escaping @Sendable () async -> (any FaceTimeControl)?,
    links: FaceTimeLinkLedger = FaceTimeLinkLedger(),
    logger: Logger = Logger(label: "bluebubbles.facetime")
  ) {
    self.privateAPI = privateAPI
    self.links = links
    self.logger = logger
  }

  /// Calls with a hand-off watcher running.
  package var protectedCalls: Set<String> { Set(handOffs.keys) }

  // MARK: - Hand-offs

  /// Starts watching a call the Mac is in, admitting joiners and leaving once a client has
  /// really joined. Returns at once; the watcher runs under this coordinator.
  ///
  /// - Parameter dialedAddresses: who the Mac called (Flow B), so the client can be told
  ///   apart from the callees. Empty for an answered incoming call (Flow C).
  package func beginHandOff(
    api: any FaceTimeControl,
    callUUID: String,
    conversationUUID: String,
    dialedAddresses: [String] = []
  ) {
    handOffs[callUUID]?.task.cancel()
    let logger = logger
    nextHandOffToken += 1
    let token = nextHandOffToken
    let watcher = OwnedTask()
    watcher.run { [weak self] in
      await FaceTimeHandOff.run(
        api: api, callUUID: callUUID, conversationUUID: conversationUUID,
        dialedAddresses: dialedAddresses, logger: logger
      )
      // Forgets THIS run, not whatever is stored now. See `HandOff.token`.
      await self?.finishHandOff(callUUID: callUUID, token: token)
    }
    handOffs[callUUID] = HandOff(token: token, task: watcher)
  }

  /// A watcher forgetting itself once its own run is over.
  ///
  /// A no-op when the entry belongs to a newer run, which is the whole point: the newer
  /// watcher is mid-flight and canceling it would strand the call. No cancel either, since
  /// the task calling this has already returned.
  private func finishHandOff(callUUID: String, token: Int) {
    guard handOffs[callUUID]?.token == token else { return }
    handOffs.removeValue(forKey: callUUID)
  }

  /// Forgets a watcher, canceling it if it is still running.
  package func endHandOff(callUUID: String) {
    handOffs.removeValue(forKey: callUUID)?.task.cancel()
  }

  /// Stops every watcher and waits for each to return. Called when the Private API goes
  /// away: there is no helper left to poll, and a watcher that keeps trying is a task that
  /// never ends. Waited for, so a stop that returns leaves no watcher still talking to a
  /// helper that has gone.
  package func stop() async {
    let watchers = handOffs.values.map(\.task)
    handOffs.removeAll()
    for watcher in watchers { await watcher.stop() }
  }

  // MARK: - Cleanup

  /// Which server-created links a cleanup pass invalidates.
  package enum CleanupScope: Sendable, Equatable {
    /// Every one, now: the button and the route.
    case all
    /// Those older than `linkTTLHours`, where zero or less keeps them for ever: the
    /// automatic sweep.
    ///
    /// The lifetime is the CALLER's to read, because `facetime_link_ttl_hours` is a setting
    /// and the sweep runs inside a service whose manifest declares it. A coordinator holding
    /// the store read it on that service's behalf with nothing declared, which made the
    /// service's permissions list one setting short.
    case expired(linkTTLHours: Int)
  }

  /// Clears stray links and any call the Mac is stuck in.
  ///
  /// One implementation for the settings screen and the HTTP route both, so the button and
  /// the endpoint cannot drift apart, and the cleanup internals stay inside the core rather
  /// than being reachable from a view.
  package func cleanUp(_ cleanupScope: CleanupScope) async -> CleanupResult {
    guard let api = await privateAPI() else {
      return CleanupResult(
        links: [], calls: [], alerts: 0,
        failure: "the FaceTime helper is not connected"
      )
    }
    let scope: FaceTimeCleanup.Scope
    switch cleanupScope {
    case .all: scope = .all
    case .expired(let hours): scope = .expired(hours <= 0 ? .infinity : Double(hours) * 3600)
    }
    let result = await FaceTimeCleanup.run(
      api: api,
      ledger: links,
      scope: scope,
      leaveUntrackedCalls: true,
      protectedCalls: protectedCalls,
      logger: logger
    )
    return CleanupResult(
      links: result.invalidatedLinks,
      calls: result.leftCalls,
      alerts: result.dismissedAlerts,
      failure: result.failure
    )
  }
}
