//  ToolTransport
//  The three requests the tool installer makes, over the server's one `HTTPTransport`.
//
//  Fetch a small document (a release list, a checksums file), ask what a URL serves without
//  downloading it (the only way to check a vendor that publishes no versions), and stream a
//  large file to disk with progress. What is particular to a vendor's download is decided
//  here, once, as fields of each request: the `User-Agent` GitHub requires, the timeout, and
//  a redirect that drops `Authorization` when it leaves the host it was meant for.
//
//  Streaming rather than holding the body is not an optimization. cloudflared is 38 MB; a
//  `Data` in memory is 38 MB resident on a server whose whole idle budget is 60 MB, and it
//  would arrive with no progress to show for the thirty seconds it takes on a slow connection.

import BBCore
import BBHTTPClient
import Foundation

package struct ToolHTTPResponse: Sendable, Equatable {
  package let statusCode: Int
  package let headers: [String: String]

  package init(statusCode: Int, headers: [String: String] = [:]) {
    self.statusCode = statusCode
    self.headers = headers
  }

  init(_ response: HTTPResponse) {
    self.init(statusCode: response.status, headers: response.headers)
  }

  /// The `ETag`, or failing that the `Last-Modified`.
  ///
  /// Either identifies "the bytes at this URL" well enough to notice a change,
  /// which is exactly what a rolling download needs and all it can get.
  package var validator: String? {
    header("ETag") ?? header("Last-Modified")
  }

  package func header(_ name: String) -> String? {
    // Case-insensitively: HTTP header names are, and `URLSession` normalizes them
    // differently across versions.
    headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
  }

  package var isSuccess: Bool { (200..<300).contains(statusCode) }
}

/// The installer's requests, each with the policy a vendor download needs.
struct ToolTransport: Sendable {

  private let http: any HTTPTransport
  private let userAgent: String

  /// GitHub refuses requests with no `User-Agent`, so this is not decoration.
  init(http: any HTTPTransport, userAgent: String = "BlueBubbles-Server") {
    self.http = http
    self.userAgent = userAgent
  }

  /// A small document: a release list, a checksums file, a package listing, a signature.
  func fetch(_ url: URL) async throws -> (Data, ToolHTTPResponse) {
    let response = try await http.send(try request(url, method: "GET"))
    return (response.body, ToolHTTPResponse(response))
  }

  /// What is at a URL, without transferring it.
  ///
  /// Some CDNs answer HEAD with a redirect chain and no validators; the response is still
  /// what the caller asked for and a missing validator is handled upstream.
  func head(_ url: URL) async throws -> ToolHTTPResponse {
    ToolHTTPResponse(try await http.send(try request(url, method: "HEAD")))
  }

  /// Streams to `destination`, reporting completed fraction where the server said how big
  /// the body is.
  func download(
    _ url: URL,
    to destination: URL,
    progress: @escaping @Sendable (Double) -> Void
  ) async throws -> ToolHTTPResponse {
    ToolHTTPResponse(
      try await http.download(try request(url, method: "GET"), to: destination, progress: progress))
  }

  private func request(_ url: URL, method: String) throws -> HTTPRequest {
    guard url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty else {
      throw HTTPTransportError.unreachable("Tool downloads require an HTTPS URL.")
    }
    return HTTPRequest(
      method: method, url: url, headers: ["User-Agent": userAgent],
      timeout: .seconds(30),
      // A registry answers a blob request with a pre-signed URL on its storage host, which
      // must not be handed the registry's credential; `curl` drops it for the same reason.
      redirects: .followDroppingCredentialsOffHost,
      // A release list or a package index, not a binary: binaries go through `download`,
      // which streams to disk and has no cap.
      maximumResponseBytes: 32 * 1024 * 1024)
  }
}
