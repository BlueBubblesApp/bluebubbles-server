//  MCPAuthenticationTests
//  Who the MCP route answers, driven through the real router.
//
//  Two credentials exist on this server and each works on its own side only: an MCP access
//  token on the MCP route, the server password everywhere else. The password grants every
//  scope and cannot be revoked without re-pairing every client, so it must buy nothing here;
//  a token is scoped and revocable, so it must buy nothing anywhere else. Both directions
//  are asserted, with the handler's arrivals counted, because a 401 alone does not show that
//  the request stopped before the endpoint.

import BBAuth
import BBCore
import BBTestHTTP
import Foundation
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("MCP route authentication", .serialized)
struct MCPAuthenticationTests {

  private static let challenge = #"Bearer realm="bluebubbles-mcp""#

  // MARK: - The token

  @Test("A valid token reaches the endpoint, and its answer is sent as it is")
  func tokenReachesTheEndpoint() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant", grants: [.contacts])

    try await fixture.run { port in
      let reply = try await fixture.post(port: port, token: minted.token)
      #expect(reply.status == 200)
      // Not the envelope: the body is the endpoint's, byte for byte.
      #expect(reply.data == StubMCPEndpoint.body)
      #expect(reply.headers["content-type"] == "application/json")
      #expect(reply.headers["www-authenticate"] == nil)
    }

    let arrival = try #require(await fixture.endpoint.arrivals.first)
    #expect(await fixture.endpoint.arrivals.count == 1)
    #expect(arrival.caller.clientID == minted.client.id)
    #expect(arrival.caller.principal.schemeID == "mcp-token")
    #expect(arrival.caller.principal.scopes == [.messagesRead, .contactsRead])
    #expect(arrival.caller.clientAddress == "127.0.0.1")
    #expect(arrival.caller.reach == .thisMac)
    #expect(arrival.caller.audit.requestID != nil)
    #expect(arrival.caller.audit.route == MCPRouteFixture.path)
    #expect(arrival.request.method == "POST")
    // The token stops at the router.
    #expect(arrival.request.header("authorization") == nil)
    #expect(arrival.request.header("content-type") == "application/json")
    #expect(
      arrival.request.body.map { String(decoding: $0, as: UTF8.self) }?.contains("tools/list")
        == true)
  }

  @Test("An answer with no body and its own headers is sent that way")
  func rawAnswerKeepsItsShape() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    await fixture.endpoint.answer(with: MCPEndpointResponse(status: 202))

    try await fixture.run { port in
      let reply = try await fixture.post(port: port, token: minted.token)
      #expect(reply.status == 202)
      #expect(reply.data.isEmpty)
    }
  }

  @Test("No credential is a 401 that names the bearer scheme, and counts against nobody")
  func noCredential() async throws {
    let fixture = try MCPRouteFixture()
    try await fixture.run { port in
      let reply = try await fixture.post(port: port)
      #expect(reply.status == 401)
      #expect(reply.headers["www-authenticate"] == Self.challenge)
      // The shared error envelope, with the MCP stage's own sentence.
      #expect(reply.body?["error"]?["type"]?.stringValue == "Authentication Error")
      #expect(reply.body?["error"]?["message"]?.stringValue == "Missing MCP access token")
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
    #expect(await fixture.accessControl.failures().isEmpty)
  }

  @Test("A wrong token is a 401, and is counted like any wrong credential")
  func wrongTokenIsCounted() async throws {
    let fixture = try MCPRouteFixture()
    _ = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      let reply = try await fixture.post(
        port: port, token: "bbmcp_" + String(repeating: "A", count: 43))
      #expect(reply.status == 401)
      #expect(reply.headers["www-authenticate"] == Self.challenge)
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
    let failures = await fixture.accessControl.failures()
    #expect(failures.count == 1)
    // The route template, never anything the caller sent.
    #expect(failures.first?.path == MCPRouteFixture.path)
    #expect(failures.first?.address == "127.0.0.1")
    #expect(
      fixture.auditor.recorded.map(\.kind) == [
        .credentialRejected(reason: "auth.invalid_credential")
      ])
  }

  @Test("Enough wrong tokens block the caller, on the MCP route and on every other")
  func wrongTokensShareTheBlocklist() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    await fixture.accessControl.update(policy: AccessControlPolicy(perClientThreshold: 2))

    try await fixture.run { port in
      for _ in 0..<2 { _ = try await fixture.post(port: port, token: "wrong") }
      // Blocked: even the right token is refused now, before it is looked at.
      let status1 = try await fixture.status(port: port, token: minted.token)
      #expect(status1 == 401)
      // And the block is the server's, not the route's.
      let ping = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping?password=\(MCPRouteFixture.password)")
      #expect(ping.status == 401)
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("A caller blocked elsewhere never reaches the endpoint, token or not")
  func blockedCallerIsRefused() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    await fixture.accessControl.blockPermanently(address: "127.0.0.1", reason: "test")

    try await fixture.run { port in
      let reply = try await fixture.post(port: port, token: minted.token)
      #expect(reply.status == 401)
      #expect(reply.headers["www-authenticate"] == Self.challenge)
      await fixture.accessControl.unblock(address: "127.0.0.1")
      let status2 = try await fixture.status(port: port, token: minted.token)
      #expect(status2 == 200)
    }
    #expect(await fixture.endpoint.arrivals.count == 1)
  }

  @Test("A revoked token is refused at once, and an expired one at its date")
  func revokedAndExpired() async throws {
    let fixture = try MCPRouteFixture()
    let revocable = try await fixture.clients.create(name: "Revocable")
    let brief = try await fixture.clients.create(name: "Brief", lifetime: .days(1))

    try await fixture.run { port in
      let status3 = try await fixture.status(port: port, token: revocable.token)
      #expect(status3 == 200)
      try await fixture.clients.revoke(id: revocable.client.id)
      let status4 = try await fixture.status(port: port, token: revocable.token)
      #expect(status4 == 401)

      let status5 = try await fixture.status(port: port, token: brief.token)
      #expect(status5 == 200)
      fixture.clock.advance(by: 86_400)
      let status6 = try await fixture.status(port: port, token: brief.token)
      #expect(status6 == 401)
    }
    #expect(await fixture.endpoint.arrivals.count == 2)
    #expect(
      fixture.auditor.recorded.map(\.kind) == [
        .credentialRejected(reason: "auth.revoked"), .credentialRejected(reason: "auth.expired"),
      ])
  }

  // MARK: - The two credentials stay on their own sides

  @Test(
    "The server password is refused on the MCP route, however it is presented",
    arguments: ["bearer", "query-password", "query-guid", "query-token", "basic"])
  func passwordIsRefused(form: String) async throws {
    let fixture = try MCPRouteFixture()
    let password = MCPRouteFixture.password
    let basic = Data("user:\(password)".utf8).base64EncodedString()

    try await fixture.run { port in
      // The password is good: the server's own chain takes it on a v1 route.
      let ping = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping?password=\(password)")
      #expect(ping.status == 200)

      let reply: TestHTTPServer.Reply
      switch form {
      case "bearer": reply = try await fixture.post(port: port, token: password)
      case "basic":
        reply = try await fixture.post(port: port, headers: ["Authorization": "Basic \(basic)"])
      default:
        let name = form.dropFirst("query-".count)
        reply = try await fixture.post(
          port: port, path: "\(MCPRouteFixture.path)?\(name)=\(password)")
      }
      #expect(reply.status == 401)
      #expect(reply.headers["www-authenticate"] == Self.challenge)
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("A token in the query string is not read")
  func tokenInQueryIsIgnored() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      for name in ["token", "password", "guid", "access_token"] {
        let reply = try await fixture.post(
          port: port, path: "\(MCPRouteFixture.path)?\(name)=\(minted.token)")
        #expect(reply.status == 401, "?\(name)= authenticated the MCP route")
      }
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("An MCP token is refused on every other route, and counted as a wrong password")
  func tokenIsRefusedElsewhere() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(
      name: "Everything", grants: [.contacts, .send])

    try await fixture.run { port in
      let asBearer = try await TestHTTPServer.send(
        port: port, path: "/api/v1/ping", headers: ["Authorization": "Bearer \(minted.token)"])
      #expect(asBearer.status == 401)
      // A v1 401 is what it has always been: no challenge header.
      #expect(asBearer.headers["www-authenticate"] == nil)
      for name in ["password", "guid", "token"] {
        let asQuery = try await TestHTTPServer.send(
          port: port, path: "/api/v1/server/info?\(name)=\(minted.token)")
        #expect(asQuery.status == 401, "?\(name)= took an MCP token on a v1 route")
      }
    }
    #expect(await fixture.accessControl.failures().count == 4)
  }

  @Test("Every route but the MCP group authenticates with the server's own chain")
  func onlyTheMCPGroupTakesAToken() {
    let additive = AdditiveRoutes.all.map(\.group)
    for group in RouteTable.alwaysMounted + additive where group.name != AdditiveRoutes.mcp.name {
      for route in group.routes {
        #expect(
          !group.resolve(route).requirements.contains(.mcpToken),
          "\(route.handlerID.rawValue) takes an MCP token")
      }
    }
    for route in AdditiveRoutes.mcp.routes {
      #expect(AdditiveRoutes.mcp.resolve(route).requirements.contains(.mcpToken))
    }
    #expect(AdditiveRoutes.all.contains { $0.group.name == AdditiveRoutes.mcp.name })
  }

  // MARK: - Scope, gate, methods

  @Test("The service being off is the gate's 403, after the token is checked")
  func serviceOffIsForbidden() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    fixture.isRunning.set(false)

    try await fixture.run { port in
      // No token: still a 401, so the route says nothing about the service to a stranger.
      let status7 = try await fixture.status(port: port)
      #expect(status7 == 401)
      let off = try await fixture.post(port: port, token: minted.token)
      #expect(off.status == 403)
      #expect(off.body?["error"]?["message"]?.stringValue?.contains("MCP server") == true)
      // Live: no restart between the two.
      fixture.isRunning.set(true)
      let status8 = try await fixture.status(port: port, token: minted.token)
      #expect(status8 == 200)
    }
    #expect(await fixture.endpoint.arrivals.count == 1)
  }

  @Test("GET and DELETE answer 405 naming POST, to an authenticated caller only")
  func otherMethods() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")

    try await fixture.run { port in
      for method in ["GET", "DELETE"] {
        let reply = try await fixture.send(port: port, method: method, token: minted.token)
        #expect(reply.status == 405)
        #expect(reply.headers["allow"] == "POST")
        #expect(reply.data.isEmpty)
        let status9 = try await fixture.status(port: port, method: method)
        #expect(status9 == 401)
      }
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("A body over the route's ceiling is refused before the endpoint")
  func bodyCeiling() async throws {
    let fixture = try MCPRouteFixture()
    let minted = try await fixture.clients.create(name: "Assistant")
    try await fixture.run { port in
      let reply = try await TestHTTPServer.send(
        port: port, method: "POST", path: MCPRouteFixture.path,
        headers: ["Authorization": "Bearer \(minted.token)"],
        body: Data(count: AdditiveRoutes.mcpMaximumBodyBytes + 1))
      #expect(reply.status == 413)
    }
    #expect(await fixture.endpoint.arrivals.isEmpty)
  }

  @Test("The group is free, needs no helper, and sits behind the service's gate")
  func groupDeclaration() {
    let group = AdditiveRoutes.mcp
    #expect(group.apiVersion == 2)
    #expect(group.minimumTier == nil)
    #expect(group.gates == [.mcp])
    #expect(!group.requirements.contains(.privateAPI))
    #expect(group.routes.allSatisfy { $0.minimumTier == nil })
    #expect(
      group.routes.map { "\($0.method.rawValue) \(RouteTable.path(of: $0, in: group))" } == [
        "POST /api/v2/mcp", "GET /api/v2/mcp", "DELETE /api/v2/mcp",
      ])
  }

  // MARK: - Mounting, and the result no other route may send

  @Test("A builder with no MCP stage refuses to mount a route that takes a token")
  func stageIsRequiredToMount() throws {
    var registry = TestHTTPServer.registry()
    registry.register(.mcpEndpoint) { _ in .raw(status: 200) }
    registry.register(.mcpMethodNotAllowed) { _ in .raw(status: 405) }
    let builder = HTTPAPIBuilder(
      configuration: HTTPAPIConfiguration(), authentication: .open(),
      privateAPI: PrivateAPIStage(isConnected: { true }), gates: .allOpen,
      chatDatabase: .alwaysReadable)
    #expect(throws: HTTPMountError.self) {
      _ = try builder.buildRouter(registry: registry, additionalGroups: [AdditiveRoutes.mcp])
    }
  }

  @Test("A raw answer is refused from a route that did not declare JSON-RPC")
  func rawIsRefusedElsewhere() throws {
    let undeclared = RouteDefinition(.get, "x", HandlerID("test.undeclared"))
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.raw(status: 200), against: undeclared)
    }
    let declared = try #require(AdditiveRoutes.mcp.routes.first)
    try ResponseDeclarationCheck.check(.raw(status: 200), against: declared)
    #expect(throws: ResponseDeclarationCheck.Mismatch.self) {
      try ResponseDeclarationCheck.check(.data(.object([:])), against: declared)
    }
  }
}
