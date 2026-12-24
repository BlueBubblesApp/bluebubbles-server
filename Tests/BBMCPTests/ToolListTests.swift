//  ToolListTests
//  What `tools/list` offers, to whom, and in what shape.

import BBCore
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP tool listing")
struct ToolListTests {

  private let harness = MCPHarness()

  private func names(_ grants: Set<MCPGrant>) async -> [String] {
    let reply = await harness.legacy("tools/list", caller: MCPHarness.caller(grants))
    return reply.result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
  }

  @Test("A read token is offered the eight read tools, in registry order, every time")
  func readOnly() async {
    let expected = [
      "get_server_status", "list_chats", "get_chat_messages", "search_messages",
      "get_recent_messages", "list_unanswered_chats", "get_poll", "list_scheduled_messages",
    ]
    #expect(await names([.read]) == expected)
    #expect(await names([.read]) == expected)
  }

  @Test("`find_contact` is listed only with the contacts grant")
  func contactsGrant() async {
    #expect(!(await names([.read])).contains("find_contact"))
    #expect(await names([.read, .contacts]).last == "find_contact")
    #expect(await names([.contacts]) == ["find_contact"])
  }

  @Test("A token with no grant is offered nothing, and the send grant adds no read tool")
  func noGrants() async {
    #expect(await names([]).isEmpty)
    #expect(await names([.send]).isEmpty)
  }

  @Test("`get_attachment` is listed only with the attachments grant, which no read implies")
  func attachmentsGrant() async {
    #expect(!(await names([.read, .contacts])).contains("get_attachment"))
    #expect(await names([.attachments]) == ["get_attachment", "save_attachment"])
    #expect(
      await names([.read, .attachments]) == [
        "get_server_status", "list_chats", "get_chat_messages", "search_messages",
        "get_recent_messages", "list_unanswered_chats", "get_attachment", "save_attachment",
        "get_poll",
        "list_scheduled_messages",
      ])
  }

  @Test("An unlisted condition hides a tool from the list and refuses the call")
  func isListedGatesBoth() async {
    let hidden = MCPTool(
      name: "hidden_tool", title: "Hidden", description: "Never offered.",
      inputSchema: MCPSchema.object([:]), outputSchema: MCPSchema.object([:]),
      annotations: .read, grant: .read, isListed: { _ in false },
      run: { _, _ in MCPToolOutput(structured: .object([:])) })
    let endpoint = MCPEndpoint(
      data: harness.data, registry: MCPToolRegistry(tools: [hidden, MCPReadTools.listChats]))
    let request = MCPHTTPRequest(
      method: "POST", headers: [:],
      body: Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
    let list = MCPReply(response: await endpoint.handle(request, caller: MCPHarness.caller()))
    #expect(list.result?["tools"]?.arrayValue?.count == 1)
    #expect(list.result?["tools"]?[0]?["name"] == .string("list_chats"))

    let call = MCPHTTPRequest(
      method: "POST", headers: [:],
      body: Data(
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hidden_tool"}}"#.utf8))
    let refused = MCPReply(response: await endpoint.handle(call, caller: MCPHarness.caller()))
    #expect(refused.isToolError)
  }

  @Test("Tool names are unique and within the protocol's character set")
  func toolNames() {
    let names = MCPToolRegistry.standard.tools.map(\.name)
    #expect(Set(names).count == names.count)
    for name in names {
      #expect(name.wholeMatch(of: /[A-Za-z0-9_.\-]{1,128}/) != nil, "\(name)")
    }
  }

  @Test("Every tool describes itself: title, description, both schemas and honest hints")
  func descriptors() async {
    let reply = await harness.legacy("tools/list")
    let tools = reply.result?["tools"]?.arrayValue ?? []
    #expect(tools.count == 9)
    for tool in tools {
      let name = tool["name"]?.stringValue ?? "?"
      #expect(tool["title"]?.stringValue?.isEmpty == false, "\(name)")
      #expect((tool["description"]?.stringValue?.count ?? 0) > 40, "\(name)")
      // Every read tool reads only, and reaches nobody outside this server.
      #expect(tool["annotations"]?["readOnlyHint"] == .bool(true), "\(name)")
      #expect(tool["annotations"]?["destructiveHint"] == .bool(false), "\(name)")
      #expect(tool["annotations"]?["openWorldHint"] == .bool(false), "\(name)")
      for key in ["inputSchema", "outputSchema"] {
        let problems = Self.schemaProblems(tool[key] ?? .null, at: "\(name).\(key)")
        #expect(problems.isEmpty, "\(problems)")
        // No parameter is mirrored into a header: they are chat identifiers and search text.
        #expect(!Self.keys(of: tool[key] ?? .null).contains("x-mcp-header"), "\(name)")
      }
    }
  }

  @Test("`tools/list` has one page, so any cursor is refused rather than ignored")
  func cursorIsRefused() async {
    let reply = await harness.legacy("tools/list", params: .object(["cursor": .string("abc")]))
    #expect(reply.errorCode == -32602)
  }

  // MARK: - A structural check of the schemas

  private static let types: Set<String> = [
    "object", "array", "string", "integer", "number", "boolean", "null",
  ]

  /// What is wrong with a schema as JSON Schema 2020-12, for the keywords these tools use:
  /// every `type` is a known one, an object closes itself and requires only what it
  /// declares, and an array says what it holds.
  private static func schemaProblems(_ schema: JSONValue, at path: String) -> [String] {
    guard case .object(let fields) = schema else { return ["\(path): not an object"] }
    var problems: [String] = []
    let declared: [String]
    switch fields["type"] {
    case .string(let type)?: declared = [type]
    case .array(let list)?: declared = list.compactMap(\.stringValue)
    case nil: declared = []
    default: return ["\(path): `type` is neither a string nor a list"]
    }
    for type in declared where !types.contains(type) { problems.append("\(path): type \(type)") }
    if declared.isEmpty, fields["anyOf"] == nil { problems.append("\(path): no type") }

    if declared.contains("object") {
      guard case .object(let properties)? = fields["properties"] else {
        return problems + ["\(path): an object without `properties`"]
      }
      if fields["additionalProperties"] != .bool(false) {
        problems.append("\(path): an object that does not close itself")
      }
      for name in fields["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
      where properties[name] == nil {
        problems.append("\(path): requires undeclared `\(name)`")
      }
      for (name, property) in properties {
        problems += schemaProblems(property, at: "\(path).\(name)")
      }
    }
    if declared.contains("array") {
      guard let items = fields["items"] else { return problems + ["\(path): no `items`"] }
      problems += schemaProblems(items, at: "\(path)[]")
    }
    for (index, option) in (fields["anyOf"]?.arrayValue ?? []).enumerated() {
      problems += schemaProblems(option, at: "\(path)|\(index)")
    }
    return problems
  }

  private static func keys(of value: JSONValue) -> Set<String> {
    switch value {
    case .object(let fields):
      fields.reduce(into: Set(fields.keys)) { $0.formUnion(keys(of: $1.value)) }
    case .array(let values):
      values.reduce(into: Set<String>()) { $0.formUnion(keys(of: $1)) }
    default: []
    }
  }
}
