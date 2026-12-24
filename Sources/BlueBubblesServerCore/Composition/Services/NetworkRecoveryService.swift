//  NetworkRecoveryService
//  Retries services that failed while the network was down, when it comes back.
//
//  The recorded bug this exists for: a pinned `bind_address` that disappears takes the HTTP
//  listener with it, the registry's backoff exhausts after ten attempts over about half a
//  minute, and a network that returns two minutes later finds nobody still trying. The server
//  stays bound to nothing until a person restarts it. `NetworkPathObserver` already knows the
//  moment the network returns; this service is what is on the other end of it.
//
//  ## The signal is permission to retry, never an instruction to restart
//
//  A Mac moving from Wi-Fi to Ethernet, or bringing a VPN up, changes the path while
//  everything is working. Restarting six tunnels and a listener because a route moved would
//  manufacture an outage nobody had. Two things keep that from happening: only services that
//  ASK to be restarted are touched, and a route change that keeps the network up is acted on
//  only for `restartToFollowAddress`, which a service answers after checking that the address
//  it follows actually moved (`recoveries(actedOnFor:)`). Everything else waits for
//  `becameAvailable`.
//
//  ## It reads `ServiceRecovery`, never `ServiceHealth`
//
//  Health is what a person reads, and a state worth showing is not one worth restarting for.
//  A connection method reports `.failed` while its tunnel reconnects, which is what the row
//  should say, and restarting on it tore down the reconnect in progress: a connection method
//  follows the network itself, through its `TunnelSupervisor`, and answers `.none` here. The
//  same reading has gone wrong in the other direction too: `.inactive` is a service someone
//  switched off, `.degraded` is a Mac with no Private API helper, and neither is something a
//  route change should restart.
//
//  So a service that a return should restart says so (`HTTPService`, whose pinned address can
//  vanish with the network), and the registry says it for any service whose start it gave up
//  on. Everything else is left alone.
//
//  ## It asks; it does not reach
//
//  `Host` gives it `ServiceRecoveryDriving`, two methods, rather than the registry. A service
//  holding a `ServiceRegistry<AppContext>` could start, stop and re-register anything, which
//  inverts the ownership the registry exists to hold.

import BBBuiltIns
import BBCore
import BBInterfaces
import BBServiceKit
import BBSystem
import Foundation
import Logging

/// What a recovery pass reads and drives: the network path it follows, and the two registry
/// operations it needs.
struct NetworkRecoveryServiceHost: Sendable {
  let networkPath: NetworkPathObserver
  let recovery: any ServiceRecoveryDriving
  let logger: Logger
}

extension NetworkRecoveryServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(networkPath: context.networkPath, recovery: context, logger: context.logger)
  }
}

actor NetworkRecoveryService: Service {

  static let manifest = BuiltInManifests.networkRecovery

  /// Nothing here fails in a way a restart repairs: it subscribes to a stream and reads what
  /// each service asks for. A retry loop would be machinery for an impossible case.
  static let restartPolicy = RestartPolicy.never

  /// The shortest gap between two recovery passes.
  ///
  /// A marginal connection produces transitions for as long as it stays marginal, and the
  /// observer's debounce bounds a single burst rather than a flapping link. Without a floor,
  /// a Wi-Fi radio going up and down every few seconds would restart the same failed service
  /// every few seconds and never let its own backoff run.
  ///
  /// Thirty seconds as a starting point rather than a measurement — `docs/NETWORK_AWARENESS.md`
  /// §7 — and deliberately longer than the registry's own backoff ceiling, so a pass this
  /// service triggers has time to finish being retried before another is allowed.
  static let recoveryFloor = Duration.seconds(30)

  typealias Host = NetworkRecoveryServiceHost

  private let observer: NetworkPathObserver
  private let driver: any ServiceRecoveryDriving
  private let logger: Logger
  private let floor: Duration
  private let now: @Sendable () -> ContinuousClock.Instant

  private let follower = OwnedTask()
  private var lastRecovery: ContinuousClock.Instant?

  init(host: Host) {
    self.observer = host.networkPath
    self.driver = host.recovery
    self.logger = host.logger
    self.floor = Self.recoveryFloor
    self.now = { ContinuousClock.now }
  }

  /// - Parameters:
  ///   - floor: overridden in tests, which cannot wait thirty seconds to prove the floor
  ///     exists and must not sleep to prove it does not.
  ///   - now: the clock, injected for the same reason.
  init(
    observer: NetworkPathObserver,
    driver: any ServiceRecoveryDriving,
    logger: Logger,
    floor: Duration,
    now: @escaping @Sendable () -> ContinuousClock.Instant
  ) {
    self.observer = observer
    self.driver = driver
    self.logger = logger
    self.floor = floor
    self.now = now
  }

  func start() async throws {
    follower.run { [weak self] in
      guard let stream = await self?.observer.transitions() else { return }
      for await transition in stream {
        if Task.isCancelled { return }
        await self?.handle(transition)
      }
    }
    logger.debug("Watching for a network return")
  }

  /// Waited for: a restart this follow asked for is not canceled with it (the registry runs
  /// it in the target's own lane), so returning early would let it land after this stop.
  func stop() async {
    await follower.stop()
  }

  var health: ServiceHealth {
    get async { follower.isRunning ? .running : .stopped }
  }

  /// The follow is the service: without it a network return restarts nothing.
  var isAlive: Bool { get async { follower.isRunning } }

  /// One transition. Internal rather than private so a test can drive it without a monitor.
  func handle(_ transition: NetworkTransition) async {
    guard let acted = Self.recoveries(actedOnFor: transition) else { return }

    let instant = now()
    if let lastRecovery, instant - lastRecovery < floor {
      logger.trace(
        "Network moved again inside the recovery floor; nothing attempted",
        metadata: ["since": .stringConvertible(instant - lastRecovery)])
      return
    }

    let broken = await driver.serviceRecovery().compactMap { id, recovery -> ServiceIdentifier? in
      acted.contains(recovery) ? id : nil
    }
    // The floor is only spent when there was something to do. A network that returns while
    // everything is healthy must not lock out the return thirty seconds later that finds a
    // service genuinely broken.
    guard !broken.isEmpty else {
      logger.debug("Network moved; no service to retry")
      return
    }
    lastRecovery = instant

    // Sorted so the order is the same on every run: the registry restarts each service's
    // dependents with it, and two passes that disagreed about the order would be two
    // different sequences of restarts for one cause.
    for id in broken.sorted(by: { $0.rawValue < $1.rawValue }) {
      logger.info(
        "Network moved; restarting a service that asked",
        metadata: ["service": .string(id.rawValue)])
      await driver.restartService(id)
    }
  }

  /// Which answers a transition restarts, or nil for one that restarts nothing.
  ///
  /// A return restarts both kinds of asker. A route change that keeps the network up
  /// restarts only a service following an address that moved: one merely broken is left to
  /// the next return, because restarting on every route change is how a Mac moving between
  /// networks would get an outage it did not have. A loss restarts nothing.
  static func recoveries(actedOnFor transition: NetworkTransition) -> Set<ServiceRecovery>? {
    switch transition {
    case .becameAvailable: [.restartWhenNetworkReturns, .restartToFollowAddress]
    case .changed: [.restartToFollowAddress]
    case .becameUnavailable: nil
    }
  }
}
