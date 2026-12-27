//  AdditiveRoutes+Server
//  Administration, alerts, the subscription, the capability report, webhook editing,
//  hydration, MCP and token auth.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// Access-control administration, and **`#if DEBUG`: never in a shipped binary.**
  ///
  /// These edit the rules that decide who may talk to the server: unblock an address, add a
  /// CIDR to the permanent allowlist, clear the blocklist entirely. Reaching them requires
  /// authenticating first, which sounds like enough and is not. The blocklist exists to stop
  /// somebody who is guessing the password, and the credential is a single shared secret
  /// with no per-device identity, so anyone who has it, including whoever guessed it, can
  /// switch off the thing that was slowing them down and allowlist themselves permanently.
  /// A remote API for that turns one compromised password into durable access.
  ///
  /// `#if DEBUG` rather than a setting, for the reason the FaceTime diagnostics use it: a
  /// runtime switch can be flipped on a production server, and `server:admin` is exactly the
  /// scope an attacker already holds. The guarantee has to be "not in the binary".
  ///
  /// **Nothing is lost.** Access control is administered from the Security page in the app,
  /// where the operator is at the machine, and `bluebubbles-server clear-blocklist` recovers a
  /// total lockout from the command line without even building the server. Neither is
  /// reachable remotely, which is the point.
  package static var security: RouteGroup {
    RouteGroup(
      "Security", prefix: "server/security", apiVersion: RouteTable.latestVersion,
      routes: securityRoutes
    )
  }

  static var securityRoutes: [RouteDefinition] {
    #if DEBUG
      return [
        .init(
          .get, "blocklist", .securityListBlocked, scope: .serverAdmin,
          response: .securityListBlocked),
        .init(
          .delete, "blocklist", .securityClearBlocked, scope: .serverAdmin,
          input: SecurityClearBlockedInput.input, response: .securityClearBlocked),
        .init(
          .delete, "blocklist/:id", .securityUnblock, scope: .serverAdmin,
          input: SecurityUnblockInput.input, response: .securityUnblock),
        .init(
          .get, "allowlist", .securityListAllowed, scope: .serverAdmin,
          response: .securityListAllowed),
        .init(
          .post, "allowlist", .securityAllow, scope: .serverAdmin,
          input: SecurityAllowInput.input, response: .securityAllow),
        .init(
          .delete, "allowlist/:id", .securityDisallow, scope: .serverAdmin,
          input: SecurityDisallowInput.input, response: .securityDisallow),
        .init(
          .get, "failures", .securityRecentFailures, scope: .serverAdmin,
          response: .securityRecentFailures),
      ]
    #else
      return []
    #endif
  }

  /// Alerts, with everything an alert actually carries: structured actions, severity and
  /// occurrence count.
  ///
  /// The v1 row is six flat keys, and it stays that way: it is the reference's `alert`
  /// table and clients read it. This is where the title and body stay separate, the real
  /// five-value severity survives, and the diagnostics, remedy actions and occurrence count
  /// have somewhere to go.
  ///
  /// `read` is duplicated here rather than shared with v1 so a v2 client never has to fall
  /// back to a v1 path mid-flow. Both take the same integer ids, because both versions
  /// describe the same alerts.
  package static let alerts = RouteGroup(
    "Alerts", prefix: "server/alert", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(.get, "", .serverAlertsV2, input: ServerAlertsV2Input.input, response: .serverAlertsV2),
      .init(
        .post, "read", .serverMarkAlertReadV2, input: ServerMarkAlertReadV2Input.input,
        response: .serverMarkAlertReadV2),
    ]
  )

  /// What this server's subscription is, so a client never has to earn a 402.
  ///
  /// **Free surface, deliberately, and it must stay that way.** Gating the endpoint that
  /// explains the gate would be a closed loop: an unlicensed server could not find out that it
  /// is unlicensed, and the 402 body's `purchase_url` would be the only clue anyone got.
  ///
  /// `server:admin`, because license state is administrative. It carries no key, no customer
  /// id and no token: whoever can read this is not necessarily whoever bought it.
  package static let subscription = RouteGroup(
    "Subscription", prefix: "server", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .get, "subscription", .serverSubscription, scope: .serverAdmin,
        response: .serverSubscription)
    ]
  )

  /// What this server can do, by feature, so a client never has to discover one by being
  /// refused.
  ///
  /// **Features, not selectors.** Each entry is a capability from the catalog
  /// (`PrivateAPICapability.all`), by its stable id, with every reason it cannot be used here
  /// and whether the macOS half of that came from the running helper's report or from the
  /// version table. The selectors that decide a capability on each release stay internal: they
  /// change with every macOS, and a client can act on `not_resolved_by_helper` and on nothing
  /// a selector name would add. The server facts beside them are the three that decide a
  /// capability or a family of routes (each helper connected, chat.db readable), each read
  /// from where the routes read it. `CapabilityReport` says what is left out and why.
  ///
  /// **Free, mounted on every server, and gated on nothing**, for the reason `subscription`
  /// is: gating the answer to "what is refused here" on the things it reports would be a
  /// closed loop. No `.privateAPI` and no `.chatDatabase`, because a server without either is
  /// exactly the one a client most needs to ask.
  ///
  /// `messages:read`, the default, and not `server:admin` like its neighbor. Every client that
  /// sends a message has to decide which features to offer, and under token auth a messaging
  /// client need not hold the admin scope. Nothing here is administrative: the one license
  /// fact it carries, a capability's `subscription_refusal`, is the reason the 402 on that
  /// capability's own routes already gives to any client allowed to call them.
  package static let capabilities = RouteGroup(
    "Capabilities", prefix: "server", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(.get, "capabilities", .serverCapabilities, response: .serverCapabilities)
    ]
  )

  /// Editing a registered webhook. The v1 surface could only create and delete one
  /// over HTTP: changing an endpoint's URL or its event subscriptions was an Electron IPC
  /// call with no route behind it, so this is additive by definition and a default table
  /// carrying it would no longer match.
  ///
  /// The app does not need it: it holds `AdminInterface` in process and calls
  /// `updateWebhook` directly. It is here so a client can do what the settings window can,
  /// which is the standing rule for anything the UI can reach.
  package static let webhookEditing = RouteGroup(
    "Webhook Editing", prefix: "webhook", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .put, ":id", .webhookUpdate, scope: .serverAdmin, input: WebhookUpdateInput.input,
        response: .webhookUpdate, message: "Successfully updated webhook!")
    ]
  )

  /// Batch hydration for `reference-v2` (`docs/EVENTS.md` § "`reference-v2`"). Registered
  /// only when a non-legacy codec is enabled: a client on `legacy-v1` never needs it, and
  /// an endpoint nobody calls is still an endpoint an attacker can.
  package static let hydration = RouteGroup(
    "Hydration", prefix: "message", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .post, "hydrate", .messageHydrate, requires: .chatDatabase,
        input: MessageHydrateInput.input, response: .messageHydrate)
    ])

  /// The Model Context Protocol endpoint: one path, speaking JSON-RPC rather than the
  /// envelope, for an AI assistant holding an MCP access token.
  ///
  /// Mounted on every server and gated on the MCP service running, for the reason `faceTime`
  /// is: the service is switched on and off live, so the request is where that is decided.
  /// `.mcpToken` on the group is what makes the server password useless here; see
  /// `MCPAccessStage` for what a request meets before its token is read.
  ///
  /// The route names no paid `feature`: a paid transport would send the same assistant to v1 with
  /// the server password. A tool whose feature is paid everywhere names it itself
  /// (`MCPSubscription`), so the rest work without a plan. No `.privateAPI` either: most tools
  /// work without the helper, and the one that does not says so itself.
  ///
  /// `GET` and `DELETE` are declared so they answer 405 with `Allow: POST` rather than the
  /// router's 404: a client of the handshake-era protocol sends `GET` to open a stream and
  /// `DELETE` to end a session, and the protocol's answer to both, from a server with
  /// neither, is 405.
  package static let mcp = RouteGroup(
    "MCP", prefix: "mcp", requires: .mcpToken, requiring: [.mcp],
    apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .post, "", .mcpEndpoint,
        // A JSON-RPC message is small; the server-wide ceiling is sized for a video.
        responseTimeout: .seconds(60), maximumBodyBytes: mcpMaximumBodyBytes,
        input: MCPEndpointInput.input,
        response: .jsonRPC(
          status: 200,
          summary: "A JSON-RPC 2.0 response, or 202 with no body for a notification. See "
            + "the Model Context Protocol specification; this document does not restate it.")),
      .init(
        .get, "", .mcpMethodNotAllowed, input: MCPMethodNotAllowedInput.input,
        response: .jsonRPC(
          status: 405, summary: "Not allowed: `Allow: POST`. This endpoint opens no stream.")),
      .init(
        .delete, "", .mcpMethodNotAllowed,
        // A `DELETE` body is collected like any other; this one is never read.
        maximumBodyBytes: mcpMaximumBodyBytes, input: MCPMethodNotAllowedInput.input,
        response: .jsonRPC(
          status: 405, summary: "Not allowed: `Allow: POST`. This endpoint keeps no session.")),
    ]
  )

  /// The largest body the MCP endpoint reads: 256 KiB.
  package static let mcpMaximumBodyBytes = 256 * 1024

  /// Token auth (`docs/AUTH.md` § "Tokens"). NOT registered under `auth_mode = password`,
  /// which is the default: these paths must 404, not 401, so the route table matches the
  /// reference table exactly.
  /// The distinction is asserted in the default-off tests.
  package static let auth = RouteGroup(
    "Auth", prefix: "auth", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .post, "register", .authRegister, requires: .optionalAuthentication,
        input: AuthRegisterInput.input, response: .authRegister),
      // `.optionalAuthentication`, not `.unauthenticated`, and the difference is the
      // blocklist. `.unauthenticated` skips the ADMIT stage as well as the credential check,
      // so a client already blocked for guessing the server password could keep guessing
      // `client_secret` here, on the one route whose whole job is checking a credential.
      //
      // The credential half stays the handler's: it lives in the body as a `client_secret`,
      // which the auth chain does not read, so the best-effort check this requirement runs
      // finds nothing and proceeds, which is exactly what is wanted. The handler records its
      // own failures; see `AuthHandlers.token`.
      .init(
        .post, "token", .authToken, requires: .optionalAuthentication,
        input: AuthTokenInput.input, response: .authToken),
      .init(.post, "rotate", .authRotate, input: AuthRotateInput.input, response: .authRotate),
      .init(
        .post, "revoke", .authRevoke, scope: .serverAdmin, input: AuthRevokeInput.input,
        response: .authRevoke),
    ])
}
