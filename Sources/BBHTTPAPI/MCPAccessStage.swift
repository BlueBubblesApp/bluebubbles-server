//  MCPAccessStage
//  What a route declaring `.mcpToken` meets in place of the server's own credential check.
//
//  Five answers, in this order, and the order is the point:
//
//    1. ADMISSION, by the same access controller as every other route: one blocklist, one
//       failure counter, one audit path. A blocked caller is refused here.
//    2. REACH. A caller the operator's exposure setting does not admit meets the 404 an
//       unmounted path answers, so a scan through a tunnel learns nothing. Before the
//       credential, so a refused caller never learns whether its token was good and never
//       costs a lookup, and not counted as a failure, because no credential was read.
//    3. ORIGIN. A request carrying `Origin` came from a web page, and no MCP client is one.
//       Refused with 403, again before the credential.
//    4. THE STDIO BRIDGE. A request marked as `bluebubbles-server mcp stdio`'s while Allow
//       Claude Desktop is off is a 403, before the credential, so a refused bridge never
//       counts as the token's use (`MCPStdioBridgeMarker`).
//    5. THE CREDENTIAL: an MCP access token and nothing else. The chain is built here, from
//       the token scheme alone, so no composition can add the password scheme to it.
//
//  Each refusal is also told to the token registry (`MCPClientRegistry.noteRefusal`), for the
//  app's connect panel, which has no other way to learn why an assistant cannot connect: the
//  client reads the 401, 403 or 404, and rarely shows a person why. The first four are
//  reported here; the credential's by the token scheme and the registry, the only places
//  that know whether a token was presented and which row it matched. Reporting changes no
//  answer and no order, and carries no address, token or header value.
//
//  See `docs/AUTH.md`.

import BBAuth
import BBCore
import Foundation
import Logging

package struct MCPAccessStage: Sendable {

  /// The `WWW-Authenticate` challenge a 401 on an MCP route carries (RFC 6750). No
  /// `resource_metadata`: pointing a client at metadata this server does not serve sends it
  /// into a discovery loop.
  package static let challenge = #"Bearer realm="bluebubbles-mcp""#

  let authentication: AuthenticationStage
  /// Told of each refusal this stage decides. Not asked anything.
  private let clients: MCPClientRegistry
  private let exposure: @Sendable () async -> MCPExposure
  private let allowsStdioBridge: @Sendable () async -> Bool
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
    allowsStdioBridge: @escaping @Sendable () async -> Bool = { false },
    logger: Logger = Logger(label: "bluebubbles.http.mcp")
  ) {
    self.authentication = AuthenticationStage(
      chain: AuthenticationChain(schemes: [MCPTokenScheme(registry: clients)]),
      accessControl: accessControl,
      auditor: auditor,
      missingCredential: "Missing MCP access token",
      logger: logger)
    self.clients = clients
    self.exposure = exposure
    self.allowsStdioBridge = allowsStdioBridge
    self.logger = logger
  }

  /// Reports a caller the server's access controller refused before this stage ran.
  ///
  /// Admission is the server's own stage, run for every route, so `dispatch` calls this when
  /// the refused route is this one. No other route reports.
  func reportBlocked() {
    clients.noteRefusal(.blocked)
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
      clients.noteRefusal(.notReachable)
      throw Unreachable()
    }
  }

  /// Refuses a request a browser sent on a page's behalf.
  func refuseBrowserRequests(_ context: APIRequestContext) throws {
    guard context.header("Origin") == nil else {
      clients.noteRefusal(.fromWebPage)
      throw Forbidden("This route does not accept requests from a web page")
    }
  }

  /// Refuses a request from `bluebubbles-server mcp stdio` while the operator has not allowed
  /// it, before the token is read: a refusal after the token would count as the token's use,
  /// and the app reads a first use as "connected". See `MCPStdioBridgeMarker`.
  func refuseStdioBridgeIfOff(_ context: APIRequestContext) async throws {
    guard context.header(MCPStdioBridgeMarker.header) != nil, await !allowsStdioBridge() else {
      return
    }
    clients.noteRefusal(.stdioBridgeOff)
    throw Forbidden(MCPStdioBridgeMarker.refusal)
  }

  /// The route does not exist as far as this caller may know. Answered by `dispatch` with the
  /// router's own 404, not the envelope: an unmounted path does not send one.
  struct Unreachable: LocalizedError {
    var errorDescription: String? { "This route is not reachable from where the request came." }
  }
}
