//  StdioBridgeTests
//  The stdio bridge: each line becomes the request an HTTP client would send, and each answer
//  a line.
//
//  Driven against a real `MCPEndpoint` in-process, because the endpoint holds a modern
//  request to its header rules: a tool call that succeeds through the bridge is one whose
//  `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` the bridge derived correctly. The
//  answers the bridge writes itself (no server, a refused token, a switched-off service) are
//  driven against canned responses.

import BBCore
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP stdio bridge")
struct StdioBridgeTests {

  /// An endpoint behind a stand-in for the route's bridge switch, which the test holds, and
  /// every request the bridge posted. The real switch is the MCP route's
  /// (`MCPAccessStage.refuseStdioBridgeIfOff`, tested through the route in
  /// `MCPRefusalTests`); this answers as it does.
  private struct Rig {
    let allowed: Locked<Bool>
    let posted = Locked<[MCPHTTPRequest]>([])
    let bridge: MCPStdioBridge

    init(allowed initial: Bool = true) {
      let allowed = Locked(initial)
      let endpoint = MCPEndpoint(
        data: ScriptedDataSource(
          .init(chats: [MCPChat(id: MCPHarness.chatA, displayName: "A")])),
        identity: .init(version: "9.9.9"))
      let posted = self.posted
      self.allowed = allowed
      self.bridge = MCPStdioBridge { request in
        posted.withLock { $0.append(request) }
        if request.header(MCPStdioBridgeMarker.header) != nil, !allowed.value {
          return Self.switchedOff
        }
        return await endpoint.handle(request, caller: MCPHarness.caller())
      }
    }

    /// The route's refusal: its envelope, not a JSON-RPC message.
    static let switchedOff = MCPHTTPResponse(
      status: 403, headers: ["Content-Type": "application/json"],
      body: Data(
        #"{"status":403,"message":"Forbidden","error":{"type":"Forbidden","message":"\#(MCPStdioBridgeMarker.refusal)"}}"#
          .utf8))

    func send(_ message: JSONValue) async -> JSONValue? {
      guard let line = await bridge.handle(MCPHarness.body(message)) else { return nil }
      #expect(!line.contains(0x0A), "an answer spans more than one line")
      return try? JSONValue.parse(line)
    }
  }

  private static func modern(
    _ method: String, id: Int = 1, params: [String: JSONValue] = [:]
  ) -> JSONValue {
    var params = params
    params["_meta"] = .object([
      "io.modelcontextprotocol/protocolVersion": .string(MCPHarness.modernVersion),
      "io.modelcontextprotocol/clientCapabilities": .object([:]),
    ])
    return .object([
      "jsonrpc": .string("2.0"), "id": .int(id), "method": .string(method),
      "params": .object(params),
    ])
  }

  private static func legacy(_ method: String, id: Int? = 1, params: JSONValue? = nil) -> JSONValue
  {
    var message: [String: JSONValue] = ["jsonrpc": .string("2.0"), "method": .string(method)]
    if let id { message["id"] = .int(id) }
    if let params { message["params"] = params }
    return .object(message)
  }

  // MARK: - Relaying

  @Test("A modern tool call reaches the tool: the bridge mirrors the body in the headers")
  func modernToolCall() async throws {
    let rig = Rig()
    let listed = try #require(await rig.send(Self.modern("tools/list")))
    #expect(listed["result"]?["tools"]?.arrayValue?.isEmpty == false)

    let called = try #require(
      await rig.send(
        Self.modern(
          "tools/call", id: 2,
          params: ["name": .string("list_chats"), "arguments": .object([:])])))
    #expect(called["error"] == nil, "the endpoint refused the bridge's headers")
    #expect(called["result"]?["isError"] != .bool(true))
    #expect(called["id"] == .int(2))

    let headers = try #require(rig.posted.value.last?.headers)
    #expect(headers["mcp-protocol-version"] == MCPHarness.modernVersion)
    #expect(headers["mcp-method"] == "tools/call")
    #expect(headers["mcp-name"] == "list_chats")
    #expect(headers[MCPStdioBridge.markerHeader] == MCPStdioBridge.markerValue)
    #expect(headers["authorization"] == nil, "the bridge itself holds no token")
  }

  @Test("After a legacy handshake, later requests carry the version it agreed")
  func legacyHandshake() async throws {
    let rig = Rig()
    let opened = try #require(
      await rig.send(
        Self.legacy(
          "initialize",
          params: .object([
            "protocolVersion": .string("2025-06-18"), "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Claude"), "version": .string("1")]),
          ]))))
    #expect(opened["result"]?["protocolVersion"] == .string("2025-06-18"))
    #expect(rig.posted.value.first?.headers["mcp-protocol-version"] == nil)

    #expect(await rig.send(Self.legacy("notifications/initialized", id: nil)) == nil)
    let listed = try #require(await rig.send(Self.legacy("tools/list", id: 2)))
    #expect(listed["result"]?["tools"]?.arrayValue?.isEmpty == false)
    #expect(rig.posted.value.last?.headers["mcp-protocol-version"] == "2025-06-18")
  }

  @Test("A blank line is not sent, and a line that is not JSON gets the endpoint's answer")
  func blankAndBroken() async throws {
    let rig = Rig()
    #expect(await rig.bridge.handle(Data("  \r".utf8)) == nil)
    #expect(rig.posted.value.isEmpty)

    let broken = try #require(await rig.bridge.handle(Data("{not json".utf8)))
    let parsed = try JSONValue.parse(broken)
    #expect(parsed["error"]?["code"] == .int(JSONRPCError.parseErrorCode))
  }

  // MARK: - The switch

  @Test("Switched off, a request is answered with the reason and a notification with nothing")
  func switchedOff() async throws {
    let rig = Rig(allowed: false)
    let refused = try #require(await rig.send(Self.modern("tools/list", id: 7)))
    #expect(refused["id"] == .int(7))
    #expect(refused["error"]?["code"] == .int(MCPStdioBridge.bridgeErrorCode))
    #expect(refused["error"]?["message"]?.stringValue?.contains("Allow Claude Desktop") == true)
    #expect(await rig.send(Self.legacy("notifications/initialized", id: nil)) == nil)

    // Switching it on serves the next request: the switch is read per request.
    rig.allowed.withLock { $0 = true }
    let listed = try #require(await rig.send(Self.modern("tools/list", id: 8)))
    #expect(listed["result"] != nil)
  }

  // MARK: - Answers the bridge writes itself

  private static func bridge(answering response: MCPHTTPResponse) -> MCPStdioBridge {
    MCPStdioBridge { _ in response }
  }

  private static func message(_ bridge: MCPStdioBridge) async throws -> String {
    let line = try #require(
      await bridge.handle(MCPHarness.body(Self.legacy("tools/list", id: 4))))
    let parsed = try JSONValue.parse(line)
    #expect(parsed["id"] == .int(4))
    #expect(parsed["error"]?["code"] == .int(MCPStdioBridge.bridgeErrorCode))
    return try #require(parsed["error"]?["message"]?.stringValue)
  }

  struct NoServer: Error {}

  @Test("A refusal that is not JSON-RPC becomes an error for the request that caused it")
  func refusals() async throws {
    let unanswered = MCPStdioBridge { _ in throw NoServer() }
    #expect(try await Self.message(unanswered).hasPrefix("The BlueBubbles server did not answer"))

    let token = try await Self.message(Self.bridge(answering: MCPHTTPResponse(status: 401)))
    #expect(token.contains("access token"))

    let envelope = Data(
      #"{"status":403,"message":"Forbidden","error":{"type":"Forbidden","message":"The MCP server is switched off."}}"#
        .utf8)
    let switchedOff = try await Self.message(
      Self.bridge(answering: MCPHTTPResponse(status: 403, body: envelope)))
    #expect(switchedOff.hasSuffix("The MCP server is switched off."), "the server's own words")

    let reach = try await Self.message(Self.bridge(answering: MCPHTTPResponse(status: 404)))
    #expect(reach.contains("Reachable From"))

    // A notification is owed nothing, whatever happened to it.
    let notification = MCPHarness.body(Self.legacy("notifications/initialized", id: nil))
    #expect(await unanswered.handle(notification) == nil)
    #expect(await Self.bridge(answering: MCPHTTPResponse(status: 401)).handle(notification) == nil)
  }

  @Test("A header value that is not plain ASCII is sent in the form the endpoint decodes")
  func headerEncoding() {
    #expect(MCPHeader.encoded("list_chats") == "list_chats")
    for value in ["café", " padded", "line\nbreak"] {
      let encoded = MCPHeader.encoded(value)
      #expect(encoded.hasPrefix("=?base64?"))
      #expect(MCPHeader.decoded(encoded) == value)
    }
  }
}
