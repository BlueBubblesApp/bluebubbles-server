//  HTTPAPIBuilder
//  The router: mounts the route table on Hummingbird and runs a request through its stages.
//
//  Not the server. The listener is `HTTPListener` in BBHTTPServer; this builds the
//  `Router` it serves. Deliberately thin: everything that decides behavior (the route table,
//  the stages in `Stages.swift`, the error envelope in `ErrorRenderer`) lives in files that do
//  not import Hummingbird, so it can all be tested without standing up a server and so swapping
//  the HTTP layer would touch these files and no others.
//
//  This file mounts the table and runs a request through its stages, in order (`dispatch`).
//  The framework-shaped details clients can observe sit beside it: `?pretty`, gzip and the
//  envelope in `HTTPAPIBuilder+Response`, Content-Disposition and file streaming in
//  `FileResponse`, wide-open CORS in `CORS`. The 504 body is built here.
//
//  See `docs/agents/api.md`.

import BBAuth
import BBCore
import BBLicenseModel
import Foundation
import Hummingbird
import HummingbirdCore
import Logging
import NIOCore
import NIOPosix

/// What the listener is configured with beyond the route table.
///
/// No timeouts: those are per route, declared in `RouteTable` and resolved by
/// `ResolvedRoute`. A server-wide value here would be a second source nothing reads.
package struct HTTPAPIConfiguration: Sendable {
  /// Which browser origins may read a response. `*` by default, which is what the reference
  /// sends; `cors_allowed_origin` is the setting behind it. See `CORSPolicy`, including why
  /// narrowing this cannot refuse a non-browser client.
  package var allowedOrigin: String

  /// The parsed form of `allowedOrigin`. A computed property rather than a stored one so the
  /// two cannot be set independently and disagree.
  package var corsPolicy: CORSPolicy { CORSPolicy(configured: allowedOrigin) }
  /// The most a body collected into memory may be: 100 MB. Every body but a file upload is
  /// one, and so are the text fields of an upload.
  package var maximumBodySize: Int
  /// The most the files of one upload may total: 1 GiB, which is what the reference accepts
  /// for a file, so no upload it took is refused here. Far above the collected ceiling
  /// because it costs disk, not memory: see `UploadReceiver`.
  package var maximumUploadSize: Int
  /// Where an upload's files are written as they arrive. The upload store's directory, so
  /// that a handler keeping one moves it within a volume and the store's sweep covers it.
  package var uploadDirectory: URL

  package init(
    allowedOrigin: String = "*",
    maximumBodySize: Int = 100 * 1024 * 1024,
    maximumUploadSize: Int = 1024 * 1024 * 1024,
    uploadDirectory: URL = ApplicationSupport.uploads
  ) {
    self.allowedOrigin = allowedOrigin
    self.maximumBodySize = maximumBodySize
    self.maximumUploadSize = maximumUploadSize
    self.uploadDirectory = uploadDirectory
  }
}

// MARK: - Mounting

package struct HTTPAPIBuilder: Sendable {

  private let configuration: HTTPAPIConfiguration
  private let authentication: AuthenticationStage
  /// What a route declaring `.mcpToken` is admitted by, in place of `authentication`. Nil on
  /// a server composed without MCP, which then refuses to mount such a route.
  private let mcp: MCPAccessStage?
  private let privateAPI: PrivateAPIStage
  /// The switches a route declares with `requiring:`. See `RouteGateStage`.
  private let gates: RouteGateStage
  /// `.chatDatabase`, checked last, immediately before the handler. See `ChatDatabaseStage`.
  private let chatDatabase: ChatDatabaseStage
  private let license: LicenseStage
  private let metrics: RequestMetrics
  /// Called when an AUTHENTICATED request arrives, which is the server's only evidence that
  /// a real client is around right now.
  ///
  /// Two things downstream need it and neither can observe it for itself: the proxy, so a
  /// tunnel is not recycled while somebody is using it, and the Firebase restart poll, which
  /// runs every five seconds while a client is active and every minute when none is. Both
  /// read this timestamp; without it the tunnel would treat a busy server as idle and the
  /// restart button would take up to a minute to do anything.
  ///
  /// Deliberately after authentication: an unauthenticated probe, including a port scanner,
  /// is not a client and must not hold either behavior open.
  private let onClientActivity: @Sendable () async -> Void
  /// Called once per request, on the way out, with what the audit log needs to know: the
  /// route, the method, the status and who asked. Synchronous and never awaited: it runs in
  /// the request's `defer`, and the audit recorder hands the record on without waiting.
  private let onRequestCompleted: @Sendable (RequestAuditRecord) -> Void
  private let logger: Logger

  package init(
    configuration: HTTPAPIConfiguration,
    authentication: AuthenticationStage,
    mcp: MCPAccessStage? = nil,
    privateAPI: PrivateAPIStage,
    gates: RouteGateStage,
    chatDatabase: ChatDatabaseStage,
    license: LicenseStage = .unenforced,
    metrics: RequestMetrics = RequestMetrics(),
    onClientActivity: @escaping @Sendable () async -> Void = {},
    onRequestCompleted: @escaping @Sendable (RequestAuditRecord) -> Void = { _ in },
    logger: Logger = Logger(label: "bluebubbles.http")
  ) {
    self.configuration = configuration
    self.authentication = authentication
    self.mcp = mcp
    self.privateAPI = privateAPI
    self.gates = gates
    self.chatDatabase = chatDatabase
    self.license = license
    self.metrics = metrics
    self.onClientActivity = onClientActivity
    self.onRequestCompleted = onRequestCompleted
    self.logger = logger
  }

  /// Builds the router from the table.
  ///
  /// `additionalGroups` is where AdditiveRoutes enter, and it is a parameter rather than
  /// being folded into RouteTable.groups so that the parity harness can mount ONLY the
  /// table and diff it against the Node server's route list. Anything additive has to be
  /// passed in explicitly by the composition root.
  package func buildRouter(
    registry: HandlerRegistry,
    additionalGroups: [RouteGroup] = []
  ) throws -> Router<BBRequestContext> {
    let groups = RouteTable.alwaysMounted + additionalGroups
    let routes = RouteTable.resolve(groups)

    // Strict for the API surface, tolerant for the root.
    //
    // An API route with no controller must refuse to start: it is in the contract, and a
    // 404 there reads to a client as a client bug. The landing page is not in the
    // contract: it is a page for a browser, so a router assembled without it (which is
    // every test that builds its own registry) mounts what it has rather than throwing.
    // The composition root refuses earlier, in `RunningServer.start`, with the same list.
    let contractGroups = groups.filter { !$0.mountsAtRoot }
    let missing = registry.missing(for: contractGroups)
    guard missing.isEmpty else { throw HTTPMountError.unregisteredHandlers(missing) }

    // A route that takes an MCP token cannot be served by the server's own chain: mounted
    // without the stage it would accept the password, or nothing. Refused like a route with
    // no controller.
    let tokenRoutes = routes.filter { $0.requirements.contains(.mcpToken) }
    guard mcp != nil || tokenRoutes.isEmpty else {
      throw HTTPMountError.mcpStageMissing(tokenRoutes.map(\.handlerID))
    }

    let router = Router(context: BBRequestContext.self)
    router.add(
      middleware: CORSMiddleware(
        policy: configuration.corsPolicy, exemptPaths: Set(tokenRoutes.map(\.path))))

    for route in routes {
      guard let handler = registry.handler(for: route.handlerID) else { continue }

      // Registration order follows declaration order, which is what preserves the
      // literal-before-parameter precedence the table encodes.
      // Failable, and a failure here means the route table names a method that
      // does not exist. Throwing beats dropping the route: a silently unmounted
      // endpoint would show up as a 404 in production and diff against the Node
      // route table only if someone happened to re-run the comparison.
      guard let method = HTTPRequest.Method(rawValue: route.method.rawValue) else {
        throw HTTPMountError.unrecognizedMethod(
          method: route.method.rawValue, path: route.path
        )
      }

      router.on(RouterPath(route.path), method: method) { request, requestContext in
        try await self.dispatch(
          request: request, route: route,
          // Taken from the router's own match rather than re-parsed from the
          // path. Re-deriving them here would be a second, subtly different
          // implementation of the matching the router already did, and the
          // one place they disagreed would be a route that 404s or, worse,
          // reads the wrong segment.
          pathParameters: Self.pathParameters(from: requestContext),
          peerAddress: requestContext.remoteAddress?.bbClientAddress,
          handler: handler
        )
      }
    }

    return router
  }

  /// The `:name` segments the router captured.
  ///
  /// Percent-decoding is left to the caller (`requirePathParameter`), not done here: a
  /// handful of routes want the raw value, and decoding twice would turn a literal `%2F`
  /// in an address into a path separator.
  private static func pathParameters(
    from context: BBRequestContext
  ) -> [String: String] {
    var parameters: [String: String] = [:]
    for (key, value) in context.parameters {
      parameters[String(key)] = String(value)
    }
    return parameters
  }

  // MARK: - Dispatch

  /// One request, through every stage in order: admission and the credential, the license, the
  /// helper and the route's gates, the body, validation, the database, the handler, and the
  /// response. Each stage is its own function below; this one owns the order and the two things
  /// every outcome shares, the 504 and the record written on the way out.
  private func dispatch(
    request: Request,
    route: ResolvedRoute,
    pathParameters: [String: String],
    peerAddress: String?,
    handler: @escaping RouteHandler
  ) async throws -> Response {
    let template = route.path
    var trace = RequestTrace(peerAddress: peerAddress)
    defer { finish(trace, route: route) }

    var context = APIRequestContext(
      method: route.method,
      path: request.uri.path,
      queryParameters: Self.queryParameters(from: request.uri),
      pathParameters: pathParameters,
      headers: Self.headers(from: request),
      peerAddress: peerAddress,
      authority: request.head.authority,
      // Carried so a failure is recorded against the ROUTE rather than against the path the
      // caller sent, which on a chat or handle route is somebody's address. The access line
      // uses the template for the same reason. See `APIRequestContext.auditPath`.
      routeTemplate: template,
      body: nil
    )
    // An upload's files belong to the request: whatever the handler did not move is deleted
    // on every way out, a refusal and a timeout included.
    defer {
      if case .success(let form) = context.multipart { UploadReceiver.discard(form) }
    }

    do {
      try await authenticate(&context, route: route, trace: &trace)
      try await checkEntitlements(context, route: route)
      try await readBody(of: request, for: route, into: &context)
      // VALIDATION, after the body and before the handler, which is where the reference runs
      // it: its validators are middleware between the router and the controller, so a
      // refusal here never reaches a handler and never touches Messages. A no-op for a route
      // the reference does not validate.
      try Self.validate(context, for: route.route, logger: logger)
      // The database, last: at the point a handler would check it, so a body the
      // validator refuses is still a 400 on a server without Full Disk Access.
      try await chatDatabase.check(route.requirements)

      let result = try await run(handler, for: context, route: route, trace: trace)
      try ResponseDeclarationCheck.check(result, against: route.route)
      // Building the response can still fail (a file that can no longer be opened), so the
      // request has not succeeded until it is built.
      let response = try Self.response(
        for: result,
        encoding: context.responseEncoding,
        handler: route.handlerID
      )
      trace.failed = false
      trace.isRoutine = result.isRoutine
      trace.status = Int(response.status.code)
      return response

    } catch {
      return try failureResponse(for: error, route: route, context: context, trace: &trace)
    }
  }

  /// The response for a request that failed at any stage: the documented 504, the router's
  /// own 404 or status, or the rendered envelope.
  private func failureResponse(
    for error: any Error, route: ResolvedRoute, context: APIRequestContext,
    trace: inout RequestTrace
  ) throws -> Response {
    switch error {
    case is TimedOut:
      // The documented 504 body, whose `message` embeds the elapsed milliseconds. Built by
      // hand rather than through `ErrorRenderer` for exactly that reason.
      let milliseconds = (ContinuousClock.now - trace.started).milliseconds
      trace.status = 504
      logger.warning(
        "Request timed out",
        metadata: [
          "path": .string(route.path),
          "ms": .stringConvertible(milliseconds),
        ])
      return try Self.jsonResponse(
        status: 504,
        envelope: GatewayTimeout.envelope(afterMilliseconds: milliseconds),
        encoding: context.responseEncoding.uncompressed
      )
    case is MCPAccessStage.Unreachable:
      // The router's own answer for a path it does not have, rather than the envelope: the
      // caller is not to learn that the route exists.
      trace.status = 404
      throw Hummingbird.HTTPError(.notFound)
    case let answer as RouterStatus:
      // A handler answering as an unmounted path would; see `RouterStatus`.
      trace.status = answer.code
      throw Hummingbird.HTTPError(.init(code: answer.code))
    default:
      let (rendered, envelope) = ErrorRenderer.render(error, logger: logger)
      trace.status = rendered
      var response = try Self.jsonResponse(
        status: rendered, envelope: envelope, encoding: context.responseEncoding.uncompressed
      )
      // RFC 6750: a 401 from a route that takes a bearer token says so. The body stays the
      // envelope; an MCP client reads the status and this header.
      if rendered == 401, route.requirements.contains(.mcpToken) {
        response.headers[.wwwAuthenticate] = MCPAccessStage.challenge
      }
      return response
    }
  }

  /// What `dispatch` learns about a request as its stages run, read once on the way out.
  ///
  /// One value the stages update in place, because the record has to be built from whatever
  /// was known when the request ended, success or failure: a refused request is recorded with
  /// its 401 beside the ones that succeeded.
  struct RequestTrace {
    let started = ContinuousClock.now
    /// One identifier per request, so the audit log can join this request's transport record
    /// to the domain records written while it was handled. Minted before anything can throw,
    /// so a refused request has one too.
    let requestID = UUID().uuidString.lowercased()
    /// The connection's peer, as it arrived. The access line names this.
    let peerAddress: String?
    /// The peer until access control resolves an identity, which honors a trusted proxy's
    /// forwarding header and so names the client rather than the tunnel in front of it. The
    /// audit record names this.
    var resolvedClient: String?
    /// Whether the credential stages completed with a principal. A scope refusal leaves it
    /// false although a credential was accepted: the request was not admitted.
    var isAuthenticated = false
    var failed = true
    /// See `RouteResult.raw`.
    var isRoutine = false
    var status = 500

    init(peerAddress: String?) {
      self.peerAddress = peerAddress
      self.resolvedClient = peerAddress
    }
  }

  /// The metrics sample, the audit record and the access line, once per request.
  ///
  /// Synchronous: it runs in `dispatch`'s `defer`. The audit recorder hands the record on
  /// without waiting, and the metrics sample is a fire-and-forget hop to its actor.
  private func finish(_ trace: RequestTrace, route: ResolvedRoute) {
    let template = route.path
    let elapsed = ContinuousClock.now - trace.started
    let failed = trace.failed
    Task { await metrics.record(routeTemplate: template, duration: elapsed, failed: failed) }
    guard !trace.isRoutine else { return }
    onRequestCompleted(
      RequestAuditRecord(
        requestID: trace.requestID, method: route.method, routeTemplate: template,
        handlerID: route.handlerID, status: trace.status, duration: elapsed,
        clientAddress: trace.resolvedClient, isAuthenticated: trace.isAuthenticated
      ))
    // The route TEMPLATE, never the resolved path or the query: a handle route's path is a
    // phone number and the query is where `?password=` lives.
    logger.debug(
      "Request",
      metadata: [
        "method": .string(route.method.rawValue),
        "path": .string(template),
        "status": .stringConvertible(trace.status),
        "ms": .stringConvertible(elapsed.milliseconds),
        "client": .string(trace.peerAddress ?? "-"),
      ])
  }

  /// Admission, then the credential and its scope.
  ///
  /// ADMIT RUNS FOR EVERY ROUTE, including `.unauthenticated` ones. The blocklist is a
  /// property of the CALLER, not of the credential, and a route that asks for no credential
  /// is not a route that wants to serve someone who has been blocked: `GET /` reads a file
  /// off disk and returns it. It also resolves `context.identity`, which every route wants.
  /// Cheap: an address lookup and a map read, no credential work.
  ///
  /// The stages run under this request's audit context, so a refusal they record joins the
  /// transport record by request id. The actor is the PEER here; the resolved identity is not
  /// known until `admit` has run.
  private func authenticate(
    _ context: inout APIRequestContext,
    route: ResolvedRoute,
    trace: inout RequestTrace
  ) async throws {
    let requirements = route.requirements
    let preliminary = AuditContext(
      actor: .client(address: trace.peerAddress), source: .http,
      requestID: trace.requestID, route: route.path)
    try await AuditContext.with(preliminary) {
      do {
        try await authentication.admit(&context)
      } catch let refused as Unauthorized {
        // Admission's one refusal is a blocked caller. On the MCP route that is a reason the
        // connect panel shows; see `MCPAccessStage`.
        if requirements.contains(.mcpToken) { mcp?.reportBlocked() }
        throw refused
      }
      if case .address(let resolved) = context.identity { trace.resolvedClient = resolved }

      if requirements.contains(.mcpToken) {
        // `buildRouter` refuses to mount such a route without the stage, so a missing one
        // here is a router nothing built.
        guard let mcp else { throw MCPAccessStage.Unreachable() }
        // Reach, Origin and the stdio bridge's switch BEFORE the credential, in that order: a
        // caller the route is not exposed to learns nothing, a web page is refused, a bridge
        // the operator has not allowed is refused without its token counting as used, and
        // none costs a token lookup or counts as a failed attempt. See `MCPAccessStage`.
        try await mcp.checkReach(&context)
        try mcp.refuseBrowserRequests(context)
        try await mcp.refuseStdioBridgeIfOff(context)
        try await mcp.authentication.verifyCredential(&context)
        try mcp.authentication.authorize(context, scope: route.route.scope)
        await onClientActivity()
      } else if requirements.contains(.optionalAuthentication) {
        // The CREDENTIAL is best effort. A caller with a valid password gets a principal and
        // the handler can act on it; one enrolling with a one-time code has no password to
        // send and must still reach the handler. Swallowing that failure is the whole point:
        // the handler decides, because only it knows which of the two doors this caller is
        // using.
        try? await authentication.verifyCredential(&context)
        if context.principal != nil { await onClientActivity() }
      } else if !requirements.contains(.unauthenticated) {
        try await authentication.verifyCredential(&context)
        try authentication.authorize(context, scope: route.route.scope)
        await onClientActivity()
      }
    }
    trace.isAuthenticated = context.principal != nil
  }

  /// The license, then the Private API, then the route's gates.
  ///
  /// AFTER authentication and scope, so an unauthenticated prober learns nothing about what
  /// this server pays for. The license BEFORE the helper, because a license problem is the
  /// more actionable of the two: it is true whether or not a helper happens to be connected,
  /// and it is the one the user can fix by deciding something.
  ///
  /// The gates AFTER the helper, the order a check at the top of the handler would have: a
  /// FaceTime route with the helper down and the switch off answers the helper's 500.
  /// BEFORE the body, so a refusal costs no upload.
  private func checkEntitlements(
    _ context: APIRequestContext, route: ResolvedRoute
  ) async throws {
    try await license.check(route.feature, context: context)
    if route.requirements.contains(.privateAPI) {
      if route.gates.contains(.faceTime) {
        try await privateAPI.checkFaceTime()
      } else {
        try await privateAPI.check()
      }
    }
    try await gates.check(route.gates)
  }

  /// The body, read only once the caller has been admitted.
  ///
  /// The cap bounds ONE request and nothing bounds how many arrive at once, so reading bodies
  /// before admission would let N unauthenticated connections cost N times the cap for as
  /// long as the request timeout allows. No earlier stage reads the body: the auth chain
  /// reads the query, the headers and the peer, and the two `.optionalAuthentication` routes
  /// carry their `client_secret` in the body for the handler to check.
  ///
  /// A route that takes a file reads a multipart form as it arrives (`receiveUpload`); every
  /// other body, and any other shape on those routes, is collected (`collectBody`).
  ///
  /// DELETE IS INCLUDED: `chat.clearHistory` requires `{"confirm": true}`,
  /// `chat.removeParticipant` takes the address, and `contact.delete` and
  /// `facetime.invalidateLinks` take the batch to act on. GET is not: a GET body has no
  /// defined meaning and no handler reads one.
  ///
  /// A body slower than the route's request timeout throws `TimedOut`, which `dispatch`
  /// answers with its 504.
  private func readBody(
    of request: Request, for route: ResolvedRoute, into context: inout APIRequestContext
  ) async throws {
    guard route.method != .get else { return }
    if route.route.body == .file,
      let contentType = context.header("content-type"),
      contentType.lowercased().contains("multipart/form-data"),
      // A form with no boundary cannot be read as it arrives. It is collected, and the
      // handler refuses it in its own words, as it does on any route.
      let boundary = MultipartForm.boundary(in: contentType)
    {
      context.multipart = try await receiveUpload(of: request, for: route, boundary: boundary)
    } else {
      context.body = try await collectBody(of: request, for: route)
    }
  }

  /// A multipart form on a route that takes a file, its files written to disk as they arrive.
  ///
  /// A body that DECLARES more than both ceilings together is refused before a byte of it is
  /// read: the client learns at once, rather than after sending a gigabyte, and the server
  /// writes nothing. A body that declares nothing, or lies, meets the same ceilings as its
  /// bytes arrive.
  ///
  /// A form that cannot be read comes back as a failure rather than a throw. See
  /// `APIRequestContext.multipart`.
  private func receiveUpload(
    of request: Request, for route: ResolvedRoute, boundary: String
  ) async throws -> Result<MultipartForm, MultipartForm.MultipartError>? {
    let receiver = UploadReceiver(
      directory: configuration.uploadDirectory,
      maximumFileBytes: configuration.maximumUploadSize,
      maximumFieldBytes: configuration.maximumBodySize)
    if let declared = request.headers[.contentLength].flatMap({ Int($0) }),
      declared > receiver.maximumFileBytes + receiver.maximumFieldBytes
    {
      throw PayloadTooLarge(limit: receiver.maximumFileBytes)
    }
    do {
      let form = try await withTimeout(route.requestTimeout) {
        let received = try await receiver.receive(request.body, boundary: boundary)
        // If the timeout raced `receive` returning, discard the files before propagating
        // cancellation so no temporary upload is stranded on disk.
        if Task.isCancelled {
          if let received { UploadReceiver.discard(received) }
          throw CancellationError()
        }
        return received
      }
      return form.map { .success($0) }
    } catch let unreadable as MultipartForm.MultipartError {
      return .failure(unreadable)
    }
  }

  /// A body collected into memory, under `maximumBodySize` or the route's own lower ceiling.
  private func collectBody(
    of request: Request, for route: ResolvedRoute
  ) async throws -> Data? {
    // A route may declare a lower ceiling than the server's, never a higher one.
    let limit = min(
      route.route.maximumBodyBytes ?? configuration.maximumBodySize,
      configuration.maximumBodySize)
    do {
      var buffer = try await withTimeout(route.requestTimeout) {
        try await request.body.collect(upTo: limit)
      }
      // `.noCopy` hands back a `Data` that REFERENCES the buffer's storage rather than a
      // second copy of it, which halves what a large body costs: copying while the buffer
      // is still live peaks a 100 MB body at 200 MB. Safe because nothing writes to the
      // buffer afterwards: the handler reads it once and it is released with the request.
      return buffer.readData(length: buffer.readableBytes, byteTransferStrategy: .noCopy)
    } catch is NIOTooManyBytesError {
      // MATCHED ON THE TYPE. `NIOTooManyBytesError` is the one `collect(upTo:)` raises for
      // the limit; anything else (a client that disconnected mid-body, a malformed chunked
      // encoding) propagates to the renderer as what it is. A 413 is a diagnosis the client
      // acts on, shrinking the file and retrying a request whose size was never the problem.
      throw PayloadTooLarge(limit: limit)
    }
  }

  /// The handler, AS THIS CLIENT, under the route's response timeout.
  ///
  /// Anything it writes (a setting, a webhook, a scheduled message) is recorded against the
  /// caller and joined to this request. See `AuditContext`.
  private func run(
    _ handler: @escaping RouteHandler,
    for context: APIRequestContext,
    route: ResolvedRoute,
    trace: RequestTrace
  ) async throws -> RouteResult {
    let auditContext = AuditContext(
      actor: .client(address: trace.resolvedClient), source: .http,
      requestID: trace.requestID, route: route.path)
    return try await withTimeout(route.responseTimeout) {
      try await AuditContext.with(auditContext) { try await handler(context) }
    }
  }
}
