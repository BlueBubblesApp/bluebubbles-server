//  SearchToolTests
//  The arguments of search_messages, list_unanswered_chats and get_chat_messages' `around`:
//  what each refuses, and what the data source is asked. `InterfaceDataSourceTests` holds what
//  comes back from a database.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP searching")
struct SearchToolTests {

  private static let address = "someone@example.com"

  @Test(
    "A search that says nothing, or says something it cannot mean, is refused with the reason",
    arguments: [
      ([:], "at least one of"),
      (["since": .string("2023-01-01T00:00:00Z")], "at least one of"),
      (["from": .array([.string("Ana")])], "neither"),
      (["from": .array([])], "between 1 and 10"),
      (["from": .array([.string(address)]), "is_from_me": .bool(true)], "other people"),
      (["contains": .string("sticker")], "must be one of"),
      (["query": .string("photo"), "since": .string("yesterday")], "ISO 8601"),
      (["query": .string("photo"), "since": .string("2100-01-01T00:00:00Z")], "later than"),
      (
        [
          "query": .string("photo"), "since": .string("2023-02-01T00:00:00Z"),
          "until": .string("2023-01-01T00:00:00Z"),
        ], "earlier than"
      ),
    ] as [([String: JSONValue], String)])
  func refusedSearches(arguments: [String: JSONValue], reason: String) async {
    let harness = MCPHarness()
    let reply = await harness.call("search_messages", arguments)
    #expect(reply.isToolError)
    #expect(reply.text?.contains(reason) == true, "\(reply.text ?? "")")
    #expect(harness.data.script.value.searches.isEmpty)
  }

  @Test("Every condition reaches the search, and false is not the same as unsaid")
  func conditions() async throws {
    let harness = MCPHarness()
    let until = "2023-03-31T00:00:00Z"
    _ = await harness.call(
      "search_messages",
      [
        "from": .array([.string(Self.address)]), "contains": .string("link"),
        "since": .string("2023-03-01T00:00:00Z"), "until": .string(until),
        "is_from_me": .bool(false),
      ])
    _ = await harness.call("search_messages", ["contains": .string("video")])
    let script = harness.data.script.value
    let first = try #require(script.searches.first)
    #expect(first.from == [Self.address])
    #expect(first.contains == .link)
    #expect(first.isFromMe == false)
    #expect(first.text == nil)
    #expect(first.since == ISO8601Timestamp.date(from: "2023-03-01T00:00:00Z"))
    #expect(script.searchedUntil.first == ISO8601Timestamp.date(from: until))
    #expect(script.searches.last?.isFromMe == nil)
  }

  @Test("Unanswered chats default to two weeks and no groups, and page")
  func unanswered() async throws {
    var script = ScriptedDataSource.Script()
    script.unanswered = MCPHarness.messages(12, in: MCPHarness.chatA).map {
      MCPRecentMessage(message: $0, chat: MCPChat(id: MCPHarness.chatA))
    }
    let harness = MCPHarness(script)
    let first = await harness.call("list_unanswered_chats", ["waiting_on": .string("owner")])
    #expect(first.structured?["messages"]?.arrayValue?.count == 10)
    let cursor = try #require(first.structured?["next_cursor"])
    let rest = await harness.call(
      "list_unanswered_chats", ["waiting_on": .string("owner"), "cursor": cursor])
    #expect(rest.structured?["messages"]?.arrayValue?.count == 2)

    let asked = try #require(harness.data.script.value.unansweredQueries.first)
    #expect(asked.waitingOnOwner)
    #expect(!asked.includeGroups)
    #expect(asked.before.timeIntervalSince(asked.since) == 14 * 24 * 3_600)
    for refused in [[:], ["waiting_on": JSONValue.string("me")]] {
      #expect(await harness.call("list_unanswered_chats", refused).isToolError)
    }
  }

  @Test("`around` is refused with `before`, and for a message the chat does not have")
  func around() async {
    var script = ScriptedDataSource.Script()
    script.messages[MCPHarness.chatA] = MCPHarness.messages(5, in: MCPHarness.chatA)
    let harness = MCPHarness(script)
    let page = await harness.call(
      "get_chat_messages", ["chat_id": .string(MCPHarness.chatA), "limit": .int(2)])
    let id = page.structured?["messages"]?[1]?["message_id"] ?? .null
    let both = await harness.call(
      "get_chat_messages",
      [
        "chat_id": .string(MCPHarness.chatA), "around": id,
        "before": page.structured?["next_cursor"] ?? .null,
      ])
    #expect(both.isToolError)
    let unknown = await harness.call(
      "get_chat_messages",
      ["chat_id": .string(MCPHarness.chatA), "around": .string("no-such-message")])
    #expect(unknown.isToolError)
    let found = await harness.call(
      "get_chat_messages", ["chat_id": .string(MCPHarness.chatA), "around": id])
    #expect(found.structured?["messages"]?.arrayValue?.count == 5)
  }
}
