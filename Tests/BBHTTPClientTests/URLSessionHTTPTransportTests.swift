//  URLSessionHTTPTransportTests
//  What the one real transport does with a redirect, an oversized body and a download.
//
//  Answered in-process by a `URLProtocol`, so the requests go through a real `URLSession` and
//  its real delegate callbacks, and nothing leaves the machine. Each test uses its own host,
//  because the protocol's routes are process-wide and the suites run in parallel.

import BBCore
import BBHTTPClient
import Foundation
import Testing

/// Answers requests from a table of routes keyed by host and path, and records what arrived.
final class StubProtocol: URLProtocol, @unchecked Sendable {

  enum Answer: Sendable {
    case respond(status: Int, headers: [String: String] = [:], chunks: [Data] = [])
    case redirect(status: Int, to: URL)
    /// A connection failure carrying the sentence the platform puts on a real one.
    case fail(URLError.Code, sentence: String)
  }

  private static let routes = Locked<[String: Answer]>([:])
  private static let seen = Locked<[URLRequest]>([])

  static func route(_ url: URL, _ answer: Answer) {
    routes.withLock { $0[key(url)] = answer }
  }

  /// Every request that reached `host`, in order.
  static func requests(to host: String) -> [URLRequest] {
    seen.withLock { $0.filter { $0.url?.host == host } }
  }

  private static func key(_ url: URL) -> String { "\(url.host ?? "")\(url.path)" }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else { return }
    Self.seen.withLock { $0.append(request) }
    switch Self.routes.withLock({ $0[Self.key(url)] }) {
    case .respond(let status, let headers, let chunks):
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      for chunk in chunks { client?.urlProtocol(self, didLoad: chunk) }
      client?.urlProtocolDidFinishLoading(self)
    case .redirect(let status, let target):
      let response = HTTPURLResponse(
        url: url, statusCode: status, httpVersion: "HTTP/1.1",
        headerFields: ["Location": target.absoluteString])!
      var next = request
      next.url = target
      client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
      // What the session sees when its delegate refuses the redirect: the 3xx itself.
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    case .fail(let code, let sentence):
      client?.urlProtocol(
        self, didFailWithError: URLError(code, userInfo: [NSLocalizedDescriptionKey: sentence]))
    case nil:
      client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
    }
  }

  override func stopLoading() {}
}

@Suite("The URLSession transport")
struct URLSessionHTTPTransportTests {

  private let transport: URLSessionHTTPTransport = {
    let configuration = URLSessionHTTPTransport.configuration()
    configuration.protocolClasses = [StubProtocol.self]
    return URLSessionHTTPTransport(configuration: configuration)
  }()

  private func url(_ host: String, _ path: String = "/") -> URL {
    URL(string: "https://\(host)\(path)")!
  }

  @Test("A refused redirect comes back as the 3xx, and the new location is never asked")
  func refusedRedirect() async throws {
    let host = "refuse.example"
    StubProtocol.route(url(host, "/hook"), .redirect(status: 302, to: url(host, "/elsewhere")))
    StubProtocol.route(url(host, "/elsewhere"), .respond(status: 200))

    let response = try await transport.send(
      HTTPRequest(method: "POST", url: url(host, "/hook"), redirects: .refuse))

    #expect(response.status == 302)
    #expect(StubProtocol.requests(to: host).compactMap(\.url?.path) == ["/hook"])
  }

  @Test("A followed redirect answers with the new location's response")
  func followedRedirect() async throws {
    let host = "follow.example"
    StubProtocol.route(url(host, "/old"), .redirect(status: 301, to: url(host, "/new")))
    StubProtocol.route(url(host, "/new"), .respond(status: 200, chunks: [Data("moved".utf8)]))

    let response = try await transport.send(HTTPRequest(url: url(host, "/old")))

    #expect(response.status == 200)
    #expect(response.body == Data("moved".utf8))
  }

  @Test("A credential is dropped on a redirect to another host, and only then")
  func credentialStaysOnItsHost() async throws {
    let registry = "registry.example"
    let storage = "storage.example"
    StubProtocol.route(url(registry, "/blob"), .redirect(status: 307, to: url(storage, "/signed")))
    StubProtocol.route(url(storage, "/signed"), .respond(status: 200))
    StubProtocol.route(url(registry, "/a"), .redirect(status: 307, to: url(registry, "/b")))
    StubProtocol.route(url(registry, "/b"), .respond(status: 200))

    for path in ["/blob", "/a"] {
      _ = try await transport.send(
        HTTPRequest(
          url: url(registry, path), headers: ["Authorization": "Bearer t"],
          redirects: .followDroppingCredentialsOffHost))
    }

    let offHost = try #require(StubProtocol.requests(to: storage).first)
    #expect(offHost.value(forHTTPHeaderField: "Authorization") == nil)
    let onHost = try #require(StubProtocol.requests(to: registry).last)
    #expect(onHost.url?.path == "/b")
    #expect(onHost.value(forHTTPHeaderField: "Authorization") == "Bearer t")
  }

  @Test("Off-host policy refuses HTTPS downgrades and strips credentials on port changes")
  func redirectDowngradeAndPortChanges() async throws {
    let downgradeHost = "downgrade.example"
    let plainTarget = URL(string: "http://\(downgradeHost)/plain")!
    StubProtocol.route(url(downgradeHost, "/secure"), .redirect(status: 302, to: plainTarget))
    StubProtocol.route(plainTarget, .respond(status: 200))

    let downgradeResponse = try await transport.send(
      HTTPRequest(
        url: url(downgradeHost, "/secure"),
        headers: ["Authorization": "Bearer secret"],
        redirects: .followDroppingCredentialsOffHost))
    #expect(downgradeResponse.status == 302)
    #expect(StubProtocol.requests(to: downgradeHost).map(\.url?.scheme) == ["https"])

    let portHost = "portchange.example"
    let altPort = URL(string: "https://\(portHost):8443/next")!
    StubProtocol.route(url(portHost, "/start"), .redirect(status: 307, to: altPort))
    StubProtocol.route(altPort, .respond(status: 200))
    _ = try await transport.send(
      HTTPRequest(
        url: url(portHost, "/start"),
        headers: [
          "Authorization": "Bearer secret",
          "Proxy-Authorization": "Basic abc",
          "Cookie": "sid=1",
        ],
        redirects: .followDroppingCredentialsOffHost))

    let redirected = try #require(StubProtocol.requests(to: portHost).last)
    #expect(redirected.url?.port == 8443)
    #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
    #expect(redirected.value(forHTTPHeaderField: "Proxy-Authorization") == nil)
    #expect(redirected.value(forHTTPHeaderField: "Cookie") == nil)
  }

  @Test("Same-origin redirect policy follows same-origin and refuses cross-origin")
  func sameOriginOnlyPolicy() async throws {
    let origin = "sameorigin.example"
    let other = "otherorigin.example"
    StubProtocol.route(url(origin, "/v1"), .redirect(status: 308, to: url(origin, "/v2")))
    StubProtocol.route(url(origin, "/v2"), .respond(status: 200, chunks: [Data("ok".utf8)]))
    StubProtocol.route(url(origin, "/away"), .redirect(status: 307, to: url(other, "/steal")))
    StubProtocol.route(url(other, "/steal"), .respond(status: 200))

    let same = try await transport.send(
      HTTPRequest(method: "POST", url: url(origin, "/v1"), redirects: .followSameOriginOnly))
    #expect(same.status == 200)

    let cross = try await transport.send(
      HTTPRequest(method: "POST", url: url(origin, "/away"), redirects: .followSameOriginOnly))
    #expect(cross.status == 307)
    #expect(StubProtocol.requests(to: other).isEmpty)
  }

  @Test("A body over the cap fails as too large, declared up front or not")
  func responseCap() async throws {
    let host = "large.example"
    let chunk = Data(repeating: 0x41, count: 600)
    StubProtocol.route(
      url(host, "/declared"),
      .respond(status: 200, headers: ["Content-Length": "1200"], chunks: [chunk, chunk]))
    StubProtocol.route(url(host, "/streamed"), .respond(status: 200, chunks: [chunk, chunk]))

    for path in ["/declared", "/streamed"] {
      await #expect(throws: HTTPTransportError.responseTooLarge(limit: 1000)) {
        try await transport.send(
          HTTPRequest(url: url(host, path), maximumResponseBytes: 1000))
      }
    }
    // And a body inside the cap arrives whole.
    let fits = try await transport.send(
      HTTPRequest(url: url(host, "/streamed"), maximumResponseBytes: 1200))
    #expect(fits.body.count == 1200)
  }

  @Test("A request with no answer carries the platform's sentence")
  func unreachable() async throws {
    let host = "offline.example"
    let sentence = "The Internet connection appears to be offline."
    StubProtocol.route(url(host), .fail(.notConnectedToInternet, sentence: sentence))

    // The sentence a person reads in the license record or beside a webhook, unchanged.
    await #expect(throws: HTTPTransportError.unreachable(sentence)) {
      try await transport.send(HTTPRequest(url: url(host)))
    }
  }

  @Test("A download lands at its destination and reports the response")
  func download() async throws {
    let host = "download.example"
    StubProtocol.route(
      url(host, "/tool.tgz"),
      .respond(status: 200, headers: ["ETag": "v1"], chunks: [Data("binary".utf8)]))
    let destination = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-http-client-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: destination) }

    let response = try await transport.download(
      HTTPRequest(url: url(host, "/tool.tgz")), to: destination, progress: { _ in })

    #expect(response.status == 200)
    #expect(response.header("etag") == "v1")
    #expect(try Data(contentsOf: destination) == Data("binary".utf8))
  }
}
