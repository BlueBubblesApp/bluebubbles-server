//  HTTPTransport
//  Every outbound HTTP request this server makes goes through one protocol.
//
//  Google, the license issuer, the update feed, the tool downloader, webhooks and ntfy each
//  built their own request and decided their own timeout, size limit, redirect handling and
//  error type. The decisions differ on purpose (a webhook refuses a redirect, a tool download
//  has no size limit), so they are fields of the REQUEST, set by the client that knows; what
//  is common (how a request is sent, how a failure is reported, how a body is capped) is
//  written once, in `URLSessionHTTPTransport`.
//
//  The composition root builds one transport and hands it to every client. Nothing below it
//  constructs one, so a test hands every client the same fake and no test reaches the
//  network by default.

import BBCore
import Foundation

/// One outbound request, and every policy that applies to it.
package struct HTTPRequest: Sendable, Equatable {

  /// What the transport does with a 3xx.
  package enum Redirects: Sendable, Equatable {
    /// The 3xx is the response: it comes back to the caller, who decides what it means. A
    /// webhook refuses by default, because its URL is the whole of what an operator approved.
    case refuse
    /// Followed, with every header carried to the new location.
    case follow
    /// Followed only when scheme, host, and port are unchanged; cross-origin redirects and
    /// scheme downgrades come back as the 3xx so request bodies carrying secrets are never
    /// replayed to another origin.
    case followSameOriginOnly
    /// Followed, refusing `https` to non-`https` downgrades and dropping `Authorization`,
    /// `Proxy-Authorization`, and `Cookie` whenever the origin changes (except a same-host
    /// default-port `http` to `https` upgrade).
    case followDroppingCredentialsOffHost
  }

  package var method: String
  package var url: URL
  package var headers: [String: String]
  package var body: Data?
  /// The longest the transport waits with nothing arriving. An idle deadline, not a total
  /// one, so a large download on a slow connection is not cut off while it is progressing.
  package var timeout: Duration
  package var redirects: Redirects
  /// The largest body `send` accepts; a larger one fails with `responseTooLarge` rather than
  /// being held in memory. A download streams to disk and ignores it.
  package var maximumResponseBytes: Int

  /// Four megabytes: none of the APIs this server calls answers with more than a few hundred
  /// kilobytes, and an error page from a captive portal or a proxy can be any size at all.
  package static let defaultMaximumResponseBytes = 4 * 1024 * 1024

  /// Whether `url` uses HTTPS (or loopback HTTP in development builds where debug endpoint
  /// flags are honored). Used by callers targeting fixed public endpoints (license issuer,
  /// update feed) so production builds never send requests in the clear.
  package static func isSecureOrDebugLoopback(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty
    else { return false }
    if scheme == "https" { return true }
    return DebugLaunchFlags.isHonored && scheme == "http"
      && ["localhost", "127.0.0.1", "::1"].contains(host)
  }

  package init(
    method: String = "GET",
    url: URL,
    headers: [String: String] = [:],
    body: Data? = nil,
    timeout: Duration = .seconds(30),
    redirects: Redirects = .followDroppingCredentialsOffHost,
    maximumResponseBytes: Int = HTTPRequest.defaultMaximumResponseBytes
  ) {
    self.method = method
    self.url = url
    self.headers = headers
    self.body = body
    self.timeout = timeout
    self.redirects = redirects
    self.maximumResponseBytes = maximumResponseBytes
  }
}

/// What came back. Any status: a 4xx or 5xx is an answer, and what it means is the client's.
package struct HTTPResponse: Sendable, Equatable {
  package let status: Int
  package let headers: [String: String]
  package let body: Data

  package init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
    self.status = status
    self.headers = headers
    self.body = body
  }

  /// Case-insensitively: HTTP header names are, and `URLSession` normalizes them differently
  /// across releases.
  package func header(_ name: String) -> String? {
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
  }

  package var isSuccess: Bool { (200..<300).contains(status) }
}

package protocol HTTPTransport: Sendable {
  /// Sends `request` and returns whatever the server answered, a 4xx or 5xx included.
  ///
  /// - Throws: `HTTPTransportError` when there is no answer to return: the request never
  ///   reached a server, the server went quiet for longer than `timeout`, or the body was
  ///   larger than `maximumResponseBytes`.
  func send(_ request: HTTPRequest) async throws -> HTTPResponse

  /// Streams the response body to `destination`, reporting the completed fraction where the
  /// server said how big the body is. The returned response's `body` is empty.
  func download(
    _ request: HTTPRequest,
    to destination: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> HTTPResponse
}

extension HTTPTransport {
  /// A transport that holds whole bodies anyway (a test's) downloads by writing one.
  package func download(
    _ request: HTTPRequest,
    to destination: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> HTTPResponse {
    progress(0)
    let response = try await send(request)
    try? FileManager.default.removeItem(at: destination)
    try response.body.write(to: destination)
    progress(1)
    return HTTPResponse(status: response.status, headers: response.headers)
  }
}

/// Why a request has no response to return.
package enum HTTPTransportError: BBError, Equatable {
  /// The request never got an answer. Carries the platform's own sentence, which is
  /// already one a person can read ("The Internet connection appears to be offline.").
  case unreachable(String)
  /// Nothing arrived for `timeout`.
  case timedOut(after: Duration)
  /// The server started a body larger than the request allowed, and it was abandoned.
  case responseTooLarge(limit: Int)

  package var code: String {
    switch self {
    case .unreachable: "http_client.unreachable"
    case .timedOut: "http_client.timed_out"
    case .responseTooLarge: "http_client.response_too_large"
    }
  }

  package var domain: Subsystem { .network }
  package var title: String { "A request could not be completed" }

  package var body: String {
    switch self {
    case .unreachable(let sentence): sentence
    case .timedOut: "The request timed out."
    case .responseTooLarge(let limit):
      "The server answered with more than \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .file)), more than this request accepts."
    }
  }
}
