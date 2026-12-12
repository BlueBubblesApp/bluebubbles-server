//  ReadToolTests
//  The five read tools against a scripted data source: grants, ceilings, cursors, the read
//  budget, the framing line, and what never leaves.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP read tools")
struct ReadToolTests {

  private static func script(messages count: Int = 0) -> ScriptedDataSource.Script {
    var script = ScriptedDataSource.Script()
    script.messages[MCPHarness.chatA] = MCPHarness.messages(count, in: MCPHarness.chatA)
    return script
  }

  private static func chats(_ count: Int) -> [MCPChat] {
    (0..<count).map { index in
      MCPChat(
        id: "iMessage;+;chat\(String(format: "%018d", index))", displayName: "Group \(index)",
        participants: [MCPParticipant(address: "someone@example.com", name: "Sam Example")],
        isGroup: true, service: "iMessage",
        lastMessageAt: Date(timeIntervalSince1970: 1_717_243_200), lastMessageText: "See you")
    }
  }

  // MARK: - Grants

  @Test("A tool the token has no grant for is refused in words, and recorded as denied")
  func grantMissing() async {
    let harness = MCPHarness()
    let reply = await harness.call(
      "find_contact", ["query": .string("Sam")], caller: MCPHarness.caller([.read]))
    #expect(reply.status == 200)
    #expect(reply.isToolError)
    #expect(reply.text?.contains("Look up contacts") == true)
    #expect(reply.structured == nil)
    let record = harness.records.value.first
    #expect(record?.outcome == .denied)
    #expect(record?.denial == .grantMissing)
    #expect(record?.tool == "find_contact")
  }

  @Test("A token with only the contacts grant cannot read messages")
  func readGrantIsRequired() async {
    let harness = MCPHarness(Self.script(messages: 3))
    let calls: [(String, [String: JSONValue])] = [
      ("list_chats", [:]), ("get_server_status", [:]),
      ("get_chat_messages", ["chat_id": JSONValue.string(MCPHarness.chatA)]),
      ("search_messages", ["query": JSONValue.string("message")]),
    ]
    for (tool, arguments) in calls {
      let reply = await harness.call(tool, arguments, caller: MCPHarness.caller([.contacts]))
      #expect(reply.isToolError, "\(tool)")
      #expect(reply.structured == nil, "\(tool)")
    }
    #expect(harness.records.value.allSatisfy { $0.outcome == .denied })
    #expect(harness.data.script.value.largestLimit == 0, "a denied call reached the data")
  }

  // MARK: - Every call is observed, inside the request's audit context

  @Test("A call is reported with its tool, client, outcome and count, in the caller's context")
  func observed() async {
    let harness = MCPHarness(Self.script(messages: 3))
    _ = await harness.call(
      "get_chat_messages", ["chat_id": .string(MCPHarness.chatA)],
      caller: MCPHarness.caller(id: "client-7"))
    let record = harness.records.value.first
    #expect(record?.tool == "get_chat_messages")
    #expect(record?.clientID == "client-7")
    #expect(record?.outcome == .success)
    #expect(record?.resultCount == 3)
    #expect(record?.era == .legacy)
    #expect(harness.contexts.value.first??.requestID == "request-1")
    #expect(harness.contexts.value.first??.actor == .client(address: "127.0.0.1"))
  }

  // MARK: - Arguments

  @Test("An argument the tool does not declare is refused before anything is read")
  func undeclaredArgument() async {
    let harness = MCPHarness(Self.script(messages: 3))
    let reply = await harness.call(
      "get_chat_messages",
      ["chat_id": .string(MCPHarness.chatA), "include_attachments": .bool(true)])
    #expect(reply.isToolError)
    #expect(reply.text?.contains("`include_attachments`") == true)
    #expect(harness.data.script.value.largestLimit == 0)
  }

  @Test("A missing, mistyped or out-of-range argument is a refusal the model can read")
  func badArguments() async {
    let harness = MCPHarness(Self.script(messages: 3))
    let cases: [(String, [String: JSONValue], String)] = [
      ("get_chat_messages", [:], "`chat_id` is required"),
      ("get_chat_messages", ["chat_id": .int(4)], "`chat_id` must be a string"),
      (
        "get_chat_messages", ["chat_id": .string(MCPHarness.chatA), "limit": .string("5")],
        "`limit` must be a whole number"
      ),
      ("search_messages", ["query": .string("ab")], "between 3 and 200"),
      (
        "search_messages", ["query": .string(String(repeating: "a", count: 201))],
        "between 3 and 200"
      ),
      ("find_contact", ["query": .string("a")], "between 2 and 100"),
      ("list_chats", ["cursor": .string("not-a-cursor")], "not a cursor"),
    ]
    for (tool, arguments, expected) in cases {
      let reply = await harness.call(tool, arguments)
      #expect(reply.isToolError, "\(tool) \(arguments)")
      #expect(reply.text?.contains(expected) == true, "\(tool): \(reply.text ?? "")")
    }
    #expect(harness.records.value.allSatisfy { $0.outcome == .failure })
  }

  // MARK: - get_server_status

  @Test("The status reports the server, the token's permissions and its budget, and no address")
  func serverStatus() async {
    let harness = MCPHarness(Self.script(messages: 30), readLimit: 100)
    _ = await harness.call(
      "get_chat_messages", ["chat_id": .string(MCPHarness.chatA), "limit": .int(30)])
    let reply = await harness.call(
      "get_server_status", caller: MCPHarness.caller([.read]))
    let status = reply.structured
    #expect(status?["server_version"] == .string("9.9.9"))
    #expect(status?["macos_version"] == .string("14.6.1"))
    #expect(status?["search_covers_recent_messages"] == .bool(true))
    #expect(status?["reactions_available"] == .bool(false))
    #expect(status?["permissions"]?["read_messages"] == .bool(true))
    #expect(status?["permissions"]?["look_up_contacts"] == .bool(false))
    #expect(status?["permissions"]?["send_messages"] == .bool(false))
    #expect(status?["read_budget"]?["messages_per_hour"]?.intValue == 100)
    #expect(status?["read_budget"]?["remaining"]?.intValue == 70)
    #expect(
      status?.objectKeys == [
        "server_version", "macos_version", "search_covers_recent_messages",
        "reactions_available", "permissions", "read_budget", "send_budget",
      ])
    // No preamble: nothing here was written by anyone else.
    #expect(reply.text?.hasPrefix("{") == true)
  }

  // MARK: - list_chats

  @Test("Chats default to ten, clamp at twenty-five, and page without overlap")
  func chatPaging() async {
    var script = ScriptedDataSource.Script()
    script.chats = Self.chats(60)
    let harness = MCPHarness(script)

    let first = await harness.call("list_chats")
    #expect(first.structured?["chats"]?.arrayValue?.count == 10)

    let clamped = await harness.call("list_chats", ["limit": .int(500)])
    #expect(clamped.structured?["chats"]?.arrayValue?.count == 25)
    let floor = await harness.call("list_chats", ["limit": .int(-3)])
    #expect(floor.structured?["chats"]?.arrayValue?.count == 1)
    #expect(harness.data.script.value.largestLimit == 26, "one row past the ceiling, no more")

    var seen: [String] = []
    var cursor: JSONValue?
    var pages = 0
    repeat {
      var arguments: [String: JSONValue] = ["limit": .int(25)]
      if let cursor { arguments["cursor"] = cursor }
      let page = await harness.call("list_chats", arguments)
      seen += page.structured?["chats"]?.arrayValue?.compactMap { $0["chat_id"]?.stringValue } ?? []
      cursor = page.structured?["next_cursor"].flatMap { $0.isNull ? nil : $0 }
      pages += 1
    } while cursor != nil && pages < 10
    #expect(pages == 3)
    #expect(seen == script.chats.map(\.id))
  }

  @Test("A chat is its name, its people and a bounded preview, under the framing line")
  func chatShape() async throws {
    var script = ScriptedDataSource.Script()
    script.chats = [
      MCPChat(
        id: MCPHarness.chatA, displayName: nil,
        participants: [
          MCPParticipant(address: "someone@example.com", name: "Sam Example"),
          MCPParticipant(address: "+12025550143", name: nil),
        ],
        isGroup: false, service: "iMessage",
        lastMessageAt: Date(timeIntervalSince1970: 1_717_243_200),
        lastMessageText: String(repeating: "x", count: 500))
    ]
    let harness = MCPHarness(script)
    let reply = await harness.call("list_chats")
    let chat = try #require(reply.structured?["chats"]?[0])
    #expect(chat["chat_id"] == .string(MCPHarness.chatA))
    #expect(chat["name"] == .string("Sam Example, +12025550143"))
    #expect(chat["participants"]?[1]?["name"] == .null)
    #expect(chat["last_message_at"] == .string("2024-06-01T12:00:00.000Z"))
    #expect(chat["last_message_preview"]?.stringValue?.count == 201)
    #expect(reply.structured?["next_cursor"] == .null)
    #expect(reply.text?.hasPrefix(MCPReadTools.framing) == true)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.listChats).isEmpty)
  }

  // MARK: - get_chat_messages

  @Test("Messages default to twenty, clamp at fifty, and page to the end without overlap")
  func messagePaging() async {
    let harness = MCPHarness(Self.script(messages: 120))
    let chat: JSONValue = .string(MCPHarness.chatA)

    let first = await harness.call("get_chat_messages", ["chat_id": chat])
    #expect(first.structured?["messages"]?.arrayValue?.count == 20)
    #expect(first.structured?["chat_id"] == chat)
    let clamped = await harness.call("get_chat_messages", ["chat_id": chat, "limit": .int(999)])
    #expect(clamped.structured?["messages"]?.arrayValue?.count == 50)
    #expect(harness.data.script.value.largestLimit == 51)

    var seen: [String] = []
    var cursor: JSONValue?
    var pages = 0
    repeat {
      var arguments: [String: JSONValue] = ["chat_id": chat, "limit": .int(50)]
      if let cursor { arguments["before"] = cursor }
      let page = await harness.call("get_chat_messages", arguments)
      seen +=
        page.structured?["messages"]?.arrayValue?.compactMap { $0["message_id"]?.stringValue } ?? []
      cursor = page.structured?["next_cursor"].flatMap { $0.isNull ? nil : $0 }
      pages += 1
    } while cursor != nil && pages < 10
    #expect(pages == 3)
    #expect(seen == (0..<120).map { "\(MCPHarness.chatA)#\($0)" })
  }

  @Test("A message that arrives while paging moves nothing: the cursor is anchored")
  func cursorIsAnchored() async {
    let harness = MCPHarness(Self.script(messages: 30))
    let chat: JSONValue = .string(MCPHarness.chatA)
    let first = await harness.call("get_chat_messages", ["chat_id": chat, "limit": .int(10)])
    let cursor = first.structured?["next_cursor"] ?? .null

    harness.data.script.withLock { script in
      let arrival = MCPMessage(
        id: "arrival", chatID: MCPHarness.chatA,
        sentAt: Date(timeIntervalSince1970: 1_717_243_200 + 600), text: "new")
      script.messages[MCPHarness.chatA]?.insert(arrival, at: 0)
    }
    let second = await harness.call(
      "get_chat_messages", ["chat_id": chat, "limit": .int(10), "before": cursor])
    let ids = second.structured?["messages"]?.arrayValue?.compactMap {
      $0["message_id"]?.stringValue
    }
    #expect(ids == (10..<20).map { "\(MCPHarness.chatA)#\($0)" })
  }

  @Test("An unknown chat is a refusal that says what to do, and spends no budget")
  func unknownChat() async {
    let harness = MCPHarness(Self.script(messages: 3), readLimit: 10)
    let reply = await harness.call("get_chat_messages", ["chat_id": .string("iMessage;-;nobody")])
    #expect(reply.isToolError)
    #expect(reply.text?.contains("list_chats") == true)
    #expect(harness.records.value.first?.outcome == .failure)
    let status = await harness.call("get_server_status")
    #expect(status.structured?["read_budget"]?["remaining"]?.intValue == 10)
  }

  @Test("A message is who, when and what, with attachments as kinds and counts only")
  func messageShape() async throws {
    var script = ScriptedDataSource.Script()
    script.messages[MCPHarness.chatA] = [
      MCPMessage(
        id: "m-1", chatID: MCPHarness.chatA, isFromMe: false,
        sender: MCPParticipant(address: "someone@example.com", name: "Sam Example"),
        sentAt: Date(timeIntervalSince1970: 1_717_243_200), text: "Look at these",
        attachments: [.image, .file, .image], reactionTo: nil, isEdited: true, isUnsent: false),
      MCPMessage(
        id: "m-0", chatID: MCPHarness.chatA, isFromMe: true,
        sender: MCPParticipant(address: "someone@example.com"), sentAt: nil, text: nil,
        reactionTo: "m-x"),
    ]
    let harness = MCPHarness(script)
    let reply = await harness.call("get_chat_messages", ["chat_id": .string(MCPHarness.chatA)])
    let first = try #require(reply.structured?["messages"]?[0])
    #expect(first["message_id"] == .string("m-1"))
    #expect(first["is_from_me"] == .bool(false))
    #expect(first["from"]?["address"] == .string("someone@example.com"))
    #expect(first["from"]?["name"] == .string("Sam Example"))
    #expect(first["sent_at"] == .string("2024-06-01T12:00:00.000Z"))
    #expect(first["text"] == .string("Look at these"))
    #expect(first["text_truncated"] == .bool(false))
    #expect(
      first["attachments"]
        == .array([
          .object(["kind": .string("image"), "count": .int64(2)]),
          .object(["kind": .string("file"), "count": .int64(1)]),
        ]))
    #expect(first["is_edited"] == .bool(true))

    let mine = try #require(reply.structured?["messages"]?[1])
    #expect(mine["from"] == .null, "a message from the owner names no sender")
    #expect(mine["sent_at"] == .null)
    #expect(mine["text"] == .null)
    #expect(mine["reaction_to"] == .string("m-x"))
    #expect(reply.text?.hasPrefix(MCPReadTools.framing) == true)
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.getChatMessages).isEmpty)
  }

  @Test("Text is cut at four thousand characters and says so; hidden characters are removed")
  func textIsBoundedAndCleaned() async throws {
    var script = ScriptedDataSource.Script()
    script.messages[MCPHarness.chatA] = [
      MCPMessage(id: "long", text: String(repeating: "a", count: 4_500)),
      MCPMessage(id: "hidden", text: "ok\u{E0049}\u{E0047}\u{202E}\u{200B} then"),
    ]
    let harness = MCPHarness(script)
    let reply = await harness.call("get_chat_messages", ["chat_id": .string(MCPHarness.chatA)])
    let long = try #require(reply.structured?["messages"]?[0])
    #expect(long["text"]?.stringValue?.count == 4_001)
    #expect(long["text_truncated"] == .bool(true))
    let hidden = try #require(reply.structured?["messages"]?[1])
    #expect(hidden["text"] == .string("ok then"))
    // The text block is the same data, so it is clean too.
    #expect(reply.text?.unicodeScalars.contains { $0.value == 0x202E } == false)
  }

  // MARK: - The read budget

  @Test("A token is handed no more than its budget, then refused until the hour moves on")
  func readBudget() async {
    let harness = MCPHarness(Self.script(messages: 200), readLimit: 60)
    let chat: JSONValue = .string(MCPHarness.chatA)

    let first = await harness.call("get_chat_messages", ["chat_id": chat, "limit": .int(50)])
    #expect(first.structured?["messages"]?.arrayValue?.count == 50)

    // Ten left: the page is cut to what the budget allows, and still says there is more.
    let second = await harness.call("get_chat_messages", ["chat_id": chat, "limit": .int(50)])
    #expect(second.structured?["messages"]?.arrayValue?.count == 10)
    #expect(second.structured?["next_cursor"]?.stringValue != nil)

    let third = await harness.call("get_chat_messages", ["chat_id": chat])
    #expect(third.isToolError)
    #expect(third.text?.contains("60 messages") == true)
    #expect(harness.records.value.last?.outcome == .denied)
    #expect(harness.records.value.last?.denial == .readBudget)

    // Search draws on the same budget.
    let search = await harness.call("search_messages", ["query": .string("message")])
    #expect(search.isToolError)

    // Another token has its own.
    let other = await harness.call(
      "get_chat_messages", ["chat_id": chat], caller: MCPHarness.caller(id: "client-2"))
    #expect(other.structured?["messages"]?.arrayValue?.count == 20)

    harness.clock.advance(by: 3_601.0)
    let later = await harness.call("get_chat_messages", ["chat_id": chat])
    #expect(later.structured?["messages"]?.arrayValue?.count == 20)
  }

  @Test("A short page costs what it returned, not what was asked for")
  func shortPageRefunds() async {
    let harness = MCPHarness(Self.script(messages: 3), readLimit: 100)
    _ = await harness.call(
      "get_chat_messages", ["chat_id": .string(MCPHarness.chatA), "limit": .int(50)])
    let status = await harness.call("get_server_status")
    #expect(status.structured?["read_budget"]?["remaining"]?.intValue == 97)
  }

  @Test("Listing chats does not draw on the message budget")
  func chatsAreNotCharged() async {
    var script = ScriptedDataSource.Script()
    script.chats = Self.chats(25)
    let harness = MCPHarness(script, readLimit: 5)
    #expect(
      await harness.call("list_chats", ["limit": .int(25)]).structured?["chats"]?.arrayValue?.count
        == 25)
    let status = await harness.call("get_server_status")
    #expect(status.structured?["read_budget"]?["remaining"]?.intValue == 5)
  }

  // MARK: - search_messages

  @Test("Search returns matches with their chat, clamps at twenty-five and pages")
  func search() async {
    var script = Self.script(messages: 40)
    script.messages[MCPHarness.chatB] = MCPHarness.messages(5, in: MCPHarness.chatB, text: "other")
    let harness = MCPHarness(script)

    let everywhere = await harness.call(
      "search_messages", ["query": .string("  message "), "limit": .int(100)])
    let hits = everywhere.structured?["messages"]?.arrayValue ?? []
    #expect(hits.count == 25)
    #expect(hits.allSatisfy { $0["chat_id"] == .string(MCPHarness.chatA) })
    #expect(harness.data.script.value.searches == ["message"], "the query is trimmed")
    #expect(everywhere.structured?["search_is_complete"] == .bool(true))
    #expect(everywhere.structured?["note"] == .null)
    #expect(everywhere.text?.hasPrefix(MCPReadTools.framing) == true)
    #expect(
      MCPSchemaCheck.problems(everywhere.structured, against: MCPReadTools.searchMessages).isEmpty)

    let next = await harness.call(
      "search_messages",
      [
        "query": .string("message"), "limit": .int(25),
        "cursor": everywhere.structured?["next_cursor"] ?? .null,
      ])
    #expect(next.structured?["messages"]?.arrayValue?.count == 15)
    #expect(next.structured?["next_cursor"] == .null)

    let scoped = await harness.call(
      "search_messages", ["query": .string("other"), "chat_id": .string(MCPHarness.chatB)])
    #expect(scoped.structured?["messages"]?.arrayValue?.count == 5)

    let nowhere = await harness.call(
      "search_messages", ["query": .string("other"), "chat_id": .string("iMessage;-;nobody")])
    #expect(nowhere.isToolError)
  }

  @Test("With the search index off, the result says the search is partial and why")
  func searchWithoutTheIndex() async {
    var script = Self.script(messages: 3)
    script.status = MCPServerStatus(
      serverVersion: "9.9.9", macOSVersion: "26.0", searchIndexReady: false,
      reactionsAvailable: false)
    let harness = MCPHarness(script)
    let reply = await harness.call("search_messages", ["query": .string("message")])
    #expect(!reply.isToolError)
    #expect(reply.structured?["search_is_complete"] == .bool(false))
    #expect(reply.structured?["note"]?.stringValue?.contains("search index") == true)
  }

  // MARK: - find_contact

  @Test("A contact is a name and addresses, at most ten of them")
  func findContact() async {
    var script = ScriptedDataSource.Script()
    script.contacts = (0..<14).map {
      MCPContact(name: "Sam Example \($0)", addresses: ["+12025550143", "someone@example.com"])
    }
    let harness = MCPHarness(script)
    let reply = await harness.call("find_contact", ["query": .string("Sam")])
    let contacts = reply.structured?["contacts"]?.arrayValue ?? []
    #expect(contacts.count == 10)
    #expect(contacts.first?.objectKeys == ["name", "addresses"])
    #expect(contacts.first?["addresses"]?.arrayValue?.count == 2)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.findContact).isEmpty)
  }

  @Test("With the Contacts integration off, the lookup says so")
  func contactsOff() async {
    var script = ScriptedDataSource.Script()
    script.contactsDisabled = true
    let harness = MCPHarness(script)
    let reply = await harness.call("find_contact", ["query": .string("Sam")])
    #expect(reply.isToolError)
    #expect(reply.text?.contains("Contacts integration is switched off") == true)
  }

  @Test("An unreadable message database is a refusal, not an empty list")
  func databaseUnavailable() async {
    var script = ScriptedDataSource.Script()
    script.unavailable = true
    let harness = MCPHarness(script)
    let reply = await harness.call("list_chats")
    #expect(reply.isToolError)
    #expect(reply.text?.contains("cannot read the Messages database") == true)
  }
}
