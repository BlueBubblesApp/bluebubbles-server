//  RouteModel
//  The types a route is declared with: `HTTPMethod`, `RouteRequirements`, `RouteGate`,
//  `RouteDefinition`, `RouteGroup` and `HandlerID`.
//
//  Its own file so a reader of the vocabulary is not handed the table, and a reader of the
//  table (`RouteTable.swift` and the `AdditiveRoutes` family) opens the declarations and not
//  what they are made of. Nothing here names a route; every definition is in the table. How a
//  route and its group combine is `ResolvedRoute`.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

package enum HTTPMethod: String, Sendable, CaseIterable {
  case get = "GET"
  case post = "POST"
  case put = "PUT"
  case delete = "DELETE"
}

/// Extra middleware a route needs beyond its group's chain.
package struct RouteRequirements: OptionSet, Sendable {
  package let rawValue: Int
  package init(rawValue: Int) { self.rawValue = rawValue }

  /// Requires the Private API helper to be connected. Fails with `IMessageError` (HTTP
  /// 500) and the helper-unavailable message; not a 503, which would be more correct.
  package static let privateAPI = RouteRequirements(rawValue: 1 << 0)

  /// Skips authentication. Only the UI index route.
  package static let unauthenticated = RouteRequirements(rawValue: 1 << 1)

  /// Authenticates IF a credential is offered, and proceeds either way.
  ///
  /// Exists for enrollment, which is reachable by an unenrolled caller by necessity and
  /// accepts either the server password or a one-time code. Marking it `.unauthenticated`
  /// made the password half unreachable: the router only populates `principal` when it
  /// authenticates, so `auth.register` (which decides between the two paths by asking
  /// whether a principal exists) saw nil every time and demanded a code. Nothing issues
  /// codes (`issueEnrollmentCode` has no route and no UI), so the whole token-auth surface
  /// was unreachable: no credentials could be minted, and `token`, `rotate` and `revoke`
  /// all need them.
  ///
  /// A failed credential is NOT an error here. Someone enrolling with a code has no
  /// password to send, and rejecting them for that would close the other door.
  package static let optionalAuthentication = RouteRequirements(rawValue: 1 << 2)

  /// Reads the message database. Fails with a 503 `Server Error` naming Full Disk Access when
  /// `chat.db` cannot be read, which is the response every such route gave when its handler
  /// asked for the interfaces itself.
  ///
  /// Declared here, beside the route, and checked by `ChatDatabaseStage` immediately before
  /// the handler runs: after the body and its validation, which is where the handler's own
  /// check sat, so the order in which a request meets its refusals is unchanged. A handler
  /// registered with `register(_:reading:_:)` is handed the interfaces and must sit on a route
  /// that declares this; `ShippingHandlerRegistryTests` holds the two together.
  package static let chatDatabase = RouteRequirements(rawValue: 1 << 3)

  /// Authenticates with an MCP access token, through the MCP stage, instead of the server's
  /// own chain. The server password is refused on such a route, and the route is the only
  /// place a token is accepted.
  ///
  /// It also puts the route behind the MCP stage's other three answers, each given before the
  /// credential is read: a caller the exposure setting does not admit meets the 404 of an
  /// unmounted path, a request carrying `Origin` is refused, and the path carries no CORS
  /// headers. A builder constructed without the stage refuses to mount such a route. See
  /// `MCPAccessStage`.
  package static let mcpToken = RouteRequirements(rawValue: 1 << 4)
}

/// A switch a route sits behind: something the operator turns on, or something this Mac
/// has to be able to do.
///
/// Declared in the table and checked by `RouteGateStage`, after the Private API stage and
/// before the body is read, so a route behind a switch says so where every other
/// precondition of the route is said, and no handler carries a copy of the check: with a copy
/// per handler, the route that forgot its copy is open, and nothing says so.
///
/// **A NAME, not a setting.** This module does not know `BBSettings`, by design; what a gate
/// MEANS is decided by whoever composes the router (`RouteGates` in `BBHandlers`), through an
/// exhaustive switch, so a new case does not compile until something evaluates it.
package enum RouteGate: String, Sendable, CaseIterable {
  /// The FaceTime Private API switch, which every FaceTime route but `restart` and
  /// `availability/facetime` sits behind.
  case faceTime
  /// The narrower switch on dialing out (`POST facetime/call`).
  case faceTimeOutgoingCalls
  /// The incoming-call hand-off switch.
  case faceTimeIncomingHandoff
  /// The flag on sharing this Mac's location through FindMy.
  case findMyLocationSharing
  /// Whether this Mac can use Apple's Send Later at all.
  case sendLater
  /// Whether the MCP service is running. Applies live, like the FaceTime switches: the route
  /// is mounted on every server and answers the moment the service starts.
  case mcp
}

package struct RouteDefinition: Sendable {
  package let method: HTTPMethod
  /// Path relative to the group prefix, such as `:guid/download`.
  package let path: String
  package let handlerID: HandlerID
  package let requirements: RouteRequirements
  /// The switches this route sits behind, checked in this order after its group's.
  package let gates: [RouteGate]
  /// Declared per route so scope enforcement is metadata rather than a second middleware
  /// pass. Unused while `auth_mode` is `password`, where the principal holds every scope.
  package let scope: Scope
  /// Whether serving this route acts on the Mac or the server process itself: it locks the
  /// screen, quits and relaunches an app, restarts the server or installs a build.
  ///
  /// Declared here, beside the route, so anything that drives the shipping handlers over
  /// recorded requests refuses the same routes without keeping a list of its own. The
  /// fixture replay mounts the real handlers on a real listener, and its first run locked
  /// the screen of a Mac being used over a remote session; a refusal that lived only in that
  /// driver is one the next harness would have to remember. `RouteTable.hostDisruptingRoutes`
  /// is the derived set, and `FixtureReplay` refuses every route in it at any tier.
  package let disruptsHost: Bool
  /// The paid feature this route serves, or `nil` for free surface. What it costs is
  /// `PaidFeature`'s to say.
  ///
  /// Combines with the group's by taking the one that needs the HIGHER plan, so a group's
  /// floor cannot be lowered by a route. Declaring it refuses early and documents the route;
  /// the interface behind the handler asks `SubscriptionGate` whatever is declared here.
  ///
  /// **Never set on a v1 route.** `SubscriptionGateTests` enforces that: gating something a shipped
  /// client already calls is a compatibility break, whatever the license says.
  package let feature: PaidFeature?
  /// How the request body is read. See `RequestBody`.
  package let body: RequestBody
  package let requestTimeout: Duration?
  package let responseTimeout: Duration?
  /// The largest body this route reads, in bytes, or `nil` for the server-wide ceiling.
  ///
  /// For a route whose body has a small, known bound, such as one contact picture. The
  /// server-wide ceiling is sized for a video, and a body is buffered whole before its
  /// handler runs, so without a bound of its own such a route would hold a hundred megabytes
  /// in memory to refuse them. It can only lower the ceiling, never raise it.
  package let maximumBodyBytes: Int?
  /// What the route reads from its request: its fields, the reference's rules for them, and
  /// what the document says about its body. Nil for a route not yet declared this way, whose
  /// fields are still described by the hand-written tables `RouteInputCoverageTests` counts
  /// down. Routes that share a handler declare the same input, as they share a validator in
  /// the reference.
  package let input: RouteInput?
  /// The envelope's `message` on success, where it is not "Success". Transcribed from the
  /// reference's routers; routes that share a handler say the same thing. See
  /// `SuccessMessages`.
  package let message: String?
  /// What this route answers with: the v2 `ResponseShape` (or shapes) the document's schema
  /// for its `data` is generated from, a v1 entity's row, nothing, bytes, or no body. Every v2
  /// route declares one; nil on a v1 route, whose `data` is inferred from the reference's
  /// recordings. A DEBUG build refuses a handler that answers otherwise
  /// (`ResponseDeclarationCheck`).
  package let response: ResponseDeclaration?

  init(
    _ method: HTTPMethod,
    _ path: String,
    _ handlerID: HandlerID,
    scope: Scope = .messagesRead,
    disruptsHost: Bool = false,
    requires requirements: RouteRequirements = [],
    requiring gates: [RouteGate] = [],
    feature: PaidFeature? = nil,
    body: RequestBody = .collected,
    requestTimeout: Duration? = nil,
    responseTimeout: Duration? = nil,
    maximumBodyBytes: Int? = nil,
    input: RouteInput? = nil,
    response: ResponseDeclaration? = nil,
    message: String? = nil
  ) {
    self.input = input
    self.response = response
    self.message = message
    self.method = method
    self.path = path
    self.handlerID = handlerID
    self.requirements = requirements
    self.gates = gates
    self.scope = scope
    self.disruptsHost = disruptsHost
    self.feature = feature
    self.body = body
    // A route that takes a file gets the upload deadline to receive it, from the one
    // declaration, so the two cannot be set apart.
    self.requestTimeout =
      requestTimeout ?? (body == .file ? RouteTable.uploadRequestTimeout : nil)
    self.responseTimeout = responseTimeout
    self.maximumBodyBytes = maximumBodyBytes
  }
}

/// How a route's request body is read.
package enum RequestBody: Sendable, Equatable {
  /// Collected into memory under `HTTPAPIConfiguration.maximumBodySize`. Every JSON route.
  case collected
  /// The route takes a file. A `multipart/form-data` body is read as it arrives, its file
  /// parts written to disk under `HTTPAPIConfiguration.maximumUploadSize`
  /// (see `UploadReceiver`), and it has `RouteTable.uploadRequestTimeout` to arrive in. A
  /// body in any other shape on the same route is collected.
  case file
}

package struct RouteGroup: Sendable {
  package let name: String
  /// Empty for the General group, whose routes sit directly under `/api/v1`.
  package let prefix: String
  package let requirements: RouteRequirements
  /// Switches every route in the group sits behind, checked before each route's own. A whole
  /// capability is gated by one edit here and cannot be half-gated by omission.
  package let gates: [RouteGate]
  package let responseTimeout: Duration?
  /// Mounts at the server root instead of under `/api/v<n>`.
  ///
  /// True for exactly one group: the landing page, which the reference serves at the root
  /// rather than as part of the versioned API. Keeping it a flag on
  /// the group rather than a special case in `buildRouter` means the path a request will
  /// actually hit is still derivable from the table alone, which is what
  /// `mountedRoutes()` and the parity extractor both depend on.
  package let mountsAtRoot: Bool
  /// Which API version this group mounts under.
  ///
  /// **v1 is the Node server's surface and nothing else.** Every route in it exists because
  /// the Electron server had it, which is what lets the parity harness diff the two tables
  /// as equals and what lets a client upgrade without noticing. A bug FIX belongs in v1: if
  /// this server answers a v1 route differently from the reference, one of them is wrong.
  /// New capability does not, however small and however additive it looks.
  ///
  /// **v2 is everything this server does that the Node server never did.** Its routes are
  /// still individually gated: by a feature flag, by `auth_mode`, by `#if DEBUG`,
  /// so the version is not a switch that turns them all on. It is where a client goes
  /// looking for what is new, and it keeps that question separable from "is this server
  /// still compatible".
  package let apiVersion: Int
  /// The paid feature every route in the group serves. Declared here rather than per route so a
  /// whole capability is gated by one edit and cannot be half-gated by omission.
  package let feature: PaidFeature?
  package let routes: [RouteDefinition]

  init(
    _ name: String,
    prefix: String = "",
    requires requirements: RouteRequirements = [],
    requiring gates: [RouteGate] = [],
    responseTimeout: Duration? = nil,
    mountsAtRoot: Bool = false,
    apiVersion: Int = 1,
    feature: PaidFeature? = nil,
    routes: [RouteDefinition]
  ) {
    self.name = name
    self.prefix = prefix
    self.requirements = requirements
    self.gates = gates
    self.responseTimeout = responseTimeout
    self.mountsAtRoot = mountsAtRoot
    self.apiVersion = apiVersion
    self.feature = feature
    self.routes = routes
  }
}

/// Identifies a handler without importing the controllers here, which keeps the table a
/// pure description that a test can read without standing up the server.
///
/// Deliberately NOT `ExpressibleByStringLiteral`. Every identifier is declared once in
/// `HandlerIDs.swift`, so the table and the controller that serves it reference the same
/// constant and a typo is a compile error rather than a route with no handler. The
/// initializer stays public because the raw form is still needed to read one back: from a
/// recorded fixture, or from the parity harness, but writing a new identifier means adding
/// it there.
package struct HandlerID: Hashable, Sendable {
  package let rawValue: String
  package init(_ value: String) { self.rawValue = value }
}
