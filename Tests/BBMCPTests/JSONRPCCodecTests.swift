//  JSONRPCCodecTests
//  One JSON-RPC message per body, and the standard error for everything that is not one.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP JSON-RPC framing")
struct JSONRPCCodecTests {

  private let harness = MCPHarness()

  @Test("A body that is not JSON is a parse error, answered 400 with no id")
  func parseError() async {
    let reply = await harness.send(Data("{not json".utf8))
    #expect(reply.status == 400)
    #expect(reply.errorCode == -32700)
    #expect(reply.json?["id"] == nil)
    #expect(reply.json?["jsonrpc"] == .string("2.0"))
  }

  @Test("An array body is an invalid request: no revision served carries batches")
  func batchIsRefused() async {
    let batch =
      #"[{"jsonrpc":"2.0","id":1,"method":"ping"},{"jsonrpc":"2.0","id":2,"method":"ping"}]"#
    let reply = await harness.send(Data(batch.utf8))
    #expect(reply.status == 400)
    #expect(reply.errorCode == -32600)
    #expect(harness.records.value.isEmpty)
  }

  @Test(
    "A message that is not a request is an invalid request",
    arguments: [
      #""just a string""#,
      #"{"id":1,"method":"ping"}"#,
      #"{"jsonrpc":"1.0","id":1,"method":"ping"}"#,
      #"{"jsonrpc":"2.0","id":1}"#,
      #"{"jsonrpc":"2.0","id":1,"method":7}"#,
      #"{"jsonrpc":"2.0","id":null,"method":"ping"}"#,
      #"{"jsonrpc":"2.0","id":1.5,"method":"ping"}"#,
      #"{"jsonrpc":"2.0","id":true,"method":"ping"}"#,
    ])
  func invalidRequest(_ body: String) async {
    let reply = await harness.send(Data(body.utf8))
    #expect(reply.status == 400, "\(body)")
    #expect(reply.errorCode == -32600, "\(body)")
  }

  @Test("An invalid request still echoes an id it could read")
  func invalidRequestKeepsItsID() async {
    let reply = await harness.send(Data(#"{"jsonrpc":"1.0","id":"abc","method":"ping"}"#.utf8))
    #expect(reply.errorCode == -32600)
    #expect(reply.json?["id"] == .string("abc"))
  }

  @Test("`params` that is not an object is invalid params")
  func positionalParams() async {
    let reply = await harness.send(
      Data(#"{"jsonrpc":"2.0","id":4,"method":"tools/list","params":[1,2]}"#.utf8))
    #expect(reply.errorCode == -32602)
    #expect(reply.json?["id"]?.intValue == 4)
  }

  @Test("The id comes back as the type it was sent as")
  func idIsEchoed() async {
    let text = await harness.legacy("ping", id: .string("request-7"))
    #expect(text.status == 200)
    #expect(text.json?["id"] == .string("request-7"))
    #expect(text.result == .object([:]))

    let number = await harness.legacy("ping", id: .int(42))
    #expect(number.json?["id"]?.intValue == 42)
    #expect(number.error == nil)
  }

  @Test(
    "A notification is accepted with 202 and no body",
    arguments: ["notifications/initialized", "notifications/unheard-of"])
  func notification(_ method: String) async {
    let reply = await harness.send(Data(#"{"jsonrpc":"2.0","method":"\#(method)"}"#.utf8))
    #expect(reply.status == 202)
    #expect(reply.response.body.isEmpty)
  }

  @Test("A legacy client's response is accepted; a modern client's is refused")
  func clientResponse() async {
    let body = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)
    let legacy = await harness.send(body, headers: ["MCP-Protocol-Version": "2025-11-25"])
    #expect(legacy.status == 202)
    #expect(legacy.response.body.isEmpty)

    let unversioned = await harness.send(body)
    #expect(unversioned.status == 202)

    let modern = await harness.send(body, headers: ["MCP-Protocol-Version": "2026-07-28"])
    #expect(modern.status == 400)
    #expect(modern.errorCode == -32600)
  }

  @Test("An unknown method is method-not-found: 200 in the legacy era, 404 in the modern")
  func methodNotFound() async {
    let legacy = await harness.legacy("resources/list")
    #expect(legacy.status == 200)
    #expect(legacy.errorCode == -32601)

    let modern = await harness.modern("resources/list")
    #expect(modern.status == 404)
    #expect(modern.errorCode == -32601)
    #expect(modern.json?["id"]?.intValue == 1)
  }

  @Test("`ping` is a legacy method only: the modern revision removed it")
  func ping() async {
    #expect(await harness.legacy("ping").result == .object([:]))
    let modern = await harness.modern("ping")
    #expect(modern.status == 404)
    #expect(modern.errorCode == -32601)
  }

  @Test("A tool call without a name, or with arguments that are not an object, is invalid params")
  func malformedToolCall() async {
    let unnamed = await harness.legacy("tools/call", params: .object([:]))
    #expect(unnamed.errorCode == -32602)

    let positional = await harness.legacy(
      "tools/call",
      params: .object(["name": .string("list_chats"), "arguments": .array([])]))
    #expect(positional.errorCode == -32602)
    #expect(harness.records.value.isEmpty)
  }

  @Test("An unknown tool is a protocol error naming it, as the specification shows")
  func unknownTool() async {
    let reply = await harness.call("delete_everything")
    #expect(reply.errorCode == -32602)
    #expect(reply.error?["message"] == .string("Unknown tool: delete_everything"))
  }

  // MARK: - The transport's own refusals

  @Test("GET and DELETE are 405 with Allow: POST", arguments: ["GET", "DELETE", "PUT"])
  func methodNotAllowed(_ method: String) async {
    let reply = await harness.send(Data(), method: method)
    #expect(reply.status == 405)
    #expect(reply.response.headers["Allow"] == "POST")
  }

  @Test("Any Origin header is a 403, before the body is read")
  func originIsRefused() async {
    let body = Data(
      #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"list_chats"}}"#.utf8)
    for origin in ["https://example.com", "http://localhost:1234", "null"] {
      let reply = await harness.send(body, headers: ["Origin": origin])
      #expect(reply.status == 403, "\(origin)")
    }
    #expect(harness.records.value.isEmpty)
  }

  @Test("A client that accepts neither JSON nor anything is a 406; no Accept is served")
  func acceptNegotiation() async {
    let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
    #expect(await harness.send(body, headers: ["Accept": "text/event-stream"]).status == 406)
    #expect(await harness.send(body, headers: ["Accept": "*/*"]).status == 200)
    #expect(await harness.send(body, headers: ["Accept": "application/json;q=0.9"]).status == 200)

    let bare = await harness.endpoint.handle(
      MCPHTTPRequest(method: "POST", headers: [:], body: body), caller: MCPHarness.caller())
    #expect(bare.status == 200)
  }

  @Test("A body that is not declared as JSON is a 415")
  func contentType() async {
    let body = Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)
    #expect(await harness.send(body, headers: ["Content-Type": "text/plain"]).status == 415)
    #expect(
      await harness.send(body, headers: ["Content-Type": "application/json; charset=utf-8"])
        .status == 200)
  }

  @Test("Every JSON answer says it is JSON; header names are matched without regard to case")
  func headers() async {
    let reply = await harness.send(
      Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8),
      headers: ["mcp-PROTOCOL-version": "2025-06-18"])
    #expect(reply.status == 200)
    #expect(reply.response.headers["Content-Type"] == "application/json")
  }
}
