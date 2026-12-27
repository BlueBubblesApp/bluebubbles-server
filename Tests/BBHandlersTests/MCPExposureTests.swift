//  MCPExposureTests
//  Who may reach the MCP route at all, driven through the real router.
//
//  The test client connects over loopback, which is exactly how every bundled tunnel reaches
//  the listener, so these are the cases that matter in the field: a loopback connection that
//  any proxy carried must meet the answer an unmounted path gives, before its token is read
//  and without being counted. A peer that is not loopback cannot be produced against a
//  listener on 127.0.0.1; those placements are `MCPReachTests`.
//
//  The header sets below are the forwarding headers by name. What each connection method's
//  own program adds has not been recorded from a run of it.

import BBAuth
import BBHTTPAPI
import BBHandlers
import BBTestHTTP
import Foundation
import Testing

@Suite("MCP route exposure", .serialized)
struct MCPExposureTests {

  /// What the router answers for a path it does not have, to compare a refusal against.
  private func unmounted(port: Int) async throws -> TestHTTPServer.Reply {
    try await TestHTTPServer.send(
      port: port, method: "POST", path: "/api/v2/mcp-not-here", body: Data("{}".utf8))
  }

  /// The headers a caller could use to tell two answers apart. `date` moves on its own.
  private func comparable(_ reply: TestHTTPServer.Reply) -> [String: String] {
    reply.headers.filter { $0.key != "date" }
  }

  @Test("This Mac only: a plain loopback request is served")
  func thisMacServesLoopback() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      let status10 = try await fixture.status(port: port, token: minted.token)
      #expect(status10 == 200)
    }
    #expect(await fixture.endpoint.arrivals.first?.caller.reach == .thisMac)
  }

  @Test(
    "This Mac only: a request carrying a forwarding header meets the unmounted 404",
    arguments: [
      "X-Forwarded-For", "X-Real-IP", "Forwarded", "X-Forwarded-Host", "X-Forwarded-Proto",
      "CF-Connecting-IP", "True-Client-IP", "Tailscale-User-Login", "Ngrok-Trace-Id", "Via",
    ])
  func forwardingHeaderIsRefused(header: String) async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      let missing = try await unmounted(port: port)
      #expect(missing.status == 404)

      // With a VALID token: the refusal comes before the credential, so a good token buys
      // nothing and a bad one is never counted.
      let good = try await fixture.post(
        port: port, token: minted.token, headers: [header: "192.168.1.20"])
      let bad = try await fixture.post(
        port: port, token: "wrong", headers: [header: "192.168.1.20"])
      let none = try await fixture.post(port: port, headers: [header: "192.168.1.20"])
      for reply in [good, bad, none] {
        #expect(reply.status == 404)
        #expect(reply.data == missing.data)
        #expect(comparable(reply) == comparable(missing))
        #expect(reply.headers["www-authenticate"] == nil)
      }
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
    #expect(await fixture.accessControl.failures().isEmpty)
    #expect(fixture.auditor.recorded.isEmpty)
  }

  @Test("This Mac only: a Host that is not loopback meets the unmounted 404")
  func foreignHostIsRefused() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      let reply = try await fixture.post(
        port: port, token: minted.token, headers: ["Host": "example.trycloudflare.com"])
      #expect(reply.status == 404)
      let missing = try await unmounted(port: port)
      #expect(reply.data == missing.data)
      // `localhost` is this Mac under another name.
      let named = try await fixture.post(
        port: port, token: minted.token, headers: ["Host": "localhost:\(port)"])
      #expect(named.status == 200)
    }
    #expect(await fixture.endpoint.arrivals.count == 1)
    #expect(await fixture.accessControl.failures().isEmpty)
  }

  @Test("This Mac only: GET and DELETE are refused the same way")
  func otherMethodsAreRefusedToo() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      for method in ["GET", "DELETE"] {
        let reply = try await fixture.send(
          port: port, method: method, token: minted.token,
          headers: ["X-Forwarded-For": "203.0.113.9"])
        #expect(reply.status == 404)
        #expect(reply.headers["allow"] == nil)
      }
    }
  }

  @Test("The local network: a loopback request a proxy carried is still refused")
  func localNetworkRefusesProxiedLoopback() async throws {
    let fixture = try MCPRouteFixture(exposure: .localNetwork)
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      // A private address in the header, which is what a spoofing caller would send.
      let proxied = try await fixture.post(
        port: port, token: minted.token, headers: ["X-Forwarded-For": "192.168.1.20"])
      #expect(proxied.status == 404)
      let status11 = try await fixture.status(port: port, token: minted.token)
      #expect(status11 == 200)
    }
    #expect(await fixture.endpoint.arrivals.map(\.caller.reach) == [.thisMac])
  }

  @Test("Wherever the API is reachable: a proxied request is served, and known as remote")
  func anywhereServesAndMarksRemote() async throws {
    let fixture = try MCPRouteFixture(exposure: .anywhere)
    let minted = try await fixture.clients.create(name: "Assistant", grants: [.send])
    try await fixture.run { port in
      let proxied = try await fixture.post(
        port: port, token: minted.token, headers: ["X-Forwarded-For": "203.0.113.9"])
      #expect(proxied.status == 200)
      let status12 = try await fixture.status(port: port, token: minted.token)
      #expect(status12 == 200)
      // The token is still required: exposure widens who may ask, never who is answered.
      let stranger = try await fixture.post(port: port, headers: ["X-Forwarded-For": "203.0.113.9"])
      #expect(stranger.status == 401)
    }
    let reaches = await fixture.endpoint.arrivals.map(\.caller.reach)
    #expect(reaches == [.remote, .thisMac])
    #expect(reaches.map(\.isRemote) == [true, false])
  }

  @Test("The setting applies live, with no restart")
  func exposureAppliesLive() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      let headers = ["X-Forwarded-For": "203.0.113.9"]
      let status13 = try await fixture.status(port: port, token: minted.token, headers: headers)
      #expect(status13 == 404)
      fixture.exposure.set(.anywhere)
      let status14 = try await fixture.status(port: port, token: minted.token, headers: headers)
      #expect(status14 == 200)
      fixture.exposure.set(.thisMac)
      let status15 = try await fixture.status(port: port, token: minted.token, headers: headers)
      #expect(status15 == 404)
    }
  }

  @Test("A blocked caller is refused as blocked, whatever its reach")
  func admissionComesFirst() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    await fixture.accessControl.blockPermanently(address: "127.0.0.1", reason: "test")
    try await fixture.run { port in
      let reply = try await fixture.post(port: port, headers: ["X-Forwarded-For": "203.0.113.9"])
      #expect(reply.status == 401)
    }
  }

  @Test("No other route is touched: a forwarding header changes nothing on v1")
  func otherRoutesAreUnaffected() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    try await fixture.run { port in
      let reply = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping?password=\(MCPRouteFixture.password)",
        headers: ["X-Forwarded-For": "203.0.113.9", "Origin": "https://example.com"])
      #expect(reply.status == 200)
    }
  }
}
