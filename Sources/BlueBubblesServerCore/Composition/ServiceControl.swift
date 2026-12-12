//  ServiceControl
//  The container's handle on the registry and the lifecycle, which exist only after it does.
//
//  The registry is built with the container as its host, so the container cannot take it in
//  its initializer: the knot is untied by `wire(registry:lifecycle:)`, once, after both exist.
//  Everything that forwards to either goes through here: a service reporting its health, a
//  grant routed to the services that declared it, a recovery pass, a restart a client asked
//  for, push restarted after setup, an address announced.
//
//  **A call before wiring is a bug, and it says so.** An optional chain here
//  (`registry?.restart(id)`) would answer a call made before the wiring ran, or on a
//  container that never had it, and do nothing: a restart a client asked for answered and
//  never performed, with nothing in the log. Such a call is logged at error level and
//  recorded in `callsBeforeWiring`, which the wiring tests read, and still answers the empty
//  value its caller expects so nothing downstream crashes.
//
//  **A call after the registry has gone is not.** The registry is held WEAKLY (it holds the
//  container as its host, so a strong reference here would be a cycle that leaks the whole
//  graph on every stop and start), and it goes when `RunningServer` does. A health report
//  racing a shutdown is ordinary, and answers "nothing" at debug level.

import BBCore
import BBInterfaces
import BBServiceKit
import Logging

final class ServiceControl: Sendable {

  /// What `wire` supplies. The lifecycle is held strongly: nothing else holds it, and its own
  /// reference to the registry is `unowned` for the reason `ServerLifecycle.registry` gives.
  private struct Wiring: Sendable {
    weak var registry: ServiceRegistry<AppContext>?
    let lifecycle: ServerLifecycle
  }

  private let wiring = Locked<Wiring?>(nil)
  private let unwired = Locked<[String]>([])
  private let logger: Logger

  init(logger: Logger) {
    self.logger = logger
  }

  /// Closes the construction cycle. Called once, by `AppContext.finishWiring(registry:)`.
  func wire(registry: ServiceRegistry<AppContext>, lifecycle: ServerLifecycle) {
    let replaced = wiring.withLock { current in
      defer { current = Wiring(registry: registry, lifecycle: lifecycle) }
      return current != nil
    }
    if replaced {
      logger.error("The server was wired twice; the second registry replaces the first")
    }
  }

  /// Whether `wire` has run.
  var isWired: Bool { wiring.value != nil }

  /// The calls that arrived before `wire`, by name. Empty on a server assembled correctly;
  /// `AppContextWiringTests` holds the composition to that.
  var callsBeforeWiring: [String] { unwired.value }

  /// The whole-server verbs. Nil only before wiring.
  var lifecycle: ServerLifecycle? { wiring.value?.lifecycle }

  // MARK: - The registry

  func serviceHealthDidChange(_ id: ServiceIdentifier) async {
    await registry(for: "serviceHealthDidChange")?.noteHealthChanged(id)
  }

  func permissionsGranted(_ permissions: Set<PermissionID>) async {
    await registry(for: "permissionsGranted")?.permissionsGranted(permissions)
  }

  func serviceHealth() async -> [ServiceIdentifier: ServiceHealth] {
    await registry(for: "serviceHealth")?.health() ?? [:]
  }

  /// Empty with no registry, which is the same answer as "nothing is broken" and the right
  /// one: the registry outlives every service in it, so its absence means the server is
  /// being torn down and a recovery pass has nothing to recover.
  func serviceRecovery() async -> [ServiceIdentifier: ServiceRecovery] {
    await registry(for: "serviceRecovery")?.recovery() ?? [:]
  }

  func serviceHealthChanges() async -> AsyncStream<[ServiceIdentifier: ServiceHealth]>? {
    await registry(for: "serviceHealthChanges")?.healthChanges()
  }

  func restartService(_ id: ServiceIdentifier) async {
    await registry(for: "restartService")?.restart(id)
  }

  // MARK: - The lifecycle

  func requestFullRestart() async {
    await lifecycle(for: "requestFullRestart")?.replaceProcess()
  }

  func scheduleRestart(_ kind: ServerRestart, after delay: Duration) async {
    await lifecycle(for: "scheduleRestart")?.schedule(kind, after: delay)
  }

  /// Through the REGISTRY, not through a push service instance: a server that started with
  /// no Firebase credentials has no push service at all, so asking one to reload itself would
  /// be a no-op on exactly the install that just finished setting push up. Restarting re-runs
  /// the gate, which now sees credentials.
  func restartPush() async {
    await lifecycle(for: "restartPush")?.restartPush()
  }

  /// Finishes a restart already running and cancels one still waiting; see
  /// `ServerLifecycle.stop`. `RunningServer.stop` calls it first.
  func stopLifecycle() async {
    await lifecycle(for: "stopLifecycle")?.stop()
  }

  func announce(serverAddress: String) async {
    await lifecycle(for: "announce")?.announce(serverAddress: serverAddress)
  }

  // MARK: - Resolution

  private func registry(for call: String) -> ServiceRegistry<AppContext>? {
    guard let wiring = wired(for: call) else { return nil }
    guard let registry = wiring.registry else {
      logger.debug(
        "A service call arrived after the registry was released",
        metadata: ["call": .string(call)])
      return nil
    }
    return registry
  }

  private func lifecycle(for call: String) -> ServerLifecycle? {
    wired(for: call)?.lifecycle
  }

  private func wired(for call: String) -> Wiring? {
    if let wiring = wiring.value { return wiring }
    unwired.withLock { $0.append(call) }
    logger.error(
      "A call reached the service registry before the server was wired; it did nothing",
      metadata: ["call": .string(call)])
    return nil
  }
}
