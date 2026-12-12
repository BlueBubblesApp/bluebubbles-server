//  HTTPEdgeTests
//  What the HTTP layer itself puts on the wire, as distinct from what a handler computed.
//
//  Deliberately says NOTHING about entity fields. Whether a message carries `dateEdited`
//  depends on the macOS schema underneath, `SchemaProfile` decides it, and
//  `SchemaGatingTests` pins it per profile: asserting it again here would be a second,
//  version-sensitive copy of that contract which would rot the first time Apple moved a
//  column.
//
//  Everything below is version-INDEPENDENT: the envelope, the pagination metadata, the
//  status codes, the error vocabulary, the CORS headers. It is also the part clients parse
//  before they ever look at a payload, and none of it was asserted anywhere: the handlers
//  and the middleware sat at 0% coverage while 1459 tests passed.

import BBAuth
import BBContacts
import BBCore
import BBSerialization
import BBTestHTTP
import Foundation
import Hummingbird
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers
@testable import BBInterfaces

@Suite("HTTP edge")
struct HTTPEdgeTests {

  // MARK: - Harness

  /// The real listener and router, through `TestHTTPServer`. Open: this is testing the
  /// envelope, and an auth failure would mask every result.
  private func withServer(
    registry: HandlerRegistry,
    groups: [RouteGroup],
    configuration: HTTPAPIConfiguration = HTTPAPIConfiguration(),
    _ body: (Int) async throws -> Void
  ) async throws {
    try await TestHTTPServer.run(
      registry: registry, groups: groups, configuration: configuration, body)
  }

  private func registry(
    _ id: HandlerID, _ handler: @escaping RouteHandler
  ) -> HandlerRegistry {
    TestHTTPServer.registry(id, handler)
  }

  private static func send(
    port: Int, method: String = "GET", path: String, body: Data? = nil
  ) async throws -> TestHTTPServer.Reply {
    try await TestHTTPServer.send(port: port, method: method, path: path, body: body)
  }

  private func group(
    _ routes: [RouteDefinition], responseTimeout: Duration? = nil
  ) -> RouteGroup {
    RouteGroup("Edge", prefix: "edge", responseTimeout: responseTimeout, routes: routes)
  }

  // MARK: - How a body is carried

  @Test("A large body arrives at the handler byte-for-byte intact")
  func largeBodySurvivesTheNoCopyTransfer() async throws {
    // `context.body` is now a `.noCopy` `Data` that REFERENCES the collected `ByteBuffer`
    // rather than duplicating it: `Data(buffer.readableBytesView)` allocated a second copy of
    // the whole body while the buffer was still live, so a 100 MB upload peaked at 200 MB
    // before a byte reached disk.
    //
    // The risk a no-copy transfer carries is aliasing — a `Data` that outlives, or is
    // invalidated by, the storage behind it. This is the assertion that would catch it:
    // a body large enough to span several reads, checked for length AND content, after the
    // handler has had it. A truncated or garbled body would be invisible to a test that only
    // asserted the status.
    let payload = String(repeating: "abcdefghij", count: 200_000)  // 2 MB
    let received = ReceivedBody()

    let registry = registry(HandlerID("edge.body")) { request in
      await received.record(request.body)
      return .data(nil)
    }

    try await withServer(
      registry: registry,
      groups: [
        group([
          RouteDefinition(.post, "body", HandlerID("edge.body"), requires: .unauthenticated)
        ])
      ]
    ) { port in
      let reply = try await Self.send(
        port: port, method: "POST", path: "/api/v1/edge/body", body: Data(payload.utf8))
      #expect(reply.status == 200)
    }

    let body = try #require(await received.body)
    #expect(body.count == payload.utf8.count)
    // Content, not just length: a dangling or mis-offset view would very plausibly be the
    // right SIZE and the wrong bytes.
    #expect(String(decoding: body, as: UTF8.self) == payload)
  }

  @Test("A body beyond the ceiling is still refused as too large")
  func oversizedBodyIsStillRefused() async throws {
    // The cap has to survive the change to how the body is transferred: a no-copy read that
    // bypassed `collect`'s limit would remove the only bound on a single request.
    let registry = registry(HandlerID("edge.body")) { _ in .data(nil) }
    let configuration = HTTPAPIConfiguration(maximumBodySize: 64 * 1024)

    try await withServer(
      registry: registry,
      groups: [
        group([
          RouteDefinition(.post, "body", HandlerID("edge.body"), requires: .unauthenticated)
        ])
      ],
      configuration: configuration
    ) { port in
      let reply = try await Self.send(
        port: port, method: "POST", path: "/api/v1/edge/body",
        body: Data(repeating: UInt8(ascii: "a"), count: 128 * 1024))
      #expect(reply.status == 413)
    }
  }

  // MARK: - The envelope

  @Test("A success carries status, message and data at the top level")
  func successEnvelope() async throws {
    let registry = registry(HandlerID("edge.ok")) { _ in .data(.object(["value": .int(1)])) }
    let routes = [RouteDefinition(.get, "ok", HandlerID("edge.ok"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/ok")
      #expect(reply.status == 200)
      #expect(reply.body?["status"]?.intValue == 200)
      #expect(reply.body?["message"]?.stringValue != nil)
      #expect(reply.body?["data"]?["value"]?.intValue == 1)
      // A success carries no error key at all; not an empty one.
      #expect(reply.body?["error"] == nil)
    }
  }

  @Test("Pagination metadata reaches the envelope under the keys clients page on")
  func paginationMetadata() async throws {
    let registry = registry(HandlerID("edge.page")) { _ in
      .data(
        .array([.int(1), .int(2)]),
        metadata: .object([
          "offset": .int(0), "limit": .int(2), "total": .int(9), "count": .int(2),
        ]))
    }
    let routes = [RouteDefinition(.get, "page", HandlerID("edge.page"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/page")
      #expect(reply.body?["metadata"]?["total"]?.intValue == 9)
      #expect(reply.body?["metadata"]?["count"]?.intValue == 2)
      #expect(reply.body?["metadata"]?["offset"]?.intValue == 0)
      #expect(reply.body?["metadata"]?["limit"]?.intValue == 2)
    }
  }

  // MARK: - The error vocabulary

  /// Each pairing is part of the client contract, including the one that looks wrong:
  /// a 404 reports "Database Error", not "Not Found". Odd, but shipped.
  @Test("Thrown HTTP errors reach the wire with their documented status and type")
  func errorEnvelopes() async throws {
    // Typed as `any Error` rather than `any HTTPError`: Hummingbird vends an `HTTPError`
    // of its own, so the unqualified name is ambiguous wherever both modules are in scope,
    // and the module's own `enum BBHTTPAPI` shadows the qualified spelling. The handler
    // only needs to throw it.
    let cases: [(String, any Error, Int, String)] = [
      ("notfound", NotFound("nope"), 404, ErrorType.databaseError.rawValue),
      ("unauth", Unauthorized("no"), 401, ErrorType.authenticationError.rawValue),
      ("bad", BadRequest("no"), 400, ErrorType.validationError.rawValue),
      ("unavailable", ServiceUnavailable("no chat.db"), 503, ErrorType.serverError.rawValue),
      ("imessage", IMessageError("send failed"), 500, ErrorType.iMessageError.rawValue),
    ]

    for (path, error, status, type) in cases {
      let id = HandlerID("edge.\(path)")
      let registry = registry(id) { _ in throw error }
      let routes = [RouteDefinition(.get, path, id, requires: .unauthenticated)]

      try await withServer(registry: registry, groups: [group(routes)]) { port in
        let reply = try await Self.send(port: port, path: "/api/v1/edge/\(path)")
        #expect(reply.status == status, "\(path) returned \(reply.status)")
        #expect(reply.body?["status"]?.intValue == status)
        #expect(reply.body?["error"]?["type"]?.stringValue == type, "\(path) error type")
        #expect(reply.body?["error"]?["message"]?.stringValue != nil)
      }
    }
  }

  /// A failed send comes back as 500 with the serialized message in `data`. This is the
  /// response clients depend on most, and the shape must not become a 4xx however much
  /// more correct that would be.
  @Test("An iMessage error carries its payload in data alongside the error")
  func iMessageErrorCarriesData() async throws {
    let registry = registry(HandlerID("edge.send")) { _ in
      throw IMessageError("send failed", data: .object(["guid": .string("x")]))
    }
    let routes = [RouteDefinition(.get, "send", HandlerID("edge.send"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/send")
      #expect(reply.status == 500)
      #expect(reply.body?["data"]?["guid"]?.stringValue == "x")
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.iMessageError.rawValue)
    }
  }

  @Test("An unrecognized error becomes a 500 rather than escaping as a crash")
  func unknownErrorBecomesServerError() async throws {
    struct Boom: Error {}
    let registry = registry(HandlerID("edge.boom")) { _ in throw Boom() }
    let routes = [RouteDefinition(.get, "boom", HandlerID("edge.boom"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/boom")
      #expect(reply.status == 500)
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.serverError.rawValue)
    }
  }

  /// An enum case as a `body`, so the two renderings are unmistakably different: the case
  /// name would reach the client as `refused(reason: "Messages said no")`, quotes and all.
  private enum SampleDomainError: BBError {
    case refused(reason: String)
    var code: String { "sample.refused" }
    var domain: Subsystem { Subsystem(rawValue: "Sample") }
    var title: String { "Could not do the thing" }
    var body: String { "Messages refused the request. Try again in a moment." }
    var context: [String: DiagnosticValue] {
      ["chat": .string("any;-;person@example.com"), "password": .secret]
    }
  }

  /// The bridge from `BBError` to the wire.
  ///
  /// Almost no `BBError` is also an `HTTPError`, so without this each of them would fall
  /// through to `String(describing:)`: the case name, on the wire, to a client. The renderer
  /// reads `body`, which is the field the protocol already requires to be a sentence a person
  /// can act on; `ErrorTypePolicyTests` holds every error type to having one.
  @Test("A BBError reaches the client as its body rather than as its enum case")
  func bbErrorRendersItsBody() async throws {
    let registry = registry(HandlerID("edge.domain")) { _ in
      throw SampleDomainError.refused(reason: "Messages said no")
    }
    let routes = [
      RouteDefinition(.get, "domain", HandlerID("edge.domain"), requires: .unauthenticated)
    ]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/domain")
      let message = reply.body?["error"]?["message"]?.stringValue
      #expect(message == "Messages refused the request. Try again in a moment.")
      #expect(message?.contains("refused(reason:") == false)
    }
  }

  /// The half of the bridge that is deliberately NOT clever.
  ///
  /// `BBError` carries a `severity`, and mapping it onto a status would be easy and wrong:
  /// severity says how bad a thing is, not whose fault it is. Clients have read these as
  /// 500s since the Node server, so the status and the error type do not move: a `BBError`
  /// that wants a different status says so by also being an `HTTPError`, which is matched
  /// first.
  @Test("Bridging a BBError does not move its status or error type")
  func bbErrorKeepsItsStatus() async throws {
    let registry = registry(HandlerID("edge.severity")) { _ in
      throw SampleDomainError.refused(reason: "warning-level, still a 500")
    }
    let routes = [
      RouteDefinition(.get, "severity", HandlerID("edge.severity"), requires: .unauthenticated)
    ]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/severity")
      #expect(reply.status == 500)
      #expect(reply.body?["status"]?.intValue == 500)
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.serverError.rawValue)
      // The envelope's error object is `{type, message}` and nothing else. The structured
      // fields go to the log, because adding a key here fails the parity diff.
      #expect(reply.body?["error"]?["code"] == nil)
      #expect(reply.body?["data"] == nil)
    }
  }

  /// `DiagnosticValue.secret` exists so redaction is structural rather than something each
  /// call site remembers, and the renderer is the first place in the request path that
  /// actually spends it.
  @Test("A secret in an error's context renders redacted")
  func secretContextIsRedacted() {
    let error = SampleDomainError.refused(reason: "x")
    #expect(error.context["password"]?.redactedDescription == "••••")
    #expect(error.context["chat"]?.redactedDescription == "any;-;person@example.com")
  }

  // MARK: - Limits

  /// The 100 MB ceiling is what stops an unauthenticated caller making the server buffer
  /// arbitrary memory before it has been asked who it is. Tested at a small limit so the
  /// suite does not move a hundred megabytes to prove it.
  @Test("A body past the ceiling is refused with 413, not buffered")
  func bodyLimitIsEnforced() async throws {
    let registry = registry(HandlerID("edge.upload")) { _ in .data(nil) }
    let routes = [
      RouteDefinition(.post, "upload", HandlerID("edge.upload"), requires: .unauthenticated)
    ]
    let configuration = HTTPAPIConfiguration(maximumBodySize: 1024)

    try await withServer(
      registry: registry, groups: [group(routes)], configuration: configuration
    ) { port in
      let oversized = Data(repeating: 0x41, count: 4096)
      let reply = try await Self.send(
        port: port, method: "POST", path: "/api/v1/edge/upload", body: oversized)
      #expect(reply.status == 413)
      // Paired with validationError, not serverError: the limit is the client's
      // constraint to respect, and a client that retries a 500 forever stops on a 4xx.
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.validationError.rawValue)
    }
  }

  /// A route whose body has a small, known bound declares it, so a body past that bound is
  /// refused as it arrives instead of being buffered to the server-wide ceiling first.
  @Test("A route's own body ceiling refuses with 413 what the server's would admit")
  func routeBodyLimitIsEnforced() async throws {
    let received = ReceivedBody()
    let registry = registry(HandlerID("edge.small")) { request in
      await received.record(request.body)
      return .data(nil)
    }
    let routes = [
      RouteDefinition(
        .put, "small", HandlerID("edge.small"), requires: .unauthenticated,
        maximumBodyBytes: 1024)
    ]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let oversized = try await Self.send(
        port: port, method: "PUT", path: "/api/v1/edge/small",
        body: Data(repeating: 0x41, count: 1025))
      #expect(oversized.status == 413)
      #expect(
        oversized.body?["error"]?["type"]?.stringValue == ErrorType.validationError.rawValue)
      #expect(await received.body == nil, "the handler ran on a body past its route's ceiling")

      // Exactly the ceiling is inside it.
      let atLimit = try await Self.send(
        port: port, method: "PUT", path: "/api/v1/edge/small",
        body: Data(repeating: 0x41, count: 1024))
      #expect(atLimit.status == 200)
      #expect(await received.body?.count == 1024)
    }
  }

  @Test("A route cannot raise the server's body ceiling")
  func routeBodyLimitOnlyLowers() async throws {
    let registry = registry(HandlerID("edge.large")) { _ in .data(nil) }
    let routes = [
      RouteDefinition(
        .put, "large", HandlerID("edge.large"), requires: .unauthenticated,
        maximumBodyBytes: 1024 * 1024)
    ]

    try await withServer(
      registry: registry, groups: [group(routes)],
      configuration: HTTPAPIConfiguration(maximumBodySize: 1024)
    ) { port in
      let reply = try await Self.send(
        port: port, method: "PUT", path: "/api/v1/edge/large",
        body: Data(repeating: 0x41, count: 4096))
      #expect(reply.status == 413)
    }
  }

  @Test("The contact picture upload reads no more than the picture store accepts")
  func contactAvatarUploadIsBounded() throws {
    // The route table cannot name the store, so the number is written twice; this is what
    // keeps a change to one from leaving the other behind.
    #expect(AdditiveRoutes.contactAvatarBodyLimit == ContactAvatarStore.maximumBytes)
    let upload = try #require(
      AdditiveRoutes.contactAvatar.routes.first { $0.handlerID == .contactAvatarUpload })
    #expect(upload.maximumBodyBytes == AdditiveRoutes.contactAvatarBodyLimit)
  }

  @Test("A handler past its response deadline produces the 504 body, with the elapsed time")
  func responseTimeoutProduces504() async throws {
    let registry = registry(HandlerID("edge.slow")) { _ in
      try await Task.sleep(for: .seconds(30))
      return .data(nil)
    }
    let routes = [RouteDefinition(.get, "slow", HandlerID("edge.slow"), requires: .unauthenticated)]

    try await withServer(
      registry: registry, groups: [group(routes, responseTimeout: .milliseconds(250))]
    ) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/slow")
      #expect(reply.status == 504)
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.gatewayTimeout.rawValue)
      // The message embeds the elapsed milliseconds; clients show it.
      #expect(reply.body?["message"]?.stringValue?.contains("ms") == true)
    }
  }

  /// Why a backend's own timeout is not thrown as `TimedOut`.
  ///
  /// The dispatcher answers `TimedOut` with the route's 504 whoever threw it, so a helper or
  /// a child process that timed out and threw the shared type would reach a client as a
  /// gateway timeout, not as the 500 `iMessage Error` a failed send has always been.
  @Test("A TimedOut thrown inside a handler is answered as the route's 504")
  func timedOutFromAHandlerIsTheRoutesTimeout() async throws {
    let registry = registry(HandlerID("edge.inner")) { _ in throw TimedOut(after: .seconds(1)) }
    let routes = [
      RouteDefinition(.get, "inner", HandlerID("edge.inner"), requires: .unauthenticated)
    ]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/inner")
      #expect(reply.status == 504)
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.gatewayTimeout.rawValue)
    }
  }

  // MARK: - CORS

  /// The ORIGIN is wide open, deliberately, and recorded as residual risk: locking it down
  /// would break browser clients that cannot be enumerated. Pinned so that "fixing" it is a
  /// decision rather than an accident, which is exactly what the comment on `allowedOrigin`
  /// warns about.
  ///
  /// The HEADERS are not. `Access-Control-Allow-Headers: *` looks like the same decision and
  /// is a different one: it tells a browser that a cross-origin request
  /// may carry any header, including `X-Forwarded-For`, which this server believes from a
  /// trusted proxy and loopback is one by default. A page in the operator's browser could
  /// therefore have a failed login attributed to an address of its choosing. A response
  /// carries no allow-headers at all, and a preflight is answered with what it asked for
  /// minus the forwarding headers; see `CORSHeaderReflectionTests`.
  @Test("Every response carries the permissive origin header and no header wildcard")
  func corsOnNormalResponses() async throws {
    let registry = registry(HandlerID("edge.cors")) { _ in .data(nil) }
    let routes = [RouteDefinition(.get, "cors", HandlerID("edge.cors"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(port: port, path: "/api/v1/edge/cors")
      #expect(reply.headers["access-control-allow-origin"] == "*")
      #expect(
        reply.headers["access-control-allow-headers"] == nil,
        "a wildcard here lets a browser assert a header this server believes")
    }
  }

  @Test("A preflight is answered without reaching the handler")
  func corsPreflight() async throws {
    let registry = registry(HandlerID("edge.pre")) { _ in
      Issue.record("a preflight reached the handler")
      return .data(nil)
    }
    let routes = [RouteDefinition(.get, "pre", HandlerID("edge.pre"), requires: .unauthenticated)]

    try await withServer(registry: registry, groups: [group(routes)]) { port in
      let reply = try await Self.send(
        port: port, method: "OPTIONS", path: "/api/v1/edge/pre")
      #expect(reply.status == 204)
      #expect(reply.headers["access-control-allow-origin"] == "*")
      let methods = reply.headers["access-control-allow-methods"] ?? ""
      #expect(methods.contains("POST") && methods.contains("DELETE"))
    }
  }
}

/// Captures what a handler was handed, from whichever task ran it.
private actor ReceivedBody {
  private(set) var body: Data?
  func record(_ data: Data?) { body = data }
}
