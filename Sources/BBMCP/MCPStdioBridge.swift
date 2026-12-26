//  MCPStdioBridge
//  The stdio transport in front of this server's HTTP endpoint: one line in, at most one out.
//
//  A client that can only launch a program (Claude Desktop) speaks MCP over the program's
//  standard input and output, one JSON-RPC message per line. `bluebubbles-server mcp stdio`
//  is that program, and this is all of what it does: each line becomes the POST an HTTP
//  client would have made, and each answer becomes a line. No second server, no tool of its
//  own and no state of the protocol's, because the endpoint is stateless; the one thing kept
//  is the legacy version an `initialize` agreed, which the legacy revisions want stamped on
//  every later request.
//
//  The headers are derived here, from the body, by the endpoint's own rules (`MCPEndpoint`):
//  a request that declares the modern version mirrors it in `MCP-Protocol-Version`, its
//  method in `Mcp-Method` and, for a tool call, the tool in `Mcp-Name`. A header the body
//  cannot justify is not sent, so the endpoint judges the bridge's requests exactly as it
//  judges any client's.
//
//  **Every request is marked (`markerHeader`)**, and the MCP route refuses a marked request
//  while the operator's Allow Claude Desktop switch is off, read per request and before the
//  token, so switching it off cuts off a bridge that is already running
//  (`MCPStdioBridgeMarker`). The mark is not a credential and the
//  switch is not a boundary: a client holding a valid token can reach the endpoint without
//  the bridge. It decides whether the server answers this program, and nothing more.
//
//  **The token never passes through here.** `post` adds it, so nothing in this type can log
//  it or write it into an answer.
//
//  An answer that is not a JSON-RPC message (the route's 401, the 403 of a switched-off
//  service, the 404 of a refused reach) is turned into a JSON-RPC error for the request that
//  caused it, using the server's own sentence where its body has one. A notification gets no
//  answer, whatever happened to it: a stdio client expects none.

import BBCore
import Foundation

package actor MCPStdioBridge {

  /// The header every request the bridge makes carries, lowercased as the endpoint reads it.
  package static let markerHeader = MCPStdioBridgeMarker.header
  package static let markerValue = MCPStdioBridgeMarker.value

  /// The JSON-RPC code for an answer the bridge had to write itself: the server's own range
  /// for "the server could not do this".
  static let bridgeErrorCode = -32000

  /// Posts one request to the endpoint, with the token, and returns what came back.
  ///
  /// - Throws: when there was no answer: nothing listening, a timeout. The bridge answers
  ///   the request with the error's sentence.
  package typealias Post = @Sendable (MCPHTTPRequest) async throws -> MCPHTTPResponse

  private let post: Post
  /// The legacy revision an `initialize` agreed, stamped on later requests.
  private var legacyVersion: String?

  package init(post: @escaping Post) {
    self.post = post
  }

  /// One line from the client in; the line to write back, without its newline, or nil when
  /// nothing is owed: a notification, a response, an accepted message, a blank line.
  package func handle(_ line: Data) async -> Data? {
    guard line.contains(where: { !Self.isWhitespace($0) }) else { return nil }
    let message = Self.object(in: line)
    let method = message?["method"]?.stringValue
    let id = message.flatMap { JSONRPCID($0["id"]) }
    let request = MCPHTTPRequest(
      method: "POST", headers: headers(for: message, method: method), body: line)

    let response: MCPHTTPResponse
    do {
      response = try await post(request)
    } catch {
      return Self.answer(
        id: id, method: method,
        message: "The BlueBubbles server did not answer: \(DiagnosticText.sentence(for: error))")
    }

    // A notification is owed nothing, even when the server answered it with an error.
    if method != nil, id == nil { return nil }
    if let reply = Self.object(in: response.body), reply["jsonrpc"] != nil {
      if method == MCPMethod.initialize { noteLegacyVersion(in: reply) }
      return Self.line(.object(reply))
    }
    if (200..<300).contains(response.status) { return nil }
    return Self.answer(id: id, method: method, message: Self.refusal(response))
  }

  // MARK: - The request

  private func headers(for message: [String: JSONValue]?, method: String?) -> [String: String] {
    var headers = [
      "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream",
      Self.markerHeader: Self.markerValue,
    ]
    let params = Self.fields(message?["params"])
    let declared = Self.fields(params?["_meta"])?[MCPMetaKey.protocolVersion]?.stringValue
    if let declared {
      headers[MCPHeader.protocolVersion] = declared
      if MCPProtocolVersion.era(of: declared) == .modern, let method {
        headers[MCPHeader.method] = method
        if MCPMethod.named.contains(method), let name = params?["name"]?.stringValue {
          headers[MCPHeader.name] = MCPHeader.encoded(name)
        }
      }
    } else if let legacyVersion {
      headers[MCPHeader.protocolVersion] = legacyVersion
    }
    return headers
  }

  private func noteLegacyVersion(in reply: [String: JSONValue]) {
    guard let version = Self.fields(reply["result"])?["protocolVersion"]?.stringValue,
      MCPProtocolVersion.era(of: version) == .legacy
    else { return }
    legacyVersion = version
  }

  // MARK: - The answer

  /// The error a request is answered with when the server's answer was not one, or nil for a
  /// message that is owed no answer.
  private static func answer(id: JSONRPCID?, method: String?, message: String) -> Data? {
    guard let id, method != nil else { return nil }
    return line(
      JSONRPCCodec.error(JSONRPCError(code: bridgeErrorCode, message: message), id: id))
  }

  /// What a refusal that is not a JSON-RPC message means, in the server's words when its
  /// envelope has some.
  static func refusal(_ response: MCPHTTPResponse) -> String {
    if let body = object(in: response.body),
      let said = fields(body["error"])?["message"]?.stringValue
        ?? body["message"]?
        .stringValue, !said.isEmpty
    {
      return "The BlueBubbles server refused the request: \(said)"
    }
    switch response.status {
    case 401:
      return "The BlueBubbles server refused the access token: it is wrong, expired or revoked."
    case 403:
      return "The BlueBubbles server refused the request. Check that the MCP Server and "
        + "Allow Claude Desktop are switched on, on the Agent & MCP page."
    case 404:
      return "The BlueBubbles server has no MCP endpoint at this address, or its Reachable "
        + "From setting does not include this Mac."
    default:
      return "The BlueBubbles server answered HTTP \(response.status)."
    }
  }

  /// A message as one line: compact JSON escapes every newline inside a string, so the only
  /// line break is the one the caller adds.
  private static func line(_ value: JSONValue) -> Data? {
    do {
      return try value.serialize()
    } catch {
      // Only a non-finite number cannot be written, and nothing here builds one.
      return nil
    }
  }

  private static func object(in data: Data) -> [String: JSONValue]? {
    guard !data.isEmpty else { return nil }
    do {
      return fields(try JSONValue.parse(data))
    } catch {
      // Not JSON: the caller treats it as a body with nothing to relay.
      return nil
    }
  }

  private static func fields(_ value: JSONValue?) -> [String: JSONValue]? {
    guard case .object(let fields) = value else { return nil }
    return fields
  }

  private static func isWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
  }
}
