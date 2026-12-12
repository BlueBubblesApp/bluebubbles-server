//  ProxyProviding
//  The tunnels, behind one protocol.
//
//  Six connection methods, and what they have in common is small: produce a URL, report when
//  it changes, and report when it goes. That is the protocol. How each one does it (a managed
//  daemon, a CLI, a LAN address, a dynamic-DNS name) stays behind it.
//
//  **A provider reports; it does not recover.** A tunnel that drops tells its observer and
//  stops there: `TunnelSupervisor` decides when to try again, on the one pace every failure of
//  a connection method shares. A provider with a reconnect loop of its own is a second retry
//  layer, and two layers that do not know about each other tear each other down.
//
//  See `.claude/docs/performance.md`.

import BBCore
import BBServiceKit
import Foundation
import Logging

package enum ProxyError: BBError, Equatable {
  case notConfigured(String)
  case tunnelFailed(reason: String)
  case addressUnavailable
  /// The provider is up and still working (signing in, waiting on a person, applying a
  /// configuration) and will report the address through `ProxyObserver.addressChanged`
  /// when it has one. Anything a person has to do is reported through
  /// `ProxyObserver.attentionRequired` as it comes up.
  ///
  /// Not a failure. `TunnelSupervisor` holds the provider as pending rather than retrying it,
  /// which is what keeps the daemon running, and with it the link the person was just sent. It also keeps a slow first start from holding every
  /// service behind it in the registry's start order. `reason` is the health report's one
  /// line until something more specific arrives.
  case pending(reason: String)
}

/// A step only a person can take, described for the notification that asks them to.
///
/// Generic on purpose: a provider says what it needs and where, and the SERVICE turns that
/// into an alert the same way for every connection method. That is what lets a third-party
/// tunnel with a browser sign-in be expressible at all.
package struct ProxyAttention: Sendable, Equatable {
  package let title: String
  package let body: String
  /// Where to go to take the step, when there is somewhere.
  package let link: URL?
  /// Distinguishes one step from another for deduplication. A step whose link changes
  /// (a fresh sign-in link after a daemon restart) is a different key, so the old text
  /// is not what the person keeps seeing.
  package let key: String
  /// One line for a health report.
  package let summary: String

  package init(title: String, body: String, link: URL?, key: String, summary: String) {
    self.title = title
    self.body = body
    self.link = link
    self.key = key
    self.summary = summary
  }
}

/// How a provider reports things that happen AFTER `connect()` has returned.
///
/// `connect()` throwing covers a tunnel that never came up. It says nothing about the far more
/// common case: one that came up, served for a while, and then died. A quick tunnel that dies
/// comes back with a DIFFERENT `trycloudflare.com` address, so there is no way to recover from
/// it silently: the address has to be published again, or every client is holding a URL that
/// resolves to nothing.
package struct ProxyObserver: Sendable {
  /// A new address, published on its own initiative rather than in reply to `connect()`.
  package let addressChanged: @Sendable (String) async -> Void
  /// The provider cannot go on until a person does something. See `ProxyAttention`.
  package let attentionRequired: @Sendable (ProxyAttention) async -> Void
  /// The tunnel went down on its own. Carries what happened, as a sentence for the log and
  /// for the notice raised if the outage lasts. The provider does nothing more: the address
  /// is gone, and whoever installed this observer decides whether and when to connect again.
  package let disconnected: @Sendable (String) async -> Void

  package init(
    addressChanged: @escaping @Sendable (String) async -> Void = { _ in },
    attentionRequired: @escaping @Sendable (ProxyAttention) async -> Void = { _ in },
    disconnected: @escaping @Sendable (String) async -> Void = { _ in }
  ) {
    self.addressChanged = addressChanged
    self.attentionRequired = attentionRequired
    self.disconnected = disconnected
  }
}

/// A tunnel, or something that stands in for one.
package protocol ProxyProviding: Actor {
  /// Which connection method this is, as its service identifier.
  ///
  /// A `ServiceIdentifier` rather than a closed enum, and the difference is the whole
  /// extensibility claim. The composition root says a third-party tunnel "joins a category
  /// rather than adding a case to an enum", which was true of the service layer and false
  /// one level down, because this required a ProxyKind enum, and it had six cases. It is
  /// only ever read for its short name in logs and diagnostics; nothing branches on it.
  nonisolated var identifier: ServiceIdentifier { get }
  /// Whether this provider needs periodic restarts to stay alive.
  nonisolated var requiresRefresh: Bool { get }

  var currentAddress: String? { get }
  func connect() async throws -> String
  func disconnect() async

  /// The network settled after moving: a new lease, a different network, a VPN.
  ///
  /// Defaulted to a no-op, and a tunnel should leave it so: its address belongs to its
  /// provider, and it reconnects on its own. It is for a provider whose address is derived
  /// from this Mac's own, which reports a new one through `ProxyObserver.addressChanged`.
  func networkChanged() async

  /// Installs the observer this provider reports back through.
  ///
  /// Defaulted to a no-op: `LANProxy` and `DynamicDNSProxy` publish an address that cannot
  /// change behind their backs, so there is nothing for them to report and nothing for them
  /// to implement.
  func observe(_ observer: ProxyObserver) async
}

extension ProxyProviding {
  package nonisolated var requiresRefresh: Bool { false }
  package var isConnected: Bool { get async { currentAddress != nil } }
  package func observe(_ observer: ProxyObserver) async {}
  package func networkChanged() async {}
}

// MARK: - Refresh policy

/// When a tunnel whose sessions expire is restarted.
///
/// ngrok's free tier ends a session after some hours, so a provider that declares
/// `requiresRefresh` is restarted on a seven-hour timer. Restarting mid-download would
/// truncate an attachment transfer, so it waits for the server to be idle first: up to ten
/// minutes, then restarts anyway. A restart that does not bring the tunnel back is retried on
/// `ProxyRetryPace`, like any other failure, because the old session is already gone by then.
package struct RefreshPolicy: Sendable {
  /// Seven hours: comfortably inside ngrok's free-tier session limit, which is the whole
  /// constraint. The reference picked the same number for the same reason.
  package let interval: Duration
  /// A connection more recent than this means the server is in use.
  package let idleThreshold: Duration
  /// How long to keep waiting for idle before restarting anyway. An attachment download
  /// should not be interrupted; an indefinitely busy server should not keep a dead tunnel.
  package let maximumWait: Duration
  package let pollInterval: Duration

  package init(
    interval: Duration = .seconds(7 * 60 * 60),
    idleThreshold: Duration = .seconds(120),
    maximumWait: Duration = .seconds(600),
    pollInterval: Duration = .seconds(30)
  ) {
    self.interval = interval
    self.idleThreshold = idleThreshold
    self.maximumWait = maximumWait
    self.pollInterval = pollInterval
  }

  package static let `default` = RefreshPolicy()

  /// Whether a restart would interrupt something.
  package func isIdle(lastConnectionAt: Date?, now: Date = Date()) -> Bool {
    guard let lastConnectionAt else { return true }
    return now.timeIntervalSince(lastConnectionAt) > idleThreshold.seconds
  }
}

extension ProxyError {
  package var code: String {
    switch self {
    case .notConfigured: "proxy.not_configured"
    case .tunnelFailed: "proxy.tunnel_failed"
    case .addressUnavailable: "proxy.address_unavailable"
    case .pending: "proxy.pending"
    }
  }

  package var domain: Subsystem { .proxy }

  package var title: String {
    switch self {
    case .notConfigured: "This connection method is not configured"
    case .tunnelFailed, .addressUnavailable: "Could not open the tunnel"
    case .pending: "The connection is still coming up"
    }
  }

  package var body: String {
    switch self {
    case .notConfigured(let detail): detail
    case .tunnelFailed(let reason): reason
    case .addressUnavailable:
      "The tunnel started but never reported an address, so clients have nowhere to connect."
    case .pending(let reason): reason
    }
  }
}
