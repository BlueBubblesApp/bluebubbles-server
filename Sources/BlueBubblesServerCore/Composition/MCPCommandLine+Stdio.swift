//  MCPCommandLine+Stdio
//  What `bluebubbles-server mcp stdio` runs: standard input to the MCP endpoint and back.
//
//  The translation is `MCPStdioBridge`'s. What is here is the plumbing around it: where the
//  endpoint is, the token, the HTTP request each line becomes, and the loop over the input.
//
//  **Standard output carries protocol messages and nothing else.** The client reads every
//  line there as JSON-RPC, so one stray line ends the connection. Nothing here prints, and
//  the command never bootstraps logging, whose stream handler writes to standard output: a
//  process that does not bootstrap logs through swift-log's default handler, which writes to
//  standard error, where a client keeps what a server says about itself.
//
//  **The token is read from the environment, never an argument**, because an argument is
//  visible to every process on the Mac that lists processes. It goes into each request's
//  `Authorization` header and nowhere else.
//
//  Lines are split on the newline byte alone, not on every Unicode line break, because a
//  JSON string may carry U+2028 unescaped and a message split there is two broken ones.
//
//  See `docs/MCP.md`.

import BBAuth
import BBCore
import BBHTTPClient
import BBMCP
import BBSettings
import Foundation

extension MCPCommandLine {

  /// The environment variable the bridge reads its access token from.
  package static let tokenVariable = MCPAccessToken.environmentVariable

  /// How long one request may wait for its answer. A search over a large database is the
  /// slowest thing a tool does, and a stdio client shows nothing while it waits.
  static let requestTimeout: Duration = .seconds(120)

  /// The endpoint as this Mac reaches it: loopback, so "This Mac only" admits it.
  package static func endpoint(port: Int) -> URL? {
    URL(string: "http://127.0.0.1:\(port)/api/v2/mcp")
  }

  /// The port the stored configuration listens on, as a start would read it.
  package static func storedPort(in settings: SettingsStore) async -> Int {
    await settings.get(Settings.socketPort)
  }

  /// Why the bridge cannot start.
  package enum StdioFailure: BBError, CustomStringConvertible, Equatable {
    case tokenMissing
    case tokenMalformed
    case badEndpoint

    package var code: String {
      switch self {
      case .tokenMissing: "mcp.stdio_token_missing"
      case .tokenMalformed: "mcp.stdio_token_malformed"
      case .badEndpoint: "mcp.stdio_bad_endpoint"
      }
    }
    package var domain: Subsystem { .auth }
    package var title: String { "The MCP bridge could not start" }
    package var description: String { body }

    package var body: String {
      switch self {
      case .tokenMissing:
        "set \(MCPCommandLine.tokenVariable) to an access token from `mcp token create`"
      case .tokenMalformed:
        "\(MCPCommandLine.tokenVariable) does not hold an access token; it starts with "
          + MCPAccessToken.prefix
      case .badEndpoint: "--url is not an http or https URL"
      }
    }
  }

  /// The token the environment holds, checked for shape before anything is sent with it.
  package static func accessToken(in environment: [String: String]) throws -> String {
    guard
      let token = environment[tokenVariable]?.trimmingCharacters(in: .whitespacesAndNewlines),
      !token.isEmpty
    else { throw StdioFailure.tokenMissing }
    guard MCPAccessToken.isWellFormed(token) else { throw StdioFailure.tokenMalformed }
    return token
  }

  /// Relays `input` to the endpoint, one line at a time, handing each answer to `write`
  /// without its newline. Returns when the input ends, which is how a client closes a stdio
  /// server.
  ///
  /// One message at a time: the endpoint is stateless and a client that wants an answer
  /// waits for it, so nothing is gained by overlapping two, and one in flight is one
  /// request's worth of the token's read budget.
  package static func relay<Input: AsyncSequence>(
    _ input: Input, endpoint: URL, token: String,
    transport: any HTTPTransport = URLSessionHTTPTransport(),
    write: @Sendable (Data) -> Void
  ) async throws where Input.Element == UInt8 {
    let bridge = MCPStdioBridge(post: post(to: endpoint, token: token, transport: transport))
    var line = Data()
    for try await byte in input {
      guard byte == 0x0A else {
        line.append(byte)
        continue
      }
      if let answer = await bridge.handle(line) { write(answer) }
      line.removeAll(keepingCapacity: true)
    }
    if !line.isEmpty, let answer = await bridge.handle(line) { write(answer) }
  }

  /// What the bridge posts through: the request it built, with the token, to the endpoint.
  static func post(
    to endpoint: URL, token: String, transport: any HTTPTransport
  ) -> MCPStdioBridge.Post {
    { request in
      var headers = request.headers
      headers["Authorization"] = "Bearer \(token)"
      let response = try await transport.send(
        HTTPRequest(
          method: "POST", url: endpoint, headers: headers, body: request.body,
          timeout: requestTimeout, redirects: .refuse))
      return MCPHTTPResponse(
        status: response.status, headers: response.headers, body: response.body)
    }
  }
}
