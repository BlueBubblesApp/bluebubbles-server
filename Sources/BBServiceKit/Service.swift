//  Service
//  The lifecycle contract every service implements: declared dependencies, one start, one
//  stop, and a restart policy the registry applies.
//
//  See `docs/agents/architecture.md`; Service registry.

import BBCore
import BBSettings

/// What a service reports about itself. Surfaced in the app: the registry's health stream is
/// what every row that shows a service's state follows, and the sidebar's background list
/// derives from it. Nothing on the wire reads it.
package enum ServiceHealth: Sendable, Equatable {
  case stopped
  case starting
  case running
  /// Running, but not fully functional: for example, a proxy that is connected but rate limited.
  ///
  /// `progress` is how far along the work that will make it fully functional is, from 0 to 1,
  /// when the service can measure that. **A fraction is a claim of being in flight**: the app
  /// lists a degraded service with one as a background task and draws a bar from it, and a
  /// degraded service without one as a problem. So a service reports a fraction only for
  /// work it is doing and will finish, never for a state it is waiting in, and it is the
  /// service's job to keep the value inside 0...1: a bar past the end is worse than no bar.
  ///
  /// Added for what a BUILT-IN needs, which is the bar the header of `ServiceManifest.swift`
  /// sets for this module: the search indexer's backfill, which runs for minutes after `start()` returns and had no way to say
  /// how far it was. Not a manifest field, but it is vocabulary a plugin would speak, so it
  /// is noted here for the same reason `eventSubscription` is noted there.
  case degraded(reason: Reason, progress: Double? = nil)
  case failed(reason: Reason)
  /// Deliberately not running, and nothing is wrong: its switch is off, a service it depends
  /// on is switched off, its gate declined (`canRun`, as every connection method but the
  /// selected one does), or it has nothing to do (no webhooks, no ntfy topic).
  case inactive(reason: Reason)
  /// Meant to run, and not running yet: it starts on its own once the thing in `cause`
  /// happens. `reason` is the sentence a screen shows; `cause` is what a screen DECIDES on.
  ///
  /// Its own case rather than an `inactive` with a flag: a switched-off service is finished and
  /// a waiting one is still coming, and a separate case makes the compiler ask every screen
  /// that switches over a health which it is, rather than leaving it to read prose.
  ///
  /// Added for what a BUILT-IN needs (the registry and the connection methods report it), the same way
  /// `degraded`'s fraction was.
  case waiting(reason: Reason, on: WaitingCause)
}

package enum WaitingCause: Sendable, Equatable {
  /// Its turn: the registry has not started it yet. Every service is this until startup
  /// reaches it, and nothing is needed from anybody.
  case queued
  /// A permission a person grants in System Settings. The registry starts it the moment the
  /// grant arrives (`ServiceRegistry.permissionsGranted`).
  case permission
  /// A step only a person can take: a sign-in link to open, a program to install, a feature
  /// the account owner has to enable. The service resumes once it is taken.
  case person
}

extension ServiceHealth {

  /// Why a service is in the state it reports: the sentence a screen shows, and, for the
  /// ordinary states the registry and the built-in services name, which one it is.
  ///
  /// A case rather than the words, because a reader decides on it: a named reason is matched by
  /// its case, so its words can change and its meaning cannot.
  ///
  /// A string literal is a `.custom` reason, so a service explaining itself writes its
  /// sentence as a literal. A literal spelled like a named reason is still `.custom`, and is
  /// not routine: name the case (a SwiftLint rule in `.swiftlint.yml` refuses the spelling).
  package enum Reason: Sendable, Hashable, CustomStringConvertible,
    ExpressibleByStringInterpolation
  {
    /// Not started yet, or stopped.
    case notStarted
    /// A connection method whose tunnel is down and being reconnected.
    case notConnected
    /// A gate declined: the service is not configured, or not the selected one.
    case disabledByConfiguration
    case switchedOff
    /// A service it depends on is switched off. Names no identifier: this reaches a screen,
    /// and the screen holds the manifests and can say which.
    case dependencySwitchedOff
    /// Anything a service says about itself in its own words.
    case custom(String)

    package init(stringLiteral value: String) {
      self = .custom(value)
    }

    /// The words, written to sit mid-sentence: "Running, but \(reason)."
    package var sentence: String {
      switch self {
      case .notStarted: "not started"
      case .notConnected: "not connected"
      case .disabledByConfiguration: "not set up"
      case .switchedOff: "switched off"
      case .dependencySwitchedOff: "a service it depends on is switched off"
      case .custom(let sentence): sentence
      }
    }

    package var description: String { sentence }

    /// Whether this is an ordinary state in flight rather than something wrong: registry
    /// bookkeeping a screen does not repeat at a person. The two "deliberately off" reasons are
    /// not: a switched-off service is finished, and a screen says so.
    package var isRoutine: Bool {
      switch self {
      case .notStarted, .notConnected, .disabledByConfiguration: true
      case .switchedOff, .dependencySwitchedOff, .custom: false
      }
    }
  }

  package var isRoutine: Bool {
    reason?.isRoutine ?? false
  }

  /// What the service said about its state, for every case that carries a reason.
  package var reason: Reason? {
    switch self {
    case .inactive(let reason), .degraded(let reason, _), .failed(let reason),
      .waiting(let reason, _):
      reason
    case .stopped, .starting, .running: nil
    }
  }

  /// What a state means to a person looking at it, decided here once.
  ///
  /// Every screen that sorts services into "fine", "on its way", "off" and "a problem" reads
  /// this, rather than switching over the cases itself. Screens that each decide for
  /// themselves disagree about the same service: the registry's state between a restart's
  /// stop and its start reads as switched off on one, a listener that failed to start on
  /// another, and on its way on a third. A screen still chooses its own words and colors;
  /// which group a state is in is not its choice.
  package enum Classification: Sendable, Equatable {
    /// Running, and fully working.
    case working
    /// Not working yet, and getting there with nobody's help: starting, a measured catch-up
    /// (`degraded` with a fraction), its turn in the start order, or the registry's
    /// bookkeeping between a stop and the next start.
    case underway
    /// Deliberately not running, and nothing is wrong: switched off, behind a dependency
    /// that is, declined by its gate, or with nothing to do.
    case off
    /// Will not run until a person acts: a permission to grant, or a step only someone can
    /// take.
    case needsPerson
    /// Running, but not fully: a `degraded` with no fraction, which is a state it is in
    /// rather than work it will finish.
    case impaired
    /// Meant to be running, and not running or on its way: `failed`, or `stopped`, which a
    /// service reports when its own work has ended while the registry still holds it (the
    /// liveness poll's case, between a death and the revival).
    case down
  }

  package var classification: Classification {
    switch self {
    case .running: .working
    case .starting: .underway
    case .degraded(_, let progress): progress == nil ? .impaired : .underway
    case .failed, .stopped: .down
    case .waiting(_, .queued): .underway
    case .waiting(_, .permission), .waiting(_, .person): .needsPerson
    case .inactive(let reason):
      switch reason {
      // The registry's stopped phase, and a tunnel between connections: both pass.
      case .notStarted, .notConnected: .underway
      case .disabledByConfiguration, .switchedOff, .dependencySwitchedOff, .custom: .off
      }
    }
  }
}

/// What a returning network should do for a service: the signal `NetworkRecoveryService`
/// acts on, and deliberately NOT `ServiceHealth`.
///
/// Health is what a person reads, and a state worth showing is not always one worth
/// restarting for. A connection method reports `.failed` while its tunnel reconnects, which is
/// exactly what the row should say; restarting it then tore down a reconnect already in
/// progress. So a service that a network return should restart says so here, and one that
/// handles the network itself, or has nothing a restart repairs, leaves the default.
///
/// Added for what a BUILT-IN needs: the HTTP listener, whose pinned address can vanish with the network, and the
/// connection methods, which must not be restarted for it. Not a manifest field, but it is
/// vocabulary a plugin would speak.
package enum ServiceRecovery: Sendable, Hashable {
  /// Nothing a network return would repair, or the service follows the network itself.
  case none
  /// Broken in a way that a restart once the network is back repairs: a listener bound to an
  /// address that went with the network.
  case restartWhenNetworkReturns
  /// The address this service follows has moved, and a restart now puts it on the new one:
  /// a listener set to an interface whose lease changed, or one waiting for that interface
  /// to have an address at all.
  ///
  /// Acted on for a route change that keeps the network up, as well as for a return, which
  /// `restartWhenNetworkReturns` deliberately is not: a Mac on Ethernet whose Wi-Fi gets a
  /// new lease never sees the network come back, only change. The service answers this
  /// only after checking the address itself, so a change that moved nothing it uses
  /// restarts nothing.
  case restartToFollowAddress
}

/// How a service wants a settings change handled. Returned from `apply(_:)` so the decision
/// lives with the service rather than in one central if-chain.
package enum ReloadAction: Sendable, Equatable {
  /// Change was irrelevant to this service.
  case none
  /// Service absorbed the change in place.
  case reconfigure
  /// Service must be restarted. The registry restarts its dependents too.
  case restart
}

/// Restart policy applied by the registry when a service throws. Per service, so one failing
/// tunnel is retried on its own rather than taking the application down with it.
package enum RestartPolicy: Sendable, Equatable {
  case never
  case backoff(base: Duration, max: Duration, attempts: Int)
}

/// Where a service's start falls among the services its dependencies do not order it against.
///
/// Services start one at a time, so a slow start holds back every service queued behind it,
/// and the queue is otherwise identifier order. `dependencies` says what MUST come first;
/// this says what should not be made to wait. A dependent of a `.late` service is late too,
/// because it cannot start before that anyway.
package enum StartPriority: Int, Sendable, Comparable {
  /// The moment its last dependency has started, ahead of every service that does not need it.
  ///
  /// For a service that clients are already using by the time it starts. The HTTP listener
  /// accepts Engine.IO sessions whose heartbeats are the socket service's, so a session opened
  /// while the socket waits in the queue dies after `pingInterval + pingTimeout` and refetches
  /// everything. Its dependencies are NOT pulled forward, so declaring it reorders nothing else.
  case early
  /// With everything else, in identifier order. The default.
  case normal
  /// After every service that does not depend on this one.
  ///
  /// For a start that is slow by nature: the Private API's relaunches Messages and waits up to
  /// three minutes for the helper, and ahead of the socket and the tunnels it would leave the
  /// server unreachable for that long.
  case late

  package static func < (lhs: StartPriority, rhs: StartPriority) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

/// A service is an actor.
///
/// Requiring `Actor` makes the service its own isolation domain, so a plain `private var` is
/// both safe and checked: rather than each service pushing its mutable state into private
/// single-purpose actors, or hiding it behind `@unchecked Sendable`. The registry awaits
/// every call into a service, so the requirement costs nothing above.
package protocol Service: Actor {

  /// What this service is, declared as data.
  ///
  /// The single source of truth for its identity, dependencies, category, description and
  /// entitlements: `id` and `dependencies` are DERIVED from it below rather than declared
  /// separately, because two places to state the same fact is two places to disagree. It is
  /// also what makes a built-in service and a third-party plugin the same kind of thing:
  /// both are described by this type and validated by the same rules.
  static var manifest: ServiceManifest { get }

  static var restartPolicy: RestartPolicy { get }

  /// When this service starts relative to the ones nothing orders it against; see
  /// `StartPriority`. Normal unless a service's start is slow by nature.
  ///
  /// Added for what a built-in needs: a protocol requirement with a default, not a manifest
  /// field.
  static var startPriority: StartPriority { get }

  /// What this service is constructed from.
  ///
  /// An associated type rather than an existential, and that is the whole point: the
  /// registry is generic over one host and only accepts services built from it, so
  /// "this service needs the application context" is checked by the compiler.
  ///
  /// Deliberately not `init(context: any ServiceContext)`. A protocol with a single member
  /// that every implementation opens by force-casting to `AppContext` buys nothing and turns
  /// a mismatched host from a compile error into a crash. BBServiceKit still knows nothing
  /// about what a host IS; it just refuses to mix two of them.
  associatedtype Host: Sendable

  init(host: Host)

  /// What this service owes whether or not it is allowed to run.
  ///
  /// Called on the TYPE, in the service's lane, at the top of every start the registry
  /// attempts: at launch, for a settings change, for a grant, for Try Again. It runs before the
  /// permission, enablement and gate checks, and there is no instance, because any of those
  /// can refuse. A running service restarted for a settings change is stopped first, so this
  /// never overlaps an instance. A retry under the restart policy does not come through here:
  /// the instance is still held, and a change to what this reads restarts it, which does.
  ///
  /// For a promise that a refusal must not break: `MessageSearchIndexService` deletes its index
  /// here, because deleting a file needs no permission and "turning this off deletes it" must
  /// not depend on Full Disk Access. It is not a second `start()`: it may run on every launch
  /// of a service that never starts, so it reads settings, touches what the service owns, and
  /// throws nothing.
  ///
  /// Added for what a built-in needs. Not a manifest field and no new entitlement, but it is vocabulary a plugin
  /// would speak.
  static func beforeGates(host: Host) async

  /// Brings the service up and returns; anything long-running is the service's own task.
  ///
  /// **A start that throws is followed by `stop()` on the same instance**, before the
  /// registry retries it, gives up on it or does anything else with it. So a start need not
  /// unwind its own partial work, and may be called again after that stop.
  func start() async throws

  /// Undoes `start()`, including a start that threw part-way.
  ///
  /// Must be safe on a service whose start never finished, and safe to call twice: a service
  /// the registry gave up on is stopped after its last failure and again when the server
  /// stops.
  func stop() async

  /// What a person reads about this service. Display only: nothing restarts a service because
  /// of what this says, which is what lets it say "not connected" about a tunnel that is
  /// reconnecting itself. A restart is decided by `isAlive` and `recovery`.
  var health: ServiceHealth { get async }

  /// What a returning network should do for this service. See `ServiceRecovery`.
  ///
  /// Cheap, for the reason `isAlive` gives: it is read for every service on every return.
  var recovery: ServiceRecovery { get async }

  /// Whether this service's own long-running work is still going.
  ///
  /// **Deliberately NOT `health`, and the distinction is the whole reason this exists.**
  /// `health` is a diagnostic a person reads: `SocketService` reports `.degraded` when no
  /// client is connected, which is an ordinary Tuesday, and a connection method reports
  /// `.failed` while its tunnel reconnects on its own. Restarting on either would be wrong.
  ///
  /// This answers one question instead: is the thing you started still running? The registry
  /// supervises `start()` and nothing after it, so without this a service whose pump task
  /// ended would stay "started" for the life of the process while its feature was dead.
  ///
  /// **It must be cheap.** It is polled on a timer for as long as the server runs, so an
  /// implementation may read in-memory state and nothing else: no database, no file system, no
  /// subprocess, no TCC probe. A service with nothing long-running to watch does not override it.
  var isAlive: Bool { get async }
}

extension Service {
  /// The registry's key. The manifest identifier IS the key: there is no second type to
  /// convert through, so the two cannot drift.
  package static var id: ServiceIdentifier { manifest.id }

  /// Services that must be running first. The registry topologically sorts these, so start
  /// order is derived rather than hand-maintained, and stop order is exactly its reverse.
  /// Among services the graph leaves unordered, `startPriority` decides, then the identifier.
  package static var dependencies: [ServiceIdentifier] { manifest.dependencies }

  /// The macOS permissions without which this service cannot run, derived from the manifest
  /// like `id` and `dependencies` are.
  ///
  /// `.recommended` and `.feature` are deliberately excluded: the registry refuses to start a
  /// service whose REQUIRED permission is missing, and a service that merely works better
  /// with Contacts must still start without them.
  package static var requiredPermissions: [PermissionID] {
    manifest.permissions.filter(\.requirement.isRequired).map(\.id)
  }

  /// True, which keeps the liveness poll free: only a service whose feature dies when its own
  /// task ends should override this.
  package var isAlive: Bool { get async { true } }

  /// Nothing, unless a service has something a restart on a network return repairs.
  package var recovery: ServiceRecovery { get async { .none } }

  /// Nothing, unless a service owes something a refusal must not stop.
  package static func beforeGates(host: Host) async {}

  package static var restartPolicy: RestartPolicy {
    .backoff(base: .seconds(1), max: .seconds(60), attempts: 5)
  }

  package static var startPriority: StartPriority { .normal }
}

/// Opt-in: a service that reacts to settings changes.
///
/// The registry routes a change only to services whose `watchedSettings` intersect it.
///
/// `watchedSettings` defaults to what the manifest declares (see
/// `ServiceManifest.watchedSettingKeys`) and that default is the rule. A service that must
/// hear about a key it cannot declare (a secret, which no entitlement may name; or a password
/// change it does not read but must kick clients for) ADDS to the default with
/// `manifestWatchedSettings.union(...)`. It never replaces it: a hand-written list is how a
/// service comes to read a setting it does not watch.
package protocol ConfigurableService: Service {
  static var watchedSettings: Set<String> { get }
  func apply(_ change: SettingsChange) async throws -> ReloadAction
}

extension ConfigurableService {
  /// What the manifest says this service reads and owns.
  package static var manifestWatchedSettings: Set<String> { manifest.watchedSettingKeys }

  package static var watchedSettings: Set<String> { manifestWatchedSettings }
}

/// Opt-in: a service that is not always applicable.
///
/// A gated service that declines reports `.inactive`, which is a normal state rather than a
/// failure: no Private API, no tunnel configured.
package protocol GatedService: Service {
  func canRun() async -> Bool
}

/// Opt-in: a RUNNING service with something to do when a permission it declares is granted.
///
/// A service whose `.required` permission was missing has no instance, and the registry starts
/// it when the grant arrives without asking anything of it. This is the other half: a service
/// that runs without a `.recommended` permission, in a reduced form, cannot notice by itself
/// that the reduced form has ended. `ServiceRegistry.permissionsGranted(_:)` calls this in the
/// service's lane, so it never overlaps a start or a stop.
///
/// Added for what a built-in needs: `ContactsService`, whose index stays empty until Contacts is granted. Not a
/// manifest field and no new entitlement, but it is vocabulary a plugin would speak.
package protocol PermissionRespondingService: Service {
  func permissionGranted(_ id: PermissionID) async
}

/// Identifier for a macOS permission.
///
/// Defined here rather than in BBSystem, with every identifier a built-in manifest names, so
/// a manifest can declare a permission without linking the AppKit-bound layer that probes
/// it. Deliberately open rather than an enum: a third-party manifest arriving as JSON can
/// name one this binary has never heard of without failing to parse.
package struct PermissionID: Hashable, Sendable, RawRepresentable, CustomStringConvertible,
  Codable
{
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }

  package static let fullDiskAccess = PermissionID("full-disk-access")
  package static let automationMessages = PermissionID("automation-messages")
  package static let contacts = PermissionID("contacts")
  package static let notifications = PermissionID("notifications")
  /// Read-only, and not a permission the app can request: it is a Recovery-mode setting.
  /// Modeled as one anyway so the Private API's requirement is expressed the same way as
  /// every other prerequisite rather than as a special case.
  package static let systemIntegrityProtection = PermissionID("sip-disabled")
}

/// How much a permission matters to whoever declares it.
///
/// Lives here rather than in BBSystem for the same reason `PermissionID` does: a manifest is
/// pure data and must be expressible without the layer that probes the system. BBSystem's
/// app-wide `Permission` catalog uses this same type.
package enum PermissionRequirement: Sendable, Equatable, Hashable, Codable {
  case required
  case recommended
  /// Required only for a named feature, which is what the user is told.
  case feature(String)

  package var isRequired: Bool {
    if case .required = self { return true }
    return false
  }
}
