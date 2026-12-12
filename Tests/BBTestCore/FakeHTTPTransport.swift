//  FakeHTTPTransport
//  The network, answered by the test: the one fake for every outbound client.
//
//  Google, the license issuer, the update feed, the tool downloader and webhooks each had a
//  fake of their own transport, five shapes for one boundary. They share `HTTPTransport` now,
//  so they share this: a handler that answers a request, and the requests it was asked, in
//  order, for a test to read.

import BBCore
import BBHTTPClient
import Foundation

package final class FakeHTTPTransport: HTTPTransport, Sendable {

  package typealias Handler = @Sendable (HTTPRequest) async throws -> HTTPResponse

  private let handler: Handler
  private let recorded = Locked<[HTTPRequest]>([])

  package init(_ handler: @escaping Handler) {
    self.handler = handler
  }

  /// Answers every request with one response.
  package convenience init(status: Int, body: Data = Data(), headers: [String: String] = [:]) {
    self.init { _ in HTTPResponse(status: status, headers: headers, body: body) }
  }

  /// Answers with `responses` in order, then with `fallback` (the last response when it is
  /// nil) for as long as it is asked.
  package convenience init(
    sequence responses: [HTTPResponse], thenRepeating fallback: HTTPResponse? = nil
  ) {
    let remaining = Locked(responses)
    let last = fallback ?? responses.last ?? HTTPResponse(status: 200, body: Data("{}".utf8))
    self.init { _ in
      remaining.withLock { $0.isEmpty ? last : $0.removeFirst() }
    }
  }

  /// A transport that fails any test reaching it: for a composition whose network must not
  /// be used. Answers as an unreachable network, which is what a client must already handle.
  package static func unreachable() -> FakeHTTPTransport {
    FakeHTTPTransport { _ in throw HTTPTransportError.unreachable("No network in this test.") }
  }

  /// Every request asked, in order.
  package var requests: [HTTPRequest] { recorded.withLock { $0 } }

  /// The URLs asked, in order, as strings.
  package var urls: [String] { requests.map(\.url.absoluteString) }

  package func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    recorded.withLock { $0.append(request) }
    return try await handler(request)
  }
}

extension HTTPResponse {
  /// A JSON body, for a test answering as an API would.
  package static func json(_ object: Any, status: Int = 200) throws -> HTTPResponse {
    HTTPResponse(status: status, body: try JSONSerialization.data(withJSONObject: object))
  }
}
