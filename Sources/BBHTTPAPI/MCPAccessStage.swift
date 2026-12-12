//  MCPAccessStage
//  What a route declaring `.mcpToken` meets in place of the server's own credential check.
//
//  Four answers, in this order, and the order is the point:
//
//    1. ADMISSION, by the same access controller as every other route: one blocklist, one
//       failure counter, one audit path. A blocked caller is refused here.
//    2. REACH. A caller the operator's exposure setting does not admit meets the 404 an
//       unmounted path answers, so a scan through a tunnel learns nothing. Before the
//       credential, so a refused caller never learns whether its token was good and never
//       costs a lookup, and not counted as a failure, because no credential was read.
//    3. ORIGIN. A request carrying `Origin` came from a web page, and no MCP client is one.
//       Refused with 403, again before the credential.
//    4. THE CREDENTIAL: an MCP access token and nothing else. The chain is built here, from
//       the token scheme alone, so no composition can add the password scheme to it.
//
//  See `docs/AUTH.md`.

import BBAuth
import Foundation
import Logging

package struct MCPAccessStage: Sendable {

  /// The `WWW-Authenticate` challenge a 401 on an MCP route carries (RFC 6750). No
  /// `resource_metadata`: pointing a client at metadata this server does not serve sends it
  /// into a discovery loop.
  package static let challenge = #"Bearer realm="bluebubbles-mcp""#

  let authentication: AuthenticationStage
  private let exposure: @Sendable () async -> MCPExposure
  private let logger: Logger

  /// - Parameters:
  ///   - clients: where a presented token is looked up.
  ///   - accessControl: the server's own, never a second one: a caller blocked on any route
  ///     is blocked here, and a wrong token counts toward the same block.
  ///   - exposure: the operator's setting, asked per request because it applies live.
  package init(
    clients: MCPClientRegistry,
    accessControl: AccessControlService,
    auditor: (any AuthenticationAuditing)? = nil,
    exposure: @escaping @Sendable () async -> MCPExposure,
    logger: Logger = Logger(label: "bluebubbles.http.mcp")
  ) {
    self.authentication = AuthenticationStage(
      chain: AuthenticationChain(schemes: [MCPTokenScheme(registry: clients)]),
      accessControl: accessControl,
      auditor: auditor,
      missingCredential: "Missing MCP access token",
      logger: logger)
    self.exposure = exposure
    self.logger = logger
  }

  /// Places the caller and refuses one the exposure setting does not admit.
  ///
  /// Reads `context.identity`, so `AuthenticationStage.admit` runs first. Leaves the caller's
  /// reach on the context for the handler, which is how a remote request is known as one.
  func checkReach(_ context: inout APIRequestContext) async throws {
    let reach = MCPReach.classify(
      peerAddress: context.peerAddress, identity: context.identity, headers: context.headers,
      authority: context.authority)
    context.reach = reach
    let setting = await exposure()
    guard setting.admits(reach) else {
      // No address: the caller is whoever reached a tunnel, and the access line names the
      // peer already.
      logger.debug(
        "Refused an MCP request from beyond the exposure setting",
        metadata: ["exposure": .string(setting.rawValue), "reach": .string("\(reach)")])
      throw Unreachable()
    }
  }

  /// Refuses a request a browser sent on a page's behalf.
  func refuseBrowserRequests(_ context: APIRequestContext) throws {
    guard context.header("Origin") == nil else {
      throw Forbidden("This route does not accept requests from a web page")
    }
  }

  /// The route does not exist as far as this caller may know. Answered by `dispatch` with the
  /// router's own 404, not the envelope: an unmounted path does not send one.
  struct Unreachable: LocalizedError {
    var errorDescription: String? { "This route is not reachable from where the request came." }
  }
}
