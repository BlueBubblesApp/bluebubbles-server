//  MCPCaller
//  The seam between a transport and the MCP endpoint: the request as bytes and headers, the
//  answer as a status, headers and bytes, and who is asking.
//
//  The endpoint is handed a request that has ALREADY been admitted and authenticated. It
//  never sees a credential, so nothing here can compare one, log one or be talked into
//  accepting one; what it is told about the caller is what the route decided. That is why
//  `MCPCaller` is plain values a route can fill from its own principal: the client's row id,
//  the grants on that row, the address the access controller resolved, and whether the
//  request came from outside the local network.
//
//  Grants are `MCPGrant`, the ones an MCP token can carry, rather than the auth layer's scope
//  type, so a tool can only be gated on something a token can actually hold. A route that
//  knows only scope strings names them by `MCPGrant.scopeName`.

import BBCore
import Foundation

/// Who is asking, as the route that authenticated them describes it.
package struct MCPCaller: Sendable {
  /// The token's row id. Budgets and rate limits are kept per value of this.
  package let clientID: String
  package let grants: Set<MCPGrant>
  /// The address the access controller attributed the request to, when it had one.
  package let clientAddress: String?
  /// Whether the request arrived from outside this Mac and its local network. A remote
  /// caller's sends are confined to the token's chat allowlist.
  package let isRemote: Bool
  /// The request's audit context, so a record a tool causes joins the transport's own.
  package let auditContext: AuditContext

  package init(
    clientID: String, grants: Set<MCPGrant>, clientAddress: String?, isRemote: Bool,
    auditContext: AuditContext
  ) {
    self.clientID = clientID
    self.grants = grants
    self.clientAddress = clientAddress
    self.isRemote = isRemote
    self.auditContext = auditContext
  }

  /// A caller described by scope strings. A scope no MCP grant maps to is dropped, so a
  /// token holding one gains nothing here by it.
  package init(
    clientID: String, scopes: some Sequence<String>, clientAddress: String?, isRemote: Bool,
    auditContext: AuditContext
  ) {
    self.init(
      clientID: clientID, grants: Set(scopes.compactMap(MCPGrant.init(scopeName:))),
      clientAddress: clientAddress, isRemote: isRemote, auditContext: auditContext)
  }
}

/// A request as the transport received it.
package struct MCPHTTPRequest: Sendable {
  /// The HTTP method, uppercased.
  package let method: String
  /// Header values by lowercased name. HTTP field names are case-insensitive, and a lookup
  /// that was not would refuse a client for how it capitalized `MCP-Protocol-Version`.
  package let headers: [String: String]
  package let body: Data

  package init(method: String, headers: [String: String], body: Data) {
    self.method = method.uppercased()
    var lowered: [String: String] = [:]
    for (name, value) in headers { lowered[name.lowercased()] = value }
    self.headers = lowered
    self.body = body
  }

  func header(_ name: String) -> String? {
    headers[name.lowercased()]?.trimmingCharacters(in: .whitespaces)
  }
}

/// The answer, for the transport to write without wrapping it in anything.
package struct MCPHTTPResponse: Sendable, Equatable {
  package let status: Int
  package let headers: [String: String]
  package let body: Data
  /// Whether this answered an `events/poll` that found nothing. An assistant asks every few
  /// seconds, so these are kept out of the audit log and the access log.
  package let isRoutine: Bool

  package init(
    status: Int, headers: [String: String] = [:], body: Data = Data(), isRoutine: Bool = false
  ) {
    self.isRoutine = isRoutine
    self.status = status
    self.headers = headers
    self.body = body
  }
}
