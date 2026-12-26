//  MCPExposure
//  Where a request to the MCP route came from, and whether the route may answer it.
//
//  The listener serves the whole API on whatever `bind_address` says, and every bundled
//  connection method reaches it OVER LOOPBACK: a request through a tunnel arrives from
//  `127.0.0.1` exactly as one from an assistant on this Mac does. So "is the peer loopback"
//  cannot answer "is this caller on this Mac", and the classification below fails closed: a
//  loopback peer is this Mac only when nothing about the request says a proxy carried it.
//
//  Two readers. The router refuses a request the operator's exposure setting does not admit,
//  before the credential is read. And the caller's reach travels with the request, because a
//  request from beyond the local network may send only to the chats its token lists.
//
//  See `docs/AUTH.md`.

import Foundation

/// The operator's choice of who may reach the MCP route.
///
/// The raw values are what the service's setting stores.
package enum MCPExposure: String, Sendable, CaseIterable, Codable {
  /// Processes on this Mac. The default.
  case thisMac = "local"
  /// Plus the private and link-local ranges.
  case localNetwork = "lan"
  /// Anything that reaches the listener, tunnels included.
  case anywhere = "api"

  /// What the stored field says, for every reader of it: the endpoint, the app and the
  /// command line. This Mac only for a value that is unset or is not one of the three, so a
  /// value nobody can read admits nobody from outside.
  package init(stored: String?) {
    self = stored.flatMap(MCPExposure.init(rawValue:)) ?? .thisMac
  }

  /// The widest reach this setting admits.
  private var widestAdmitted: MCPReach {
    switch self {
    case .thisMac: .thisMac
    case .localNetwork: .localNetwork
    case .anywhere: .remote
    }
  }

  package func admits(_ reach: MCPReach) -> Bool { reach <= widestAdmitted }

  /// What choosing `anywhere` costs, said once by whatever made the choice: the app when
  /// the field is set there, the command line when a `--set` does it. One sentence here, so
  /// the two cannot describe the risk differently.
  package static let anywhereWarning =
    "A leaked access token now works from anywhere the API is reachable, until you revoke "
    + "it. A request from beyond your local network may send only to the chats on its "
    + "token's allowlist, and a token with no allowlist cannot send from there at all."
}

/// Where one request came from, narrowest first.
package enum MCPReach: Int, Sendable, Comparable, CaseIterable {
  /// A process on this Mac, with no sign of a proxy.
  case thisMac
  /// A direct connection from a private or link-local address.
  case localNetwork
  /// Anything else: a public address, a tunnel, or a caller that could not be placed.
  case remote

  package static func < (lhs: MCPReach, rhs: MCPReach) -> Bool { lhs.rawValue < rhs.rawValue }

  /// Whether the request came from beyond the local network, which is what
  /// `MCPExposure.localNetwork` refuses. A remote request may send only to the chats on its
  /// token's allowlist, and with no allowlist may not send at all.
  package var isRemote: Bool { self == .remote }

  /// Places a request.
  ///
  /// - Parameters:
  ///   - peerAddress: the connection's peer, which a caller cannot choose.
  ///   - identity: what access control resolved, which names the client behind a TRUSTED
  ///     proxy and the peer otherwise.
  ///   - headers: the request's headers. Only their names are read.
  ///   - authority: the request's `Host` (`:authority`), with or without a port.
  package static func classify(
    peerAddress: String?, identity: ClientIdentity, headers: [String: String], authority: String?
  ) -> MCPReach {
    guard let peerAddress, !peerAddress.isEmpty else { return .remote }
    let peer = ProxyTrustPolicy.normalize(peerAddress)

    if isLoopback(peer) {
      // Loopback is where an assistant on this Mac connects from, and where every tunnel
      // does. Any sign of a proxy makes it remote, whatever a forwarding header claims: what
      // each tunnel writes into one is its own business, and a header naming a private
      // address must not be able to turn a request from the internet into a local one.
      guard !carriesProxyHeader(headers), let authority, isLoopbackAuthority(authority) else {
        return .remote
      }
      return .thisMac
    }

    // A direct connection, or one through a proxy the operator configured as trusted, whose
    // forwarding header access control has already resolved by its own rule.
    guard case .address(let resolved) = identity else { return .remote }
    // The peer itself, although a proxy carried the request: a proxy nobody configured as
    // trusted, so its forwarding header was not believed and the caller behind it cannot be
    // placed. A reverse proxy on the local network publishing this server is remote.
    if resolved == peer, carriesProxyHeader(headers) { return .remote }
    return isLocalNetwork(resolved) ? .localNetwork : .remote
  }

  // MARK: - Proxy headers

  /// Header names that only a proxy sets, beyond `ForwardingHeaders.names`.
  static let proxyHeaderNames: Set<String> = ["via", "true-client-ip", "cdn-loop"]

  /// Header name prefixes that only a proxy or a tunnel sets.
  static let proxyHeaderPrefixes = ["x-forwarded-", "cf-", "tailscale-", "ngrok-", "x-zrok-"]

  /// Whether any header says a proxy handled the request. Names only: a value is never
  /// believed, so it is never read.
  static func carriesProxyHeader(_ headers: [String: String]) -> Bool {
    headers.keys.contains { name in
      let lowered = name.lowercased()
      return ForwardingHeaders.names.contains(lowered) || proxyHeaderNames.contains(lowered)
        || proxyHeaderPrefixes.contains { lowered.hasPrefix($0) }
    }
  }

  // MARK: - Addresses

  static let loopbackRanges = ["127.0.0.0/8", "::1/128"]

  /// The private ranges access control offers to trust (`AccessControlService.localNetworkRanges`)
  /// and the link-local ones, which a Mac on a network with no DHCP server uses.
  static let localNetworkRanges =
    AccessControlService.localNetworkRanges.sorted() + ["169.254.0.0/16", "fe80::/10"]

  static func isLoopback(_ address: String) -> Bool {
    loopbackRanges.contains { CIDR.matches(address: address, pattern: $0) }
  }

  static func isLocalNetwork(_ address: String) -> Bool {
    isLoopback(address)
      || localNetworkRanges.contains { CIDR.matches(address: address, pattern: $0) }
  }

  /// Whether a `Host` value names this Mac's loopback: `localhost`, a `127.` address or
  /// `[::1]`, with or without a port. A tunnel that forwards the public name in `Host` is
  /// caught here even when it adds no header of its own.
  static func isLoopbackAuthority(_ authority: String) -> Bool {
    var host = authority.trimmingCharacters(in: .whitespaces).lowercased()
    if host.hasPrefix("[") {
      // A bracketed IPv6 literal, optionally followed by `:port`.
      guard let close = host.firstIndex(of: "]") else { return false }
      let rest = host[host.index(after: close)...]
      guard rest.isEmpty || Self.isPort(rest.dropFirst(), after: rest.first) else { return false }
      host = String(host[host.index(after: host.startIndex)..<close])
    } else if let colon = host.lastIndex(of: ":") {
      guard isPort(host[host.index(after: colon)...], after: ":") else { return false }
      host = String(host[..<colon])
    }
    if host == "localhost" { return true }
    return isLoopback(host)
  }

  private static func isPort(_ digits: Substring, after separator: Character?) -> Bool {
    separator == ":" && !digits.isEmpty && digits.allSatisfy(\.isASCII)
      && digits.allSatisfy(\.isNumber)
  }
}
