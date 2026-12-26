//  MCPReachTests
//  Where a request to the MCP route came from, decided from what a caller cannot choose.
//
//  Every bundled tunnel reaches the listener over loopback, so the cases that matter are the
//  loopback ones: a request any proxy touched must never be placed on this Mac, whatever its
//  headers claim. The addresses are documentation ranges and private ranges; none is real.

import Foundation
import Testing

@testable import BBAuth

@Suite("MCP reach")
struct MCPReachTests {

  /// Access control's default: loopback is a trusted proxy, forwarding headers are honored.
  private let trust = ProxyTrustPolicy()

  private func reach(
    peer: String?, headers: [String: String] = [:], host: String? = "127.0.0.1:1234",
    trust: ProxyTrustPolicy? = nil
  ) -> MCPReach {
    let policy = trust ?? self.trust
    let forwarded = headers.first { $0.key.lowercased() == "x-forwarded-for" }?.value
    return MCPReach.classify(
      peerAddress: peer,
      identity: policy.resolve(peerAddress: peer, forwardedFor: forwarded),
      headers: headers, authority: host)
  }

  // MARK: - This Mac

  @Test(
    "A loopback peer with a loopback Host and no proxy header is this Mac",
    arguments: [
      ("127.0.0.1", "127.0.0.1:1234"), ("127.0.0.1", "localhost:1234"),
      ("127.0.0.1", "localhost"), ("::1", "[::1]:1234"), ("::1", "[::1]"),
      ("::ffff:127.0.0.1", "127.0.0.1"), ("127.0.0.1", "LOCALHOST:1234"),
      ("127.0.0.53", "127.0.0.53:80"),
    ])
  func thisMac(peer: String, host: String) {
    #expect(reach(peer: peer, host: host) == .thisMac)
  }

  @Test(
    "A loopback peer carrying any header a proxy sets is remote",
    arguments: [
      "X-Forwarded-For", "x-forwarded-for", "X-Real-IP", "Forwarded", "X-Forwarded-Host",
      "X-Forwarded-Proto", "X-Forwarded-Port", "CF-Connecting-IP", "CF-Ray", "Cf-Visitor",
      "True-Client-IP", "Tailscale-User-Login", "Tailscale-Funnel-Request", "Ngrok-Trace-Id",
      "X-Zrok-Share", "Via", "CDN-Loop",
    ])
  func proxyHeaderMakesLoopbackRemote(header: String) {
    // A private address in the value, which must buy nothing: the value is never read.
    #expect(reach(peer: "127.0.0.1", headers: [header: "192.168.1.20"]) == .remote)
  }

  @Test("Every header access control believes is one of the headers that mark a proxy")
  func forwardingHeadersAreCovered() {
    for name in ForwardingHeaders.names {
      #expect(MCPReach.carriesProxyHeader([name: "x"]), "\(name) is not treated as a proxy's")
    }
  }

  @Test(
    "A loopback peer whose Host names anything but loopback is remote",
    arguments: [
      "example.trycloudflare.com", "example.ngrok.app:443", "192.168.1.5:1234", "mac.local:1234",
      "localhost.example.com", "127.0.0.1.example.com", "127.0.0.1:port", "[::1", "", " ",
      "localhost:1234:5", "0.0.0.0:1234",
    ])
  func foreignHostMakesLoopbackRemote(host: String) {
    #expect(reach(peer: "127.0.0.1", host: host) == .remote)
  }

  @Test("A loopback peer with no Host at all is remote")
  func missingHostIsRemote() {
    #expect(reach(peer: "127.0.0.1", host: nil) == .remote)
  }

  @Test("Ordinary request headers do not mark a proxy")
  func ordinaryHeadersAreNotProxySigns() {
    let headers = [
      "Authorization": "Bearer x", "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream", "User-Agent": "claude-code/2",
      "MCP-Protocol-Version": "2025-11-25", "Mcp-Method": "tools/list", "Mcp-Name": "x",
      "Content-Length": "2", "Accept-Encoding": "gzip", "Connection": "keep-alive",
    ]
    #expect(reach(peer: "127.0.0.1", headers: headers) == .thisMac)
  }

  // MARK: - The local network

  @Test(
    "A direct connection from a private or link-local address is the local network",
    arguments: [
      "192.168.1.20", "10.0.0.7", "172.16.4.1", "172.31.255.254", "169.254.10.10",
      "fd12:3456:789a::1", "fe80::1%en0", "::ffff:192.168.1.20",
    ])
  func localNetwork(peer: String) {
    #expect(reach(peer: peer, host: "192.168.1.5:1234") == .localNetwork)
  }

  @Test(
    "A direct connection from anywhere else is remote",
    arguments: [
      "203.0.113.9", "198.51.100.10", "172.32.0.1", "100.64.0.5", "2001:db8::1", "not-an-address",
    ])
  func publicPeerIsRemote(peer: String) {
    #expect(reach(peer: peer, host: "203.0.113.1:1234") == .remote)
  }

  @Test("No peer address is remote")
  func unknownPeerIsRemote() {
    #expect(reach(peer: nil) == .remote)
    #expect(reach(peer: "") == .remote)
  }

  @Test("A local-network peer that carries a proxy's header, and is not trusted, is remote")
  func untrustedLocalProxyIsRemote() {
    // A reverse proxy on the LAN that nobody listed under trusted proxies: the caller behind
    // it could be anyone.
    #expect(
      reach(peer: "192.168.1.2", headers: ["X-Forwarded-For": "192.168.1.20"]) == .remote)
  }

  @Test("A trusted proxy on the local network is placed by the client it names")
  func trustedLocalProxyIsResolved() {
    let trust = ProxyTrustPolicy(trustedProxies: ["192.168.1.2"])
    #expect(
      reach(peer: "192.168.1.2", headers: ["X-Forwarded-For": "192.168.1.20"], trust: trust)
        == .localNetwork)
    #expect(
      reach(peer: "192.168.1.2", headers: ["X-Forwarded-For": "203.0.113.9"], trust: trust)
        == .remote)
    // It forwarded nothing, so nobody is named.
    #expect(reach(peer: "192.168.1.2", trust: trust) == .remote)
  }

  // MARK: - The setting

  @Test("Each exposure admits its own reach and everything narrower")
  func exposureAdmits() {
    #expect(MCPExposure.thisMac.admits(.thisMac))
    #expect(!MCPExposure.thisMac.admits(.localNetwork))
    #expect(!MCPExposure.thisMac.admits(.remote))

    #expect(MCPExposure.localNetwork.admits(.thisMac))
    #expect(MCPExposure.localNetwork.admits(.localNetwork))
    #expect(!MCPExposure.localNetwork.admits(.remote))

    for reach in MCPReach.allCases { #expect(MCPExposure.anywhere.admits(reach)) }
  }

  @Test("Remote is exactly what the local-network setting refuses")
  func remoteIsWhatTheLocalNetworkRefuses() {
    for reach in MCPReach.allCases {
      #expect(reach.isRemote == !MCPExposure.localNetwork.admits(reach))
    }
  }

  @Test("The stored values are the setting's, and there are three")
  func storedValues() {
    #expect(MCPExposure.allCases.map(\.rawValue) == ["local", "lan", "api"])
  }
}
