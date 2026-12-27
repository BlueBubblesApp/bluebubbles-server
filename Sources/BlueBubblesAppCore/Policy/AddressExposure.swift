//  AddressExposure
//  Whether the address clients are given carries the password and the messages in plain text
//  across the internet.
//
//  Every request carries the server password, so an `http://` address that a phone reaches
//  over the internet hands the password, and every message, to anything on the path. The same
//  scheme on the home network, on this Mac, or across a Tailscale tailnet (whose traffic
//  WireGuard already encrypts) is the ordinary local setup, and a warning there would be one
//  people learn to ignore. So the warning is for plain HTTP to an address outside those, which
//  is what a dynamic-DNS name or a public IP with a forwarded port gives.
//
//  Decided on the host as written, without a DNS lookup: a name could resolve anywhere, and
//  one that is not recognizably local is treated as reaching the internet, because that is
//  the case a wrong guess costs.

import Foundation

package enum AddressExposure: Equatable, Sendable {
  /// `https://`, or nothing to judge.
  case encrypted
  /// Plain HTTP that stays on this Mac, the local network or a tailnet.
  case plainLocal
  /// Plain HTTP to an address a phone reaches over the internet.
  case plainOverInternet

  package static func of(_ address: String) -> AddressExposure {
    guard let components = URLComponents(string: address),
      components.scheme?.lowercased() == "http",
      let host = components.host?.lowercased(), !host.isEmpty
    else { return .encrypted }
    return isLocal(host) ? .plainLocal : .plainOverInternet
  }

  /// What the Home card says under the address, or nil for nothing to warn about.
  package var warning: String? {
    guard self == .plainOverInternet else { return nil }
    return "This address is plain HTTP, so your password and messages cross the internet "
      + "unencrypted, readable by anyone on the way. Use a connection method that gives an "
      + "HTTPS address, or add a certificate on the HTTP settings."
  }

  // MARK: - Hosts

  private static func isLocal(_ rawHost: String) -> Bool {
    let host = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if host == "localhost" || host.hasSuffix(".local") || host.hasSuffix(".ts.net") {
      return true
    }
    if let octets = ipv4(host) { return isLocal(octets) }
    if host.contains(":") { return isLocalIPv6(host) }
    return false
  }

  private static func ipv4(_ host: String) -> [Int]? {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return nil }
    let octets = parts.compactMap { Int($0) }.filter { (0...255).contains($0) }
    return octets.count == 4 ? octets : nil
  }

  /// Loopback, the three private ranges, link-local, and the shared range (100.64.0.0/10)
  /// that Tailscale numbers a tailnet from.
  private static func isLocal(_ octets: [Int]) -> Bool {
    switch (octets[0], octets[1]) {
    case (127, _), (10, _), (192, 168), (169, 254): true
    case (172, 16...31): true
    case (100, 64...127): true
    default: false
    }
  }

  /// Loopback, unique local (fc00::/7) and link-local (fe80::/10).
  private static func isLocalIPv6(_ host: String) -> Bool {
    if host == "::1" { return true }
    guard let first = host.split(separator: ":").first, let word = UInt16(first, radix: 16)
    else { return false }
    return word & 0xFE00 == 0xFC00 || word & 0xFFC0 == 0xFE80
  }
}
