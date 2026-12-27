//  MCPHandlers
//  The MCP route's controller, and the seam the protocol layer is reached through.
//
//  The route speaks JSON-RPC, not the envelope, and everything about that protocol lives
//  above this module. So the controller parses nothing and decides nothing: it hands the
//  request as it arrived, and who sent it, to whatever the MCP service published, and sends
//  back what it is given.
//
//  The seam is declared here rather than taken from the protocol layer because this module
//  is the transport's and the protocol layer may not reach a transport: the composition
//  root, which links both, adapts one to the other.
//
//  By the time a request arrives here the router has admitted the caller, refused one the
//  exposure setting does not allow, refused a browser, checked the token and the route's
//  scope, and found the service running (`RouteGate.mcp`).

import BBAuth
import BBCore
import BBHTTPAPI
import Foundation

/// One request to the MCP route, as it arrived.
package struct MCPEndpointRequest: Sendable {
  /// The HTTP method, uppercased: `POST`.
  package let method: String
  /// The request's headers, without `Authorization`. Look one up through `header(_:)`: names
  /// arrive in whatever case the client sent.
  package let headers: [String: String]
  /// The body, or nil when the request had none.
  package let body: Data?

  package init(method: String, headers: [String: String], body: Data?) {
    self.method = method
    self.headers = headers
    self.body = body
  }

  /// Case-insensitive, because header casing is not guaranteed across HTTP versions.
  package func header(_ name: String) -> String? {
    let lowered = name.lowercased()
    return headers.first { $0.key.lowercased() == lowered }?.value
  }
}

/// Who sent a request to the MCP route, as the router established it.
package struct MCPEndpointCaller: Sendable {
  /// The authenticated principal. Its scopes are the token's grants, and its scheme is
  /// `MCPAccessToken.schemeID`.
  package let principal: AuthenticatedPrincipal
  /// The token's row in `mcp_client`, which `MCPClientRegistry.client(id:)` reads.
  package let clientID: Int64
  /// The resolved client address, or nil when nothing identified the caller. An address:
  /// never logged.
  package let clientAddress: String?
  /// Where the request came from. `reach.isRemote` is true for a request from beyond the
  /// local network, which may send only to the chats on its token's allowlist.
  package let reach: MCPReach
  /// The request's audit context, so a record written while it is handled joins the
  /// transport's record by request id.
  package let audit: AuditContext

  package init(
    principal: AuthenticatedPrincipal, clientID: Int64, clientAddress: String?, reach: MCPReach,
    audit: AuditContext
  ) {
    self.principal = principal
    self.clientID = clientID
    self.clientAddress = clientAddress
    self.reach = reach
    self.audit = audit
  }
}

/// The answer to one request, sent as it is: no envelope is put round it.
package struct MCPEndpointResponse: Sendable {
  package let status: Int
  /// Headers beyond the content type, such as `Allow`.
  package let headers: [String: String]
  /// The body, or nil for an answer with none (a 202 to a notification).
  package let body: Data?
  /// The body's media type, or nil when there is no body.
  package let contentType: String?
  /// See `RouteResult.raw`.
  package let isRoutine: Bool

  package init(
    status: Int, headers: [String: String] = [:], body: Data? = nil, contentType: String? = nil,
    isRoutine: Bool = false
  ) {
    self.isRoutine = isRoutine
    self.status = status
    self.headers = headers
    self.body = body
    self.contentType = contentType
  }
}

/// What answers the MCP route: the protocol layer's endpoint, adapted by the composition root.
///
/// It does not throw. Every failure it can meet has an answer in its own protocol, and an
/// error escaping here would be rendered as the envelope, which no MCP client reads.
package protocol MCPEndpointServing: Sendable {
  func handle(_ request: MCPEndpointRequest, caller: MCPEndpointCaller) async -> MCPEndpointResponse
}

package enum MCPHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some MCPEndpointProviding
  ) {
    registry.register(.mcpEndpoint) { request in
      try await mcpEndpoint(request, context: context)
    }
    registry.register(.mcpMethodNotAllowed) { _ in mcpMethodNotAllowed() }
  }

  /// `POST /api/v2/mcp`.
  static func mcpEndpoint(
    _ request: APIRequestContext, context: some MCPEndpointProviding
  ) async throws -> RouteResult {
    // The gate found the service running a moment ago; it can stop in between.
    guard let endpoint = await context.mcpEndpoint() else {
      throw ServiceUnavailable("The MCP server is not running")
    }
    // The router authenticated this route with the MCP stage, so the principal is a token's.
    // Anything else is a route that was mounted without that stage, and is refused.
    guard let principal = request.principal,
      principal.schemeID == MCPAccessToken.schemeID,
      let clientID = MCPClientRecord.id(from: principal.deviceID)
    else { throw Unauthorized() }

    let response = await endpoint.handle(
      MCPEndpointRequest(
        method: request.method.rawValue,
        // Without the credential: the router has already judged it, and what is not handed
        // on cannot be logged or echoed by anything above this.
        headers: request.headers.filter { $0.key.lowercased() != "authorization" },
        body: request.body),
      caller: MCPEndpointCaller(
        principal: principal,
        clientID: clientID,
        clientAddress: request.auditClientAddress,
        // A request the router did not place is treated as the least trusted kind.
        reach: request.reach ?? .remote,
        audit: AuditContext.effective))
    return .raw(
      status: response.status, headers: response.headers, body: response.body,
      contentType: response.contentType, isRoutine: response.isRoutine)
  }

  /// `GET` and `DELETE /api/v2/mcp`: this endpoint has no stream to open and no session to
  /// end, and says so the way the protocol asks, with a 405 naming the one method it takes.
  static func mcpMethodNotAllowed() -> RouteResult {
    .raw(status: 405, headers: ["Allow": "POST"])
  }
}
