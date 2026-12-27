//  MCPTokenScheme
//  The one credential the MCP route accepts: an MCP access token, as `Authorization: Bearer`.
//
//  Installed in a chain of its own, used by the MCP route and by no other. Both directions of
//  that are the security property:
//
//    - The server password is refused here. It grants every scope and cannot be revoked
//      without re-pairing every client, so an assistant's configuration file is the last
//      place it should be written down.
//    - An MCP token is refused everywhere else. The global chain does not hold this scheme,
//      so a token presented on any other route is judged as a password and fails as one.
//
//  A token is read from the header and never from the query string, where it would land in
//  tunnel and proxy logs.
//
//  A request with no token at all is reported to the registry as `MCPRefusal.Reason.tokenMissing`
//  here, where "no bearer value" is decided: in the route's one-scheme chain it is the 401
//  that follows. What the presented token turns out to be is reported by `verify`.
//
//  See `docs/AUTH.md`.

import Foundation

package struct MCPTokenScheme: AuthenticationScheme {

  package let id = MCPAccessToken.schemeID

  private let registry: MCPClientRegistry

  package init(registry: MCPClientRegistry) {
    self.registry = registry
  }

  package func authenticate(
    _ presentation: CredentialPresentation
  ) async throws -> AuthenticatedPrincipal? {
    // No bearer value at all is a probe, not a guess, and is not counted. Anything a caller
    // DID present as a bearer value is judged, the server password included: it is a wrong
    // credential for this route, and counted like any other.
    guard let presented = Self.bearerValue(in: presentation.authorizationHeader) else {
      registry.noteRefusal(.tokenMissing)
      return nil
    }
    let client = try await registry.verify(token: presented, from: presentation.clientAddress)
    return AuthenticatedPrincipal(deviceID: client.deviceID, scopes: client.scopes, schemeID: id)
  }

  /// The value of an `Authorization: Bearer` header, or nil when there is none.
  static func bearerValue(in header: String?) -> String? {
    guard let header else { return nil }
    let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
    guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else {
      return nil
    }
    let value = parts[1].trimmingCharacters(in: .whitespaces)
    return value.isEmpty ? nil : value
  }
}
