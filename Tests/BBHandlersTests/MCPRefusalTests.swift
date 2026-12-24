//  MCPRefusalTests
//  Every refusal on the MCP route is reported to the token registry, with its reason, through
//  the real router.
//
//  The app's connect panel follows `MCPClientRegistry.refusals()` to tell a person why an
//  assistant cannot connect. Each reason is asserted beside the answer the route gave, so a
//  report that changed the answer would fail here too, and a request that is served, or that
//  is refused on another route, must report nothing.

import BBAuth
import BBCore
import BBHTTPAPI
import BBHandlers
import BBTestHTTP
import Foundation
import Testing

@Suite("MCP route refusals", .serialized)
struct MCPRefusalTests {

  /// The newest refusal `stream` holds, or nil when none comes within `wait`. A refusal is
  /// reported before the answer is sent, so one owed is already there; nil ends the stream.
  private static func next(
    _ stream: AsyncStream<MCPRefusal>, wait: Duration = .seconds(5)
  ) async -> MCPRefusal? {
    try? await withTimeout(wait) {
      var iterator = stream.makeAsyncIterator()
      return await iterator.next()
    }
  }

  /// Well formed, and not a token this server issued.
  private static let stranger = "bbmcp_" + String(repeating: "A", count: 43)

  /// Nothing reported, waited for long enough that a report would have been seen.
  private static func nothing(_ stream: AsyncStream<MCPRefusal>) async -> Bool {
    await next(stream, wait: .milliseconds(200)) == nil
  }

  @Test("A blocked caller is reported on the MCP route, and on no other")
  func blocked() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    await fixture.accessControl.blockPermanently(address: "127.0.0.1", reason: "test")

    try await fixture.run { port in
      let elsewhere = fixture.clients.refusals()
      let ping = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping?password=\(MCPRouteFixture.password)")
      #expect(ping.status == 401)
      #expect(await Self.nothing(elsewhere))

      let refusals = fixture.clients.refusals()
      let status = try await fixture.status(port: port, token: minted.token)
      #expect(status == 401)
      let refusal = await Self.next(refusals)
      #expect(refusal?.reason == .blocked)
      // Before the token is read, so it names no row even though the token is good.
      #expect(refusal?.clientID == nil)
    }
  }

  @Test("A caller beyond Reachable From is reported as not reachable")
  func notReachable() async throws {
    let fixture = try MCPRouteFixture(exposure: .thisMac)
    let minted = try await fixture.clients.create(name: "Assistant")
    let refusals = fixture.clients.refusals()

    try await fixture.run { port in
      let status = try await fixture.status(
        port: port, token: minted.token, headers: ["X-Forwarded-For": "203.0.113.9"])
      #expect(status == 404)
    }
    let refusal = await Self.next(refusals)
    #expect(refusal?.reason == .notReachable)
    #expect(refusal?.clientID == nil)
  }

  @Test("A request from a web page is reported as one")
  func fromWebPage() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    let refusals = fixture.clients.refusals()

    try await fixture.run { port in
      let status = try await fixture.status(
        port: port, token: minted.token, headers: ["Origin": "https://example.com"])
      #expect(status == 403)
    }
    let refusal = await Self.next(refusals)
    #expect(refusal?.reason == .fromWebPage)
    #expect(refusal?.clientID == nil)
  }

  @Test("A refused stdio bridge is reported before its token is read, and is not a use")
  func stdioBridgeOff() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Claude Desktop")
    let marked = [MCPStdioBridgeMarker.header: MCPStdioBridgeMarker.value]

    try await fixture.run { port in
      let refusals = fixture.clients.refusals()
      let refused = try await fixture.post(port: port, token: minted.token, headers: marked)
      #expect(refused.status == 403)
      #expect(String(decoding: refused.data, as: UTF8.self).contains("Allow Claude Desktop"))
      let refusal = await Self.next(refusals)
      #expect(refusal?.reason == .stdioBridgeOff)
      #expect(refusal?.clientID == nil, "the token was read, so the switch is not first")
      // A refusal counted as a use reads as "connected" in the app.
      #expect(try await fixture.clients.client(id: minted.client.id)?.lastUsedAt == nil)

      // The switch is about the bridge: a client that is not it is served.
      let plain = try await fixture.status(port: port, token: minted.token)
      #expect(plain == 200)

      // Read per request: switching it on serves the next one.
      fixture.allowsStdioBridge.set(true)
      let served = fixture.clients.refusals()
      let allowed = try await fixture.status(port: port, token: minted.token, headers: marked)
      #expect(allowed == 200)
      #expect(await Self.nothing(served))
    }
  }

  @Test("No token, and a token no row matches, are each reported without a row")
  func missingAndUnknown() async throws {
    let fixture = try MCPRouteFixture()
    _ = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      let missing = fixture.clients.refusals()
      let status = try await fixture.status(port: port)
      #expect(status == 401)
      #expect(await Self.next(missing) == MCPRefusal(reason: .tokenMissing, at: fixture.clock.now))

      let unknown = fixture.clients.refusals()
      let unknownStatus = try await fixture.status(port: port, token: Self.stranger)
      #expect(unknownStatus == 401)
      #expect(await Self.next(unknown) == MCPRefusal(reason: .tokenUnknown, at: fixture.clock.now))
    }
  }

  @Test("A revoked token and an expired one are each reported with the token's row")
  func revokedAndExpired() async throws {
    let fixture = try MCPRouteFixture()
    let revocable = try await fixture.clients.create(name: "Revocable")
    let brief = try await fixture.clients.create(name: "Brief", lifetime: .days(1))
    try await fixture.clients.revoke(id: revocable.client.id)

    try await fixture.run { port in
      let revoked = fixture.clients.refusals()
      let status = try await fixture.status(port: port, token: revocable.token)
      #expect(status == 401)
      let first = await Self.next(revoked)
      #expect(first?.reason == .tokenRevoked)
      #expect(first?.clientID == revocable.client.id)

      fixture.clock.advance(by: 86_400)
      let expired = fixture.clients.refusals()
      let expiredStatus = try await fixture.status(port: port, token: brief.token)
      #expect(expiredStatus == 401)
      let second = await Self.next(expired)
      #expect(second?.reason == .tokenExpired)
      #expect(second?.clientID == brief.client.id)
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("A request that is served reports nothing")
  func servedReportsNothing() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    let refusals = fixture.clients.refusals()

    try await fixture.run { port in
      let status = try await fixture.status(port: port, token: minted.token)
      #expect(status == 200)
    }
    #expect(await Self.nothing(refusals))
  }
}
