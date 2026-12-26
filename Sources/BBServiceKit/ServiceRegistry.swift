//  ServiceRegistry
//  Starts, stops, restarts and supervises every service from what the services declare.
//
//  Start order is DERIVED from declared dependencies, with each service's `startPriority` and
//  then its identifier breaking the ties the graph leaves, and stop order is exactly its
//  reverse. Settings changes are routed only to services that watch an affected key, and
//  restarting a service restarts its dependents. A permission being granted is routed the same
//  way, by what each manifest declares, so a service refused at its gate does not wait for a
//  relaunch. There is no hand-maintained list anywhere in this file.
//
//  **Each service's lifecycle is one value**, a `ServiceMachine` in its `Slot`, and every
//  change to it is an event that machine decides. This actor is the adapter: it turns what
//  happens into events and carries out the effects. The slot also holds what the effects run
//  on (the registration, the lane, the supervisor), so one dictionary is everything the
//  registry knows about one service.
//
//  This file holds the actor's state, registration and ordering. The work is by concern:
//  `ServiceRegistry+Lifecycle.swift`, `ServiceRegistry+Liveness.swift`,
//  `ServiceRegistry+PermissionGrants.swift`, `ServiceRegistry+SettingsChanges.swift` and
//  `ServiceRegistry+Health.swift`. The stored properties all live here, including the ones
//  only one of those files uses, because an extension cannot declare one.
//
//  See `docs/agents/architecture.md`.

import BBCore
import BBSettings
import Foundation
import Logging

/// Somewhere a settings change can be routed to.
///
/// The registry is the only production implementation, but the propagation layer needs
/// exactly this one method out of it, so it depends on the method rather than on a
/// `ServiceRegistry<AppContext>`, which would drag the whole application context into
/// anything that wanted to test routing.
package protocol SettingsChangeRouting: Sendable {
  func apply(_ change: SettingsChange) async
}

package actor ServiceRegistry<Host: Sendable> {

  package struct Registration {
    let dependencies: [ServiceIdentifier]
    let manifest: ServiceManifest
    let startPriority: StartPriority
    let make: @Sendable (Host) -> any Service
    let beforeGates: @Sendable (Host) async -> Void
    let watchedSettings: Set<String>
    let requiredPermissions: [PermissionID]
  }

  /// Everything the registry knows about one registered service.
  struct Slot {
    var registration: Registration
    /// Where the service is in its lifecycle: whether there is an instance, whether its start
    /// is in flight, why it is not running, whether it holds its dependents off and how often
    /// it has been revived. The only per-service state; everything else here is what the
    /// machine's effects run on.
    var machine: ServiceMachine<any Service>
    /// The last lifecycle operation issued for the service. See `ServiceLane`.
    var lane = ServiceLane()
    /// The restart policy at work after a start threw: the wait before each retry, and the
    /// give-up.
    ///
    /// It clears on this actor as its body returns, so the liveness poll, which skips a
    /// service under supervision, watches it again from that moment. A stop CANCELS rather
    /// than waits: it runs inside the service's lane, and the supervisor's next attempt is
    /// queued on that same lane, so waiting for the supervisor there would wait for ever.
    let supervisor = SingleFlightTask()
  }

  var slots: [ServiceIdentifier: Slot] = [:]
  var startOrder: [ServiceIdentifier] = []
  /// Issues each lane operation its ticket.
  var lastLaneTicket: UInt64 = 0
  /// Everyone following `healthChanges()`. Each element is the whole table, so a follower
  /// that fell behind needs only the newest.
  let healthFollowers = Broadcaster<[ServiceIdentifier: ServiceHealth]>(.latest)
  /// What arrived while `startAll` ran, to be applied once it has finished; nil when no
  /// startup is in flight.
  ///
  /// `start()` awaits each service's own `start()`, and the actor is free during that await,
  /// so a settings change arriving mid-startup could restart a service that had not started
  /// yet, or stop one halfway through starting, and services DO write settings while starting
  /// (the proxy publishes its address). So changes are coalesced and applied once startup
  /// finishes, when the services are about to read the new value anyway.
  var startup: DeferredDuringStartup?
  /// True from `stopAll` until the next `startAll`.
  ///
  /// The monitor that reports grants stops LAST, so one reported during a shutdown would start
  /// a service `stopAll` has already stopped, and it would run on after the server had gone.
  var isStopped = false

  let logger = Logger(label: "bluebubbles.services")
  let host: Host
  let onAlert: @Sendable (ServiceIdentifier, any Error) async -> Void
  /// Consulted before starting a service that declares a required permission, so a missing
  /// produces a precise inactive state rather than an obscure failure at first use.
  let permissionCheck: @Sendable (PermissionID) async -> Bool
  /// What a person calls a permission.
  ///
  /// The title lives in the layer that can probe it, which this module does not import, and
  /// the reason recorded for a missing permission reaches a screen, where the raw identifier
  /// means nothing.
  let permissionTitle: @Sendable (PermissionID) -> String
  /// Consulted before starting ANY service: has the user switched this one off?
  ///
  /// Separate from `GatedService.canRun`, which is the service's own answer to "am I
  /// applicable": configured credentials, a selected connection method. This is the host's
  /// answer to "did someone turn this off in the UI", and no service should have to
  /// implement it: a switch that every manageable service must remember to honor is a
  /// switch that some of them will not.
  let enablementCheck: @Sendable (ServiceIdentifier) async -> Bool
  /// Settings keys that can change what `enablementCheck` answers.
  ///
  /// Held so a change to one can re-evaluate every service, which is the half that cannot
  /// come from `watchedSettings`: a service that is switched OFF has no instance, and an
  /// instance is what `watchedSettings` routes a change to.
  let enablementSettings: Set<String>
  /// What the supervisor waits out a restart policy's backoff on.
  ///
  /// The wall clock in production. A test passes one it controls, so a test whose subject is
  /// what each retry does, not how long it waits, does not wait as long as the policy says.
  let clock: any Clock<Duration>

  let livenessTask = OwnedTask()
  /// Serializes `apply(_:)` across its awaits so an enable toggle arriving while a disable
  /// stop is in flight runs after the stop finishes instead of being skipped and wedging off.
  let settingsApplyLane = OneAtATime()
  /// What was last published, so a report or a sweep that finds nothing moved says nothing.
  var lastPublishedHealth: [ServiceIdentifier: ServiceHealth]?
  /// The one task that reads and publishes health snapshots, so no lifecycle operation waits
  /// on a `health` getter. See `requestHealthPublication`.
  let healthPublisher = OwnedTask()
  /// A snapshot was asked for and no pass has started since.
  var healthPublicationPending = false
  /// The publisher is between its first read and its exit.
  var healthPublisherActive = false
  /// Monotonic sequence shared by per-service and full health reads so a slower read that
  /// finishes after a newer read started cannot overwrite the fresher snapshot.
  var healthReadSequence: UInt64 = 0
  var latestHealthRead: [ServiceIdentifier: UInt64] = [:]
  var latestFullHealthRead: UInt64 = 0

  package init(
    host: Host,
    permissionCheck: @escaping @Sendable (PermissionID) async -> Bool = { _ in true },
    permissionTitle: @escaping @Sendable (PermissionID) -> String = { $0.rawValue },
    enablementCheck: @escaping @Sendable (ServiceIdentifier) async -> Bool = { _ in true },
    enablementSettings: Set<String> = [],
    onAlert: @escaping @Sendable (ServiceIdentifier, any Error) async -> Void = { _, _ in },
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.host = host
    self.clock = clock
    self.permissionCheck = permissionCheck
    self.permissionTitle = permissionTitle
    self.enablementCheck = enablementCheck
    self.enablementSettings = enablementSettings
    self.onAlert = onAlert
  }

  // MARK: - Registration

  /// Constrained to services built from THIS registry's host, so a service that needs a
  /// different one is a compile error rather than a crash inside its initializer.
  package func register<S: Service>(_ type: S.Type) where S.Host == Host {
    register(type, from: { $0 })
  }

  /// Registers a service built from a PROJECTION of the host rather than the whole thing, so
  /// a service declares only what it uses.
  ///
  /// `S.Host` is whatever the service asked for, commonly a composed capability existential
  /// such as `any SettingsProviding & AlertProviding`, and the closure is the one place that
  /// knows the host can supply it. A host that cannot is still a compile error, raised at the
  /// registration site rather than inside an initializer.
  package func register<S: Service>(
    _ type: S.Type,
    from project: @escaping @Sendable (Host) -> S.Host
  ) {
    let watched = (type as? any ConfigurableService.Type)?.watchedSettings ?? []
    let permissions = type.requiredPermissions
    let registration = Registration(
      dependencies: type.dependencies,
      manifest: type.manifest,
      startPriority: type.startPriority,
      make: { host in S(host: project(host)) },
      beforeGates: { host in await S.beforeGates(host: project(host)) },
      watchedSettings: watched,
      requiredPermissions: permissions
    )
    // A second registration of one identifier replaces what it is built from and leaves its
    // lifecycle where it is.
    if slots[type.id] == nil {
      slots[type.id] = Slot(
        registration: registration, machine: ServiceMachine(policy: type.restartPolicy))
    } else {
      slots[type.id]?.registration = registration
      slots[type.id]?.machine.policy = type.restartPolicy
    }
  }

  /// The running instance, for tests that need to see what the registry built
  /// (`@testable`). Nothing in the server reaches a service through the registry: a
  /// service publishes what it offers through its host instead.
  func service(_ id: ServiceIdentifier) -> (any Service)? { slots[id]?.machine.instance }

  /// Every registered service's manifest, for validation and for the UI.
  package var manifests: [ServiceManifest] {
    slots.values.map(\.registration.manifest).sorted { $0.id.rawValue < $1.id.rawValue }
  }

  // MARK: - The machine

  /// Hands `event` to the service's machine and returns what it decided to do: nothing, for
  /// an identifier nothing registered.
  @discardableResult
  func feed(_ id: ServiceIdentifier, _ event: ServiceMachine<any Service>.Event)
    -> [ServiceMachine<any Service>.Effect]
  {
    slots[id]?.machine.handle(event) ?? []
  }

  /// The service's machine, for the registry's own reads and for tests (`@testable`).
  func machine(_ id: ServiceIdentifier) -> ServiceMachine<any Service>? { slots[id]?.machine }

  /// What should hold of every slot whenever no operation is between two of its steps, and
  /// does not: empty when the machines and what their effects run on agree. For a test to
  /// call after each operation (`@testable`).
  ///
  /// A start, an undo or a stop exists only inside a lane operation, so one with an idle lane
  /// was left behind by an operation that returned early. A retry being waited for, or a
  /// give-up, has nothing to move it on but the supervisor, so one with no supervisor would
  /// never be retried or given up on.
  func invariantViolations() -> [String] {
    var violations: [String] = []
    for (id, slot) in slots {
      let phase = slot.machine.phase
      if slot.machine.isMidOperation, slot.lane.isIdle {
        violations.append("\(id.rawValue): \(phase) with no operation in its lane")
      }
      switch phase {
      case .awaitingRetry, .givingUp:
        if !slot.supervisor.isRunning {
          violations.append("\(id.rawValue): \(phase) with no supervisor")
        }
      default:
        break
      }
    }
    return violations.sorted()
  }

  // MARK: - Ordering

  /// Topological sort over declared dependencies.
  ///
  /// Throws on a cycle rather than deadlocking at startup, and names the services
  /// involved: a cycle is a programming error and should fail loudly at launch.
  ///
  /// Where the graph leaves two services unordered, the one with the earlier `startPriority`
  /// starts first, and identifier order decides between equals. A dependent of a `.late`
  /// service is late too: it cannot start before that, and letting it keep `.normal` would pull
  /// its late dependency forward in front of everything queued after the dependent's name.
  /// An `.early` service is then moved to straight after its last dependency, and nothing else
  /// moves. Services start one at a time, so this is what keeps one slow start from holding
  /// back services that never needed it.
  package func resolveStartOrder() throws -> [ServiceIdentifier] {
    // One pass to prove the graph is acyclic and get a dependency-respecting order, so the
    // priority walk below can trust that a dependency is settled before its dependent.
    let acyclic = try topologicalOrder(
      roots: slots.keys.sorted { $0.rawValue < $1.rawValue })
    var effective: [ServiceIdentifier: StartPriority] = [:]
    for id in acyclic {
      let own = slots[id]!.registration.startPriority
      let inheritsLate = slots[id]!.registration.dependencies.contains { effective[$0] == .late }
      effective[id] = inheritsLate ? .late : own
    }
    // Sorted for determinism: two runs with the same registrations must produce the
    // same order, or a startup bug becomes unreproducible. `.early` sorts as `.normal` here,
    // because sorting it first would start its dependencies ahead of their own queue.
    let rank = effective.mapValues { $0 == .early ? StartPriority.normal : $0 }
    let roots = slots.keys.sorted { lhs, rhs in
      if rank[lhs]! != rank[rhs]! { return rank[lhs]! < rank[rhs]! }
      return lhs.rawValue < rhs.rawValue
    }
    var order = try topologicalOrder(roots: roots)
    // Earlier is always valid: everything the service depends on is still ahead of it, and
    // everything that depends on it was behind its old place, which is behind its new one.
    for id in order where effective[id] == .early {
      order.removeAll { $0 == id }
      let dependencies = slots[id]!.registration.dependencies
      let after = order.lastIndex(where: dependencies.contains).map { $0 + 1 } ?? 0
      order.insert(id, at: after)
    }
    return order
  }

  /// Depth-first over `roots` in the order given, each service after its dependencies.
  private func topologicalOrder(roots: [ServiceIdentifier]) throws -> [ServiceIdentifier] {
    var resolved: [ServiceIdentifier] = []
    var visiting: Set<ServiceIdentifier> = []
    var visited: Set<ServiceIdentifier> = []

    func visit(_ id: ServiceIdentifier, path: [ServiceIdentifier]) throws {
      if visited.contains(id) { return }
      if visiting.contains(id) {
        throw ServiceRegistryError.dependencyCycle(path + [id])
      }
      guard let registration = slots[id]?.registration else {
        throw ServiceRegistryError.unknownDependency(id)
      }
      visiting.insert(id)
      for dependency in registration.dependencies {
        try visit(dependency, path: path + [id])
      }
      visiting.remove(id)
      visited.insert(id)
      resolved.append(id)
    }

    for id in roots {
      try visit(id, path: [])
    }
    return resolved
  }

  /// Everything that depends on `id`, transitively. Used when a restart cascades.
  func dependents(of id: ServiceIdentifier) -> Set<ServiceIdentifier> {
    var result: Set<ServiceIdentifier> = []
    var queue = [id]
    while let current = queue.popLast() {
      for (candidate, slot) in slots
      where slot.registration.dependencies.contains(current) && !result.contains(candidate) {
        result.insert(candidate)
        queue.append(candidate)
      }
    }
    return result
  }
}

/// What `startAll` holds back until every service has had its start.
struct DeferredDuringStartup {
  /// A change, not a set of keys, so a service's own write made while the graph was starting
  /// still names its writer when it is finally routed.
  var change = SettingsChange(changedKeys: [])
  /// Grants, for the reason `change` is held. The services about to start read the permission
  /// themselves; these reach the ones that already had.
  var grants: Set<PermissionID> = []
}

package enum ServiceRegistryError: BBError, Equatable {
  case dependencyCycle([ServiceIdentifier])
  case unknownDependency(ServiceIdentifier)
}

extension RestartPolicy {
  var forbidsRestart: Bool {
    if case .never = self { return true }
    return false
  }

  func permits(attempt: Int) -> Bool {
    guard case .backoff(_, _, let maxAttempts) = self else { return false }
    return attempt <= maxAttempts
  }

  /// The backoff before `attempt`, or nil when the policy has no backoff to apply. The first
  /// attempt is the original start, not a retry, and waits for nothing.
  func delay(forAttempt attempt: Int) -> Duration? {
    guard case .backoff = self else { return nil }
    guard attempt > 1 else { return .zero }
    return RetrySchedule.backoff(from: baseDelay, upTo: maxDelay)
      .delay(afterFailures: attempt - 1)
  }

  /// The waits between attempts, for `retrying`: after `n` failed attempts, the backoff before
  /// attempt `n + 1`. Whether there IS an attempt `n + 1` is the machine's decision
  /// (`permits(attempt:)`), so this never ends a supervision by itself.
  var retrySchedule: RetrySchedule {
    RetrySchedule { failures in delay(forAttempt: failures + 1) }
  }

  var baseDelay: Duration {
    if case .backoff(let base, _, _) = self { return base }
    return .seconds(1)
  }
  var maxDelay: Duration {
    if case .backoff(_, let max, _) = self { return max }
    return .seconds(60)
  }
}

extension ServiceRegistry: SettingsChangeRouting {}

extension ServiceRegistryError {
  package var code: String {
    switch self {
    case .dependencyCycle: "services.dependency_cycle"
    case .unknownDependency: "services.unknown_dependency"
    }
  }

  package var domain: Subsystem { .services }

  /// A programming error that stops the whole server coming up, so it fails loudly.
  package var severity: Severity { .critical }

  package var title: String { "The service graph is invalid" }

  package var body: String {
    switch self {
    case .dependencyCycle(let path):
      "These services depend on each other in a loop: "
        + path.map(\.rawValue).joined(separator: " → ")
    case .unknownDependency(let id):
      "A service depends on \(id.rawValue), which is not registered."
    }
  }
}
