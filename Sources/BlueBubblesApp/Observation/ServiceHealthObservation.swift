//  ServiceHealthObservation
//  What a service's state means for the rows that show one.
//
//  The health itself is followed by `ServiceStateModel`, for the life of the server; this is
//  what the app derives from it together with the switches and the permissions: a service's
//  status line, and what the selected connection method is doing.

import BBServiceKit
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation

/// What the selected connection method is doing, for the indicator every page shows.
///
/// A connection method restarts whenever one of its settings changes and reconnects
/// whenever its tunnel drops, and both happen while the person is looking at some other
/// page. For the seconds it takes, every client is holding an address that is about to
/// change or has already stopped answering, which is worth a spinner in the corner
/// wherever they are, and worth naming, since "Reconnecting Tailscale: waiting for you
/// to sign in" is a different thing to do about than "Reconnecting Tailscale".
enum ConnectionActivity: Equatable {
  /// Connected and publishing. Nothing to show.
  case connected(method: String)
  /// Between addresses: stopping, starting, or waiting on something. `detail` is the
  /// registry's or the tunnel's own reason, empty when there is nothing more to say.
  case reconnecting(method: String, detail: String)
  /// Not running, and not going to be until somebody changes something.
  ///
  /// Distinct from `reconnecting` because the two ask opposite things of the person
  /// looking: one says wait, the other says this will not resolve on its own. Folded
  /// together, switching the HTTP API off left a spinner beside "Tailscale: a service it
  /// depends on is switched off" that never cleared, in a list whose whole promise is that
  /// it holds what is IN FLIGHT.
  case unavailable(method: String, reason: String)
  /// Gave up. The alert says why; this keeps it visible.
  case failed(method: String, reason: String)

  var method: String {
    switch self {
    case .connected(let method), .reconnecting(let method, _), .unavailable(let method, _),
      .failed(let method, _):
      method
    }
  }

  /// One line, for a tooltip or a status strip.
  var summary: String {
    switch self {
    // "Available", as Home's tile says: a tunnel connects to something, Local Network does
    // not, and what every method shares in this state is a published, reachable address.
    case .connected(let method): "\(method) is available"
    case .reconnecting(let method, let detail):
      detail.isEmpty ? "Reconnecting \(method)…" : "Reconnecting \(method): \(detail)"
    case .unavailable(let method, let reason): "\(method) is not running: \(reason)"
    case .failed(let method, let reason): "\(method) failed: \(reason)"
    }
  }

  var isInProgress: Bool {
    if case .reconnecting = self { return true }
    return false
  }
}

extension ConnectionActivity {

  /// What the selected connection method is doing, as a pure rule.
  ///
  /// Off the model because this mapping is the part that has been wrong twice and the model
  /// cannot be posed a question: `phase`, `selectedConnectionMethod` and `disabledServices`
  /// are all `private(set)`, so a test can reach this only if it does not need an `AppModel`.
  ///
  /// - Parameters:
  ///   - isSwitchedOff: this service's OWN switch, not `isEnabled`, which for an exclusive
  ///     category answers "is this the selected one" and is therefore true of the selected
  ///     method whatever its switch says.
  ///   - strandedBy: the name of a dependency that is switched off, if there is one.
  static func resolve(
    method: String,
    health: ServiceHealth,
    isSwitchedOff: Bool,
    strandedBy blocking: String?
  ) -> ConnectionActivity {
    // BOTH ASKED OF THE APP'S OWN STATE, not read out of the registry's sentence. A method
    // that is switched off, or stranded behind something that is, is stopped rather than
    // mid-restart, and stays stopped until somebody moves a switch, so neither belongs in a
    // list of work in flight.
    //
    // The registry says the same thing as `inactive(reason: .switchedOff)`, but the switch is
    // the app's own state, and the case below only separates routine reasons from the rest:
    // "switched off" is not routine, so a switched-off method would fall through to it and
    // read as a tunnel reconnecting, "Tailscale — switched off" spinning in the background
    // list for as long as it stayed off.
    if let blocking {
      return .unavailable(method: method, reason: "\(blocking) is switched off")
    }
    if isSwitchedOff {
      return .unavailable(method: method, reason: "it is switched off")
    }

    switch health.classification {
    case .working:
      return .connected(method: method)
    case .down:
      return .failed(method: method, reason: health.reason?.sentence ?? "it is not running")
    // Everything else is between addresses for the SELECTED method: on its way, waiting on
    // the person, running impaired, or a gate decline while a new selection lands. The
    // registry's own bookkeeping is not repeated at the person.
    case .underway, .needsPerson, .impaired, .off:
      let detail = health.isRoutine ? "" : health.reason?.sentence ?? ""
      return .reconnecting(method: method, detail: detail)
    }
  }
}

extension AppModel {

  /// What to say about a service, from everything the app knows about why it is not running.
  func statusLine(for manifest: ServiceManifest) -> ServiceStatusSummary.Line? {
    let health = serviceState.health(manifest.id)
    if integrations.isSelectedButOff(manifest) {
      return ServiceStatusSummary.selectedButOffLine(for: health)
    }
    return ServiceStatusSummary.line(
      for: health,
      blockedBy: integrations.disabledDependency(of: manifest)?.name,
      permissions: RequiredPermissions(isAwaiting: permissions.isAwaitingRequired(manifest))
    )
  }

  /// The selected connection method's state, or nil when there is no server to ask.
  ///
  /// Derived from the same followed health the Connection row reads, so the two never
  /// disagree. Reasons the registry uses for its own bookkeeping ("not started", "not
  /// connected") are the ordinary middle of a restart and are not repeated at the person;
  /// anything else is the tunnel explaining itself and is.
  var connectionActivity: ConnectionActivity? {
    guard phase == .running else { return nil }
    guard let selected = integrations.selectedConnectionMethod,
      let manifest = IntegrationCatalog.manifest(selected),
      let health = serviceState.health(manifest.id)
    else { return nil }
    let name = manifest.name

    return .resolve(
      method: name,
      health: health,
      isSwitchedOff: integrations.isSwitchedOff(manifest),
      strandedBy: integrations.disabledDependency(of: manifest)?.name
    )
  }
}
