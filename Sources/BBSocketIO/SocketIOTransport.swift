//  SocketIOTransport
//  The Hummingbird binding: `/socket.io/` over long-polling and websocket.
//
//  Deliberately the only file in this module that imports Hummingbird, matching how the HTTP
//  layer is split: the protocol, the session model and the state machine are all testable
//  without binding a port, and swapping the web framework touches this file and no other.
//
//  Why the routes are mounted here rather than added to `RouteTable`: the table is the
//  parity contract for `/api/v1`, diffed route-by-route against the Node server's. `/socket.io/`
//  is not part of that surface, and putting it in the table would make the parity harness
//  report a route the Node server's REST table does not have.
//
//  See `docs/EVENTS.md`.

import BBAuth
import Foundation
import HTTPTypes
import Hummingbird
import HummingbirdCore
import HummingbirdWebSocket
import Logging
import NIOCore
import WSCore

package struct SocketIOTransport: Sendable {

  private let engine: EngineIOServer
  private let logger: Logger
  /// The CORS headers for a request carrying this `Origin`.
  ///
  /// A closure rather than a policy type, so this target gains no dependency on BBHTTPAPI for
  /// one value. The RULE (which origins are allowed, and that a narrowed one implies
  /// `Vary: Origin`) lives in `CORSPolicy` and is applied here by the composition root, which
  /// is the one place that already sees both — rather than being re-implemented against the
  /// same setting, which is how narrowing the origin would leave the event stream wide open.
  ///
  /// The default is the wide-open set, so a caller that does not wire it — every test — gets
  /// the headers the v1 socket has always sent.
  private let corsHeaders: @Sendable (String?) -> HTTPFields

  package init(
    engine: EngineIOServer,
    corsHeaders: @escaping @Sendable (String?) -> HTTPFields = { _ in
      SocketIOTransport.defaultCORSHeaders
    },
    logger: Logger = Logger(label: "bluebubbles.socket.transport")
  ) {
    self.engine = engine
    self.corsHeaders = corsHeaders
    self.logger = logger
  }

  /// The path both transports live on. Trailing slash included: that is what clients
  /// request, and Socket.IO's own default.
  package static let path = "/socket.io/"

  // MARK: - Polling

  /// Mounts the long-polling endpoints.
  ///
  /// Polling is not a fallback here. Every Socket.IO client OPENS on polling and upgrades
  /// afterwards, so this path is on the critical path for every single connection,
  /// including the ones that end up on a websocket a moment later.
  /// - Note: the context must carry the remote address. That is not a convenience: without
  ///   it every handshake resolves as `.unresolved`, and the access control the engine now
  ///   applies degrades to global throttling with no per-client blocking at all. The HTTP
  ///   layer's `BBRequestContext` conforms for the same reason.
  package func mount<Context: RequestContext & RemoteAddressRequestContext>(
    on router: Router<Context>
  ) {
    router.on(RouterPath(Self.path), method: .get) { request, context in
      // The address alone, never the port: every request from one client arrives on a
      // different ephemeral port, so keying on it would give each its own counter and no
      // failure would ever accumulate. Matches `SocketAddress.bbClientAddress` on the HTTP
      // side and the websocket upgrade in `HTTPListener`.
      await self.handleGet(request, peerAddress: context.remoteAddress?.ipAddress)
    }
    router.on(RouterPath(Self.path), method: .post) { request, _ in
      await self.handlePost(request)
    }
    // Clients send a CORS preflight before the POST when they are running in a browser.
    router.on(RouterPath(Self.path), method: .options) { request, _ in
      var headers = self.corsHeaders(request.headers[.origin])
      // Narrowed, exactly as the REST preflight narrows it. `Access-Control-Allow-Headers: *`
      // tells a browser a cross-origin request may carry ANY header — `X-Forwarded-For`
      // included, and loopback is a trusted proxy by default — and a socket on the same
      // listener and the same port reflecting the wildcard reopens what the REST side
      // closed. See `CORSHeaderPolicy`.
      let allowed = Self.allowedRequestHeaders(
        requested: request.headers[.accessControlRequestHeaders])
      if allowed.isEmpty {
        headers[.accessControlAllowHeaders] = nil
      } else {
        headers[.accessControlAllowHeaders] = allowed
      }
      return Response(status: .noContent, headers: headers)
    }
  }

  private func handleGet(_ request: Request, peerAddress: String?) async -> Response {
    let query = Self.queryParameters(from: request.uri)
    let origin = request.headers[.origin]

    // No sid means "open a session"; a sid means "give me what you have".
    guard let sid = query["sid"] else {
      // The CONNECTION's address, with the forwarding header passed alongside rather than
      // instead of it. Taking `X-Forwarded-For` as the client address outright lets the
      // caller choose what is logged and, because the handshake is rate limited, whose
      // failures it is counted against. Which of the two to
      // believe is the access controller's decision and it already knows how to make it.
      switch await engine.open(
        query: query,
        clientAddress: peerAddress,
        forwardedFor: request.headers[.init("X-Forwarded-For")!]
      ) {
      case .established(_, let packets):
        return payloadResponse(packets, origin: origin)
      case .unknownSession:
        return unknownSessionResponse(origin: origin)
      }
    }

    switch await engine.poll(sid: sid) {
    case .established(_, let packets):
      return payloadResponse(packets, origin: origin)
    case .unknownSession:
      return unknownSessionResponse(origin: origin)
    }
  }

  /// The ceiling on anything a client sends: a long-poll body, and a websocket frame or
  /// message.
  ///
  /// NOT `maxPayload`. That number (100 MB) is what the handshake advertises and the limit on
  /// what the server may batch BACK to a client; applied to what comes IN, it let anyone who
  /// could reach the port make the server hold 100 MB per connection before checking who
  /// they were, and NIO reads a whole websocket frame into memory before any code here sees
  /// it. What a client actually sends is a handful of Engine.IO control packets (a CONNECT
  /// with an `auth` object, a PONG, an upgrade probe, a disconnect), none close to a
  /// kilobyte, and the client's `get-fcm-client` heartbeat, which is smaller still. The
  /// socket carries no client requests: the legacy socket API that took sends and attachment
  /// chunks over it is gone, and every inbound event but the heartbeat
  /// (`EngineIOServer.heartbeatEvent`) is dropped. 256 KB is generous by orders of magnitude
  /// and still bounded.
  ///
  /// One number for both transports, so a client cannot get round the cap on one by
  /// switching to the other.
  package static let maximumInbound = 256 * 1024

  /// What a POST whose body could not be read is answered with: 413 for the size limit and
  /// nothing else, 400 for a body that broke on the way in.
  static func status(forBodyFailure error: any Error) -> HTTPResponse.Status {
    error is NIOTooManyBytesError ? .contentTooLarge : .badRequest
  }

  private func handlePost(_ request: Request) async -> Response {
    let query = Self.queryParameters(from: request.uri)
    let origin = request.headers[.origin]
    guard let sid = query["sid"] else { return unknownSessionResponse(origin: origin) }

    // The session is resolved BEFORE the body is read. Resolved after, an unknown or expired
    // sid — anything at all, from anyone — would buy a full-size buffer first and only then
    // be rejected by `engine.receive`.
    guard await engine.session(sid) != nil else { return unknownSessionResponse(origin: origin) }

    // MATCHED ON THE TYPE, as `HTTPAPIBuilder.dispatch` does for REST. A `try?` answering
    // 413 for every failure tells a client that dropped mid-body or sent a broken chunked
    // encoding that its packet was too large, which is a diagnosis it acts on.
    // `NIOTooManyBytesError` is the one `collect(upTo:)` raises for the limit.
    let buffer: ByteBuffer
    do {
      buffer = try await request.body.collect(upTo: Self.maximumInbound)
    } catch {
      logger.debug(
        "Could not read a socket POST body",
        metadata: ["sid": .string(sid), "error": .string(String(describing: error))])
      return Response(status: Self.status(forBodyFailure: error), headers: corsHeaders(origin))
    }
    // Still through a `String`, and deliberately left that way. Splitting on the buffer's
    // bytes would save one copy, but `EngineIOPayload` is a pure codec with no NIO dependency
    // and adding one to save a copy of at most 256 KB is the wrong trade. The size is what
    // made this worth changing; the copy never was.
    let reply = await engine.receive(
      sid: sid, packets: EngineIOPayload.decode(String(buffer: buffer)))
    // Anything the client's packets produced is QUEUED rather than returned: the POST's
    // own response body is `ok` and nothing else, and a client reading a packet out of
    // it would be reading it off the wrong request.
    if !reply.packets.isEmpty, let session = await engine.session(sid) {
      for packet in reply.packets { await session.send(packet) }
    }
    if reply.shouldClose {
      await engine.close(sid: sid)
    }

    var headers = corsHeaders(origin)
    headers[.contentType] = "text/plain; charset=UTF-8"
    return Response(
      status: .ok, headers: headers, body: .init(byteBuffer: ByteBuffer(string: "ok"))
    )
  }

  // MARK: - WebSocket

  /// The channel-level upgrade decision.
  ///
  /// Made at the channel rather than through the router's `ws()` helper so the API's own
  /// request context does not have to conform to `WebSocketRequestContext`: the HTTP
  /// layer should not gain a websocket dependency to serve a path it does not own.
  package func shouldUpgrade(
    request: HTTPRequest
  ) -> Bool {
    guard let path = URLComponents(string: request.path ?? "")?.path else { return false }
    return path == Self.path || path == "/socket.io"
  }

  /// Whether a websocket connection owns the session from open (`direct`) or is probing an
  /// Engine.IO upgrade from an existing polling session (`upgrading`).
  package enum WebSocketMode: Sendable {
    case direct
    case upgrading
  }

  /// Drives one websocket connection: either a direct websocket session (`.direct`) or an
  /// Engine.IO polling-to-websocket upgrade (`.upgrading`).
  ///
  /// During an upgrade, ONLY `2probe` -> `3probe` is answered until `5` (`UPGRADE`) arrives.
  /// Starting the outbound drain loop before `5` would steal the active polling waiter and
  /// deliver frames on an un-upgraded socket, and closing the session if the probe socket
  /// drops before `5` would kill a healthy polling client. Once upgraded (or immediately for a
  /// direct websocket), both directions run concurrently and either ending tears down the
  /// session.
  package func handleWebSocket(
    sid: String,
    mode: WebSocketMode = .direct,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter
  ) async {
    guard let session = await engine.session(sid) else {
      logger.debug("WebSocket upgrade for an unknown session", metadata: ["sid": .string(sid)])
      return
    }

    let (readyStream, readyContinuation) = AsyncStream<Bool>.makeStream()
    var ownsSession = mode == .direct

    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        await self.runWebSocketReader(
          sid: sid,
          session: session,
          mode: mode,
          inbound: inbound,
          outbound: outbound,
          ready: readyContinuation
        )
      }

      var readyIterator = readyStream.makeAsyncIterator()
      guard await readyIterator.next() == true else { return }
      ownsSession = true

      group.addTask {
        await self.runWebSocketWriter(session: session, outbound: outbound)
      }

      // The first task to finish ends the connection; the other is canceled.
      await group.next()
      group.cancelAll()
    }

    if ownsSession {
      await engine.close(sid: sid)
    }
  }

  /// Reads inbound websocket frames: handles the Engine.IO probe/upgrade handshake when `mode`
  /// is `.upgrading`, flushes queued packets once upgraded, then forwards frames to the engine.
  private func runWebSocketReader(
    sid: String,
    session: EngineIOSession,
    mode: WebSocketMode,
    inbound: WebSocketInboundStream,
    outbound: WebSocketOutboundWriter,
    ready: AsyncStream<Bool>.Continuation
  ) async {
    var upgraded = mode == .direct
    if upgraded {
      guard await flushPendingUpgrade(sid: sid, outbound: outbound) else {
        ready.yield(false)
        ready.finish()
        return
      }
      ready.yield(true)
      ready.finish()
    }

    do {
      for try await frame in inbound.messages(maxSize: Self.maximumInbound) {
        guard case .text(let text) = frame else { continue }
        if !upgraded {
          switch try await handleProbeFrame(text, sid: sid, outbound: outbound) {
          case .continueProbing: continue
          case .upgraded:
            upgraded = true
            ready.yield(true)
            ready.finish()
          case .aborted:
            ready.yield(false)
            ready.finish()
            return
          }
          continue
        }
        let reply = await engine.receive(sid: sid, packets: [text])
        for packet in reply.packets { try await outbound.write(.text(packet)) }
        if reply.shouldClose { break }
      }
    } catch {
      // A dropped connection is ordinary. It is not worth an alert and barely worth a log line.
    }

    if upgraded {
      await session.close(.normal)
    } else {
      ready.yield(false)
      ready.finish()
    }
  }

  private enum ProbeStep {
    case continueProbing
    case upgraded
    case aborted
  }

  /// Processes one text frame on a candidate upgrade websocket before `5` (`UPGRADE`).
  private func handleProbeFrame(
    _ text: String,
    sid: String,
    outbound: WebSocketOutboundWriter
  ) async throws -> ProbeStep {
    guard let packet = EngineIOPacket.decode(text) else { return .continueProbing }
    switch packet.type {
    case .ping:
      guard let pong = await engine.probeUpgrade(sid: sid, payload: packet.payload) else {
        return .aborted
      }
      try await outbound.write(.text(pong))
      return .continueProbing
    case .upgrade:
      guard await flushPendingUpgrade(sid: sid, outbound: outbound) else { return .aborted }
      return .upgraded
    default:
      return .continueProbing
    }
  }

  /// Moves `sid` onto the websocket and writes every frame that was queued during the upgrade.
  ///
  /// Returning false after `beginWebSocket` drained frames closes the session so a broken
  /// write cannot leave a half-upgraded session behind.
  private func flushPendingUpgrade(
    sid: String, outbound: WebSocketOutboundWriter
  ) async -> Bool {
    guard let pending = await engine.beginWebSocket(sid: sid) else { return false }
    do {
      for packet in pending { try await outbound.write(.text(packet)) }
      return true
    } catch {
      await engine.close(sid: sid)
      return false
    }
  }

  /// Drains outbound packets from `session` onto the upgraded websocket until closed or write
  /// failure.
  private func runWebSocketWriter(
    session: EngineIOSession, outbound: WebSocketOutboundWriter
  ) async {
    while await !session.isClosed {
      let packets = await session.drain(waitingUpTo: .seconds(30))
      guard !packets.isEmpty else { continue }
      for packet in packets {
        do {
          try await outbound.write(.text(packet))
        } catch {
          await session.close(.normal)
          return
        }
      }
    }
  }

  /// Opens a session for a client that connected straight to the websocket.
  ///
  /// EIO3 clients can be configured websocket-only and never poll at all, so a websocket
  /// request with no `sid` is a handshake rather than an error.
  /// - Parameter forwardedFor: the upgrade request's `X-Forwarded-For`, threaded through
  ///   for the same reason the polling handshake threads it: the access controller decides
  ///   which of the two addresses to believe, and it cannot decide from one of them. Without
  ///   it a websocket-only client behind a loopback tunnel resolved as `.unresolved` — the
  ///   peer IS a trusted proxy and no header was offered — so per-client blocking never
  ///   engaged for it and only the degraded global throttle applied. Safe in direction, and
  ///   a real weakening of the control for a real client shape: EIO3 clients can be
  ///   configured websocket-only and never poll at all.
  package func openForWebSocket(
    query: [String: String],
    clientAddress: String?,
    forwardedFor: String? = nil,
    outbound: WebSocketOutboundWriter
  ) async -> String? {
    switch await engine.open(
      query: query, clientAddress: clientAddress, forwardedFor: forwardedFor
    ) {
    case .established(let sid, let packets):
      do {
        for packet in packets { try await outbound.write(.text(packet)) }
      } catch {
        await engine.close(sid: sid)
        return nil
      }
      // Do not drain `session.upgrade()` here: EIO3 replay history and any live broadcasts
      // admitted during `open` sit in the session queue and are flushed by `handleWebSocket`.
      guard await engine.session(sid) != nil else { return nil }
      return sid
    case .unknownSession:
      return nil
    }
  }

  // MARK: - Responses

  /// What this transport sends when nothing has configured it: wide open, which is what it
  /// has always sent and what the reference sends.
  package static var defaultCORSHeaders: HTTPFields {
    var headers = HTTPFields()
    headers[.accessControlAllowOrigin] = "*"
    headers[.accessControlAllowMethods] = "GET, POST, OPTIONS"
    return headers
  }

  /// The headers a browser may assert on a socket request, from the ones it asked for: the
  /// same rule, from the same list, as the REST preflight (`ForwardingHeaders`).
  static func allowedRequestHeaders(requested: String?) -> String {
    ForwardingHeaders.reflectable(requested: requested)
  }

  /// Instance methods, not statics, because the CORS headers now depend on the request's
  /// `Origin` and so on this transport's configured policy.
  func payloadResponse(_ packets: [String], origin: String?) -> Response {
    var headers = corsHeaders(origin)
    headers[.contentType] = "text/plain; charset=UTF-8"
    return Response(
      status: .ok,
      headers: headers,
      body: .init(byteBuffer: ByteBuffer(string: EngineIOPayload.encode(packets)))
    )
  }

  /// Engine.IO code 1: "Session ID unknown". The client's correct response is to open a
  /// new session, which is why this is a 400 with a body rather than a 404: a 404 reads
  /// as "no such endpoint" and clients stop retrying.
  func unknownSessionResponse(origin: String?) -> Response {
    var headers = corsHeaders(origin)
    headers[.contentType] = "application/json"
    return Response(
      status: .badRequest,
      headers: headers,
      body: .init(
        byteBuffer: ByteBuffer(
          string: #"{"code":1,"message":"Session ID unknown"}"#
        ))
    )
  }

  /// Parses a raw request target, for the channel-level upgrade decision, which sees an
  /// `HTTPRequest` and its path string rather than a routed `Request`.
  ///
  /// Both of these go through `QueryStringDecoder`, the same one the HTTP API uses, and
  /// both decode EXACTLY ONCE. Reading `URLComponents.queryItems` or Hummingbird's
  /// `uri.queryParameters` and then decoding the result again is the double-decode bug the
  /// current server has: a password containing a literal `%` followed by two hex digits
  /// comes out corrupted, and the user has no way to see why their password stopped
  /// working.
  package static func queryParameters(fromPath path: String) -> [String: String] {
    guard let separator = path.firstIndex(of: "?") else { return [:] }
    return QueryStringDecoder.parse(String(path[path.index(after: separator)...]))
  }

  static func queryParameters(from uri: URI) -> [String: String] {
    QueryStringDecoder.parse(uri.query.map { String($0) } ?? "")
  }
}
