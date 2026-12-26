//  MCPOriginTests
//  No web page may use the MCP route, and none may read an answer from it.
//
//  A request with an `Origin` header was sent by a browser on a page's behalf, and no MCP
//  client is a page. The route refuses it before the token is read, and the path carries no
//  CORS header at all, so even a response a page somehow provoked is one the browser will not
//  hand it. Everywhere else the server's CORS answer is what it has always been, which is the
//  half of this that protects existing clients.

import BBAuth
import BBHTTPAPI
import BBHandlers
import BBTestHTTP
import Foundation
import Testing

@Suite("MCP route and browsers", .serialized)
struct MCPOriginTests {

  private static func corsHeaders(_ reply: TestHTTPServer.Reply) -> [String] {
    reply.headers.keys.filter { $0.hasPrefix("access-control-") }.sorted()
  }

  @Test(
    "Any Origin is refused with 403, valid token or not",
    arguments: ["https://example.com", "http://localhost:3000", "http://127.0.0.1:1234", "null"])
  func originIsRefused(origin: String) async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      let withToken = try await fixture.post(
        port: port, token: minted.token, headers: ["Origin": origin])
      let withWrongToken = try await fixture.post(
        port: port, token: "wrong", headers: ["Origin": origin])
      let without = try await fixture.post(port: port, headers: ["Origin": origin])
      for reply in [withToken, withWrongToken, without] {
        #expect(reply.status == 403)
        #expect(Self.corsHeaders(reply).isEmpty)
      }
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
    // Before the credential: the wrong token was never judged.
    #expect(await fixture.accessControl.failures().isEmpty)
  }

  @Test("The MCP path carries no CORS header on any answer")
  func noCORSHeaders() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      let served = try await fixture.post(port: port, token: minted.token)
      #expect(served.status == 200)
      #expect(Self.corsHeaders(served).isEmpty)

      let unauthorized = try await fixture.post(port: port)
      #expect(Self.corsHeaders(unauthorized).isEmpty)

      let notAllowed = try await fixture.send(port: port, method: "GET", token: minted.token)
      #expect(Self.corsHeaders(notAllowed).isEmpty)

      // The same path with a trailing slash is the same route to the router.
      let slashed = try await fixture.post(
        port: port, headers: ["Origin": "https://example.com"], path: "/api/v2/mcp/")
      #expect(Self.corsHeaders(slashed).isEmpty)
    }
  }

  @Test("A preflight to the MCP path is granted nothing")
  func preflightIsGrantedNothing() async throws {
    let fixture = try MCPRouteFixture()
    try await fixture.run { port in
      let preflight = try await TestHTTPServer.send(
        port: port, method: "OPTIONS", path: MCPRouteFixture.path,
        headers: [
          "Origin": "https://example.com", "Access-Control-Request-Method": "POST",
          "Access-Control-Request-Headers": "authorization, content-type",
        ])
      #expect(Self.corsHeaders(preflight).isEmpty)
    }
  }

  @Test("The rest of the API answers CORS exactly as before")
  func otherRoutesKeepTheirCORS() async throws {
    let fixture = try MCPRouteFixture()
    try await fixture.run { port in
      let ping = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping?password=\(MCPRouteFixture.password)",
        headers: ["Origin": "https://example.com"])
      #expect(ping.status == 200)
      #expect(ping.headers["access-control-allow-origin"] == "*")

      let preflight = try await TestHTTPServer.send(
        port: port, method: "OPTIONS", path: "/api/v1/ping",
        headers: [
          "Origin": "https://example.com", "Access-Control-Request-Method": "GET",
          "Access-Control-Request-Headers": "authorization",
        ])
      #expect(preflight.status == 204)
      #expect(preflight.headers["access-control-allow-origin"] == "*")
      #expect(
        preflight.headers["access-control-allow-methods"] == "GET, POST, PUT, DELETE, OPTIONS")
      #expect(preflight.headers["access-control-allow-headers"] == "authorization")

      // A v2 path beside the MCP one is not exempt by sharing a prefix.
      let neighbor = try await TestHTTPServer.send(
        port: port, method: "OPTIONS", path: "/api/v2/mcp-not-here",
        headers: ["Origin": "https://example.com"])
      #expect(neighbor.headers["access-control-allow-origin"] == "*")
    }
  }
}
