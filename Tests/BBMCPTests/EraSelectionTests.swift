//  EraSelectionTests
//  One endpoint, two protocol eras: the handshake revisions and the per-request one.
//
//  Each case is a rule the specification states for the framing, not for a tool, so a
//  client of either era can tell this server from one that does not speak its revision.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP era selection")
struct EraSelectionTests {

  private let harness = MCPHarness()

  // MARK: - Legacy

  @Test("`initialize` negotiates each legacy revision", arguments: ["2025-11-25", "2025-06-18"])
  func initializeNegotiates(_ version: String) async {
    let reply = await harness.legacy(
      "initialize",
      params: .object([
        "protocolVersion": .string(version), "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("test"), "version": .string("1")]),
      ]))
    #expect(reply.status == 200)
    #expect(reply.result?["protocolVersion"] == .string(version))
    #expect(
      reply.result?["capabilities"] == .object(["tools": .object([:]), "prompts": .object([:])]))
    #expect(reply.result?["serverInfo"]?["name"] == .string("bluebubbles-server"))
    #expect(reply.result?["serverInfo"]?["version"] == .string("9.9.9"))
    #expect(reply.result?["instructions"]?.stringValue?.isEmpty == false)
    // A legacy result carries none of the modern framing.
    #expect(reply.result?["resultType"] == nil)
  }

  @Test(
    "`initialize` answers a revision it does not speak with its newest legacy one",
    arguments: ["2024-11-05", "2025-03-26", "2026-07-28", "1900-01-01"])
  func initializeFallsBack(_ version: String) async {
    let reply = await harness.legacy(
      "initialize", params: .object(["protocolVersion": .string(version)]))
    #expect(reply.status == 200)
    #expect(reply.result?["protocolVersion"] == .string("2025-11-25"))
  }

  @Test("`initialize` assigns no session")
  func noSession() async {
    let reply = await harness.legacy(
      "initialize", params: .object(["protocolVersion": .string("2025-11-25")]))
    let names = Set(reply.response.headers.keys.map { $0.lowercased() })
    #expect(!names.contains("mcp-session-id"))
    #expect(names == ["content-type"])
  }

  @Test("`initialize` without a version is invalid params")
  func initializeNeedsAVersion() async {
    #expect(await harness.legacy("initialize", params: .object([:])).errorCode == -32602)
  }

  @Test("A request with no version anywhere is served as legacy")
  func unversionedIsLegacy() async {
    let reply = await harness.legacy("tools/list")
    #expect(reply.status == 200)
    #expect(reply.result?["tools"]?.arrayValue?.isEmpty == false)
    #expect(reply.result?["resultType"] == nil)
    #expect(reply.result?["ttlMs"] == nil)
  }

  @Test("A legacy version header selects legacy", arguments: ["2025-11-25", "2025-06-18"])
  func legacyHeader(_ version: String) async {
    let reply = await harness.legacy("tools/list", headers: ["MCP-Protocol-Version": version])
    #expect(reply.status == 200)
    #expect(reply.result?["resultType"] == nil)
  }

  @Test("A version header this server does not speak is a 400 naming the ones it does")
  func unknownHeaderVersion() async {
    let reply = await harness.legacy("tools/list", headers: ["MCP-Protocol-Version": "2025-03-26"])
    #expect(reply.status == 400)
    #expect(reply.errorCode == -32022)
    #expect(reply.error?["data"]?["requested"] == .string("2025-03-26"))
  }

  // MARK: - Modern

  @Test("`server/discover` lists every revision, the capabilities and the server")
  func discover() async {
    let reply = await harness.modern("server/discover", id: .string("discover-1"))
    #expect(reply.status == 200)
    #expect(reply.json?["id"] == .string("discover-1"))
    #expect(
      reply.result?["supportedVersions"]
        == .array([.string("2026-07-28"), .string("2025-11-25"), .string("2025-06-18")]))
    #expect(
      reply.result?["capabilities"]
        == .object([
          "tools": .object([:]), "prompts": .object([:]),
          "extensions": .object(["io.modelcontextprotocol/events": .object([:])]),
        ]))
    #expect(reply.result?["resultType"] == .string("complete"))
    #expect(reply.result?["cacheScope"] == .string("public"))
    #expect((reply.result?["ttlMs"]?.intValue ?? -1) >= 0)
    let server = reply.result?["_meta"]?["io.modelcontextprotocol/serverInfo"]
    #expect(server?["name"] == .string("bluebubbles-server"))
    #expect(server?["version"] == .string("9.9.9"))
  }

  @Test("Every modern result says it is complete and names the server")
  func modernResultsAreFramed() async {
    let list = await harness.modern("tools/list")
    #expect(list.result?["resultType"] == .string("complete"))
    #expect(list.result?["_meta"]?["io.modelcontextprotocol/serverInfo"] != nil)
    // Private: the list is filtered by the token's grants.
    #expect(list.result?["cacheScope"] == .string("private"))
    #expect((list.result?["ttlMs"]?.intValue ?? -1) >= 0)

    let call = await harness.modern("tools/call", params: ["name": .string("get_server_status")])
    #expect(call.status == 200)
    #expect(call.result?["resultType"] == .string("complete"))
    #expect(call.result?["_meta"]?["io.modelcontextprotocol/serverInfo"] != nil)
    #expect(call.result?["isError"] == .bool(false))
  }

  @Test("A modern request for a revision this server does not speak is a 400 with `supported`")
  func unsupportedVersion() async {
    let reply = await harness.modern("tools/list", version: "2099-01-01")
    #expect(reply.status == 400)
    #expect(reply.errorCode == -32022)
    #expect(
      reply.error?["data"]?["supported"]
        == .array([.string("2026-07-28"), .string("2025-11-25"), .string("2025-06-18")]))
    #expect(reply.error?["data"]?["requested"] == .string("2099-01-01"))
  }

  @Test("A legacy revision declared per request is served in the legacy framing")
  func legacyVersionInMeta() async {
    let reply = await harness.modern("tools/list", version: "2025-11-25")
    #expect(reply.status == 200)
    #expect(reply.result?["tools"] != nil)
    #expect(reply.result?["resultType"] == nil)
  }

  @Test("The version header must be present and must match the body")
  func versionHeaderMismatch() async {
    let missing = await harness.modern("tools/list", headers: ["MCP-Protocol-Version": ""])
    #expect(missing.status == 400)
    #expect(missing.errorCode == -32020)

    let different = await harness.modern(
      "tools/list", headers: ["MCP-Protocol-Version": "2025-11-25"])
    #expect(different.status == 400)
    #expect(different.errorCode == -32020)
  }

  @Test(
    "A modern version header over a body declaring another version is a mismatch, whatever the body's version",
    arguments: ["2099-01-01", "2025-11-25"])
  func modernHeaderOverAnotherBodyVersion(_ bodyVersion: String) async {
    // Without the header rule the unknown version would be answered -32022 and the legacy
    // one served, each treating a request whose two halves disagree as a coherent one.
    let reply = await harness.modern(
      "tools/list", version: bodyVersion,
      headers: ["MCP-Protocol-Version": MCPHarness.modernVersion])
    #expect(reply.status == 400)
    #expect(reply.errorCode == -32020)
    #expect(reply.json?["id"]?.intValue == 1)
  }

  @Test("`initialize` declared in the modern revision is a method that no longer exists")
  func modernInitializeIsNotFound() async {
    let reply = await harness.modern(
      "initialize",
      params: [
        "protocolVersion": .string("2025-11-25"), "capabilities": .object([:]),
        "clientInfo": .object(["name": .string("t"), "version": .string("1")]),
      ])
    #expect(reply.status == 404)
    #expect(reply.errorCode == -32601)
    #expect(reply.result == nil)
  }

  @Test("`initialize` under a modern version header alone is still the legacy handshake")
  func initializeWithOnlyAModernHeader() async {
    let reply = await harness.legacy(
      "initialize", params: .object(["protocolVersion": .string("2025-11-25")]),
      headers: ["MCP-Protocol-Version": MCPHarness.modernVersion])
    #expect(reply.status == 200)
    #expect(reply.result?["protocolVersion"] == .string("2025-11-25"))
  }

  @Test("`Mcp-Method` must be present and must match the body")
  func methodHeaderMismatch() async {
    let missing = await harness.modern("tools/list", headers: ["Mcp-Method": ""])
    #expect(missing.status == 400)
    #expect(missing.errorCode == -32020)

    let different = await harness.modern("tools/list", headers: ["Mcp-Method": "tools/call"])
    #expect(different.status == 400)
    #expect(different.errorCode == -32020)
    #expect(different.json?["id"]?.intValue == 1)
  }

  @Test("`Mcp-Name` must name the tool the body calls, and nothing runs when it does not")
  func nameHeaderMismatch() async {
    let params: [String: JSONValue] = ["name": .string("list_chats")]
    let missing = await harness.modern("tools/call", params: params, headers: ["Mcp-Name": ""])
    #expect(missing.status == 400)
    #expect(missing.errorCode == -32020)

    let different = await harness.modern(
      "tools/call", params: params, headers: ["Mcp-Name": "get_server_status"])
    #expect(different.status == 400)
    #expect(different.errorCode == -32020)
    #expect(harness.records.value.isEmpty)
  }

  @Test("`Mcp-Name` in the Base64 form is decoded before it is compared")
  func nameHeaderBase64() async {
    let encoded = Data("list_chats".utf8).base64EncodedString()
    let matching = await harness.modern(
      "tools/call", params: ["name": .string("list_chats")],
      headers: ["Mcp-Name": "=?base64?\(encoded)?="])
    #expect(matching.status == 200)
    #expect(matching.result?["isError"] == .bool(false))

    let other = Data("get_server_status".utf8).base64EncodedString()
    let different = await harness.modern(
      "tools/call", params: ["name": .string("list_chats")],
      headers: ["Mcp-Name": "=?base64?\(other)?="])
    #expect(different.errorCode == -32020)

    let garbage = await harness.modern(
      "tools/call", params: ["name": .string("list_chats")],
      headers: ["Mcp-Name": "=?base64?***?="])
    #expect(garbage.errorCode == -32020)
  }

  @Test("A modern request missing its required `_meta` is invalid params, answered 400")
  func missingMeta() async {
    // The header says modern; the body carries no version.
    let noVersion = await harness.legacy(
      "tools/list", headers: ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/list"])
    #expect(noVersion.status == 400)
    #expect(noVersion.errorCode == -32602)

    // A version and no capabilities.
    let body = MCPHarness.body(
      .object([
        "jsonrpc": .string("2.0"), "id": .int(3), "method": .string("tools/list"),
        "params": .object([
          "_meta": .object(["io.modelcontextprotocol/protocolVersion": .string("2026-07-28")])
        ]),
      ]))
    let noCapabilities = await harness.send(
      body, headers: ["MCP-Protocol-Version": "2026-07-28", "Mcp-Method": "tools/list"])
    #expect(noCapabilities.status == 400)
    #expect(noCapabilities.errorCode == -32602)

    let bareDiscover = await harness.legacy("server/discover")
    #expect(bareDiscover.status == 400)
    #expect(bareDiscover.errorCode == -32602)
  }

  @Test("The same tool call answers the same content in either era")
  func erasAgreeOnContent() async {
    let legacy = await harness.call("get_server_status")
    let modern = await harness.modern(
      "tools/call", params: ["name": .string("get_server_status")])
    #expect(legacy.structured != nil)
    #expect(legacy.structured == modern.structured)
    #expect(harness.records.value.map(\.era) == [.legacy, .modern])
  }
}
