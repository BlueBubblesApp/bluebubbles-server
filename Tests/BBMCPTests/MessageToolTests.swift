//  MessageToolTests
//  What a text can carry besides its words, changing a message already sent, polls, and the
//  messages waiting to be sent later.
//
//  The sending rules themselves are `SendPolicyTests`'. What is asserted here is each tool's
//  own: whose message it may change and for how long, what it needs from the server's Mac,
//  and that what takes a send back is not held up by the limit on sends.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBInterfaces
import BBPrivateAPIContract
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP message, poll and scheduled-message tools")
struct MessageToolTests {

  private static let sender = MCPHarness.caller([.read, .send])

  /// Chat A holds the owner's message `mine`, sent now, and someone else's `message-a`.
  private static func harness(
    _ settings: SendSettings = SendSettings(), data: ScriptedDataSource.Script = .init(),
    change: (inout ScriptedSendTarget.Script) -> Void = { _ in }
  ) -> MCPHarness {
    var script = ScriptedSendTarget.Script(
      chats: [MCPHarness.chatA: 1, MCPHarness.chatB: 2],
      messages: [1: ["message-a", "mine", "gone"], 2: ["message-b"]])
    script.details = [
      "mine": MCPTargetMessage(isFromMe: true, sentAt: ManualClock().now),
      "gone": MCPTargetMessage(isFromMe: true, isUnsent: true, sentAt: ManualClock().now),
    ]
    change(&script)
    return MCPHarness(data, sending: settings, target: script)
  }

  private static func call(
    _ harness: MCPHarness, _ tool: String, _ arguments: [String: JSONValue],
    caller: MCPCaller = MessageToolTests.sender
  ) async -> MCPReply {
    let base: [String: JSONValue] = ["chat_id": .string(MCPHarness.chatA)]
    return await harness.call(tool, base.merging(arguments) { $1 }, caller: caller)
  }

  // MARK: - send_message

  @Test("A text can be a reply with an effect and styled words")
  func richText() async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "send_message",
      [
        "text": .string("BB test bold"), "reply_to_message_id": .string("message-a"),
        "effect": .string("slam"), "link_preview": .bool(true),
        "formatting": .array([
          .object([
            "words": .string("bold"), "styles": .array([.string("bold")]),
            "animation": .string("shake"),
          ])
        ]),
      ])
    #expect(!reply.isToolError)
    var expected = MCPOutgoingText(text: "BB test bold")
    expected.replyTo = "message-a"
    expected.effect = .slam
    expected.showsLinkPreview = true
    expected.formatting = [PhraseFormatting(phrase: "bold", styles: ["bold"], effect: "shake")]
    #expect(harness.target.sent.map(\.extras) == [expected])
  }

  @Test(
    "An extra that cannot be honored refuses the send, and never sends it plain",
    arguments: [
      ["effect": .string("wobble")],
      ["reply_to_message_id": .string("message-b")],
      [
        "formatting": .array([
          .object(["words": .string("absent"), "styles": .array([.string("bold")])])
        ])
      ],
      ["formatting": .array([.object(["words": .string("BB")])])],
      [
        "formatting": .array([
          .object(["words": .string("BB"), "styles": .array([.string("loud")])])
        ])
      ],
      ["formatting": .array([.object(["words": .string("BB"), "style": .string("bold")])])],
      ["formatting": .array([.string("BB")])],
    ] as [[String: JSONValue]])
  func refusedExtras(_ extra: [String: JSONValue]) async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "send_message", ["text": .string("BB test")].merging(extra) { $1 })
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
  }

  @Test("Without the Private API plain text still goes, and anything more is refused")
  func plainWithoutTheHelper() async {
    let harness = Self.harness { $0.privateAPIConnected = false }
    let fancy = await Self.call(
      harness, "send_message", ["text": .string("BB test"), "effect": .string("loud")])
    #expect(fancy.isToolError)
    #expect(harness.target.sent.isEmpty)
    let plain = await Self.call(harness, "send_message", ["text": .string("BB test")])
    #expect(!plain.isToolError)
  }

  @Test("Words are styled everywhere they appear, counted in UTF-16 units")
  func phraseRanges() throws {
    let ranges = try PhraseFormatting.ranges(
      for: [PhraseFormatting(phrase: "yes", styles: ["bold"])], in: "🎉 yes and yes")
    #expect(ranges.map(\.start) == [3, 11])
    #expect(ranges.map(\.length) == [3, 3])
  }

  // MARK: - Editing and unsending

  @Test("The owner's own recent message can be edited")
  func edits() async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "edit_message", ["message_id": .string("mine"), "text": .string("BB test 2")])
    #expect(!reply.isToolError)
    #expect(
      harness.target.sent == [.init(chatID: "edit", content: "BB test 2", messageID: "mine")])
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPMessageTools.editMessage).isEmpty)
  }

  @Test("An edit styles the words it names")
  func editsWithFormatting() async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "edit_message",
      [
        "message_id": .string("mine"), "text": .string("BB test bold"),
        "formatting": .array([
          .object(["words": .string("bold"), "styles": .array([.string("bold")])])
        ]),
      ])
    #expect(!reply.isToolError)
    var expected = MCPOutgoingText(text: "BB test bold")
    expected.formatting = [PhraseFormatting(phrase: "bold", styles: ["bold"])]
    #expect(harness.target.sent.map(\.extras) == [expected])
  }

  @Test("An edit whose formatting names words it does not have is refused, never sent plain")
  func refusesUnplaceableFormatting() async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "edit_message",
      [
        "message_id": .string("mine"), "text": .string("BB test"),
        "formatting": .array([
          .object(["words": .string("absent"), "styles": .array([.string("bold")])])
        ]),
      ])
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
  }

  @Test(
    "Someone else's message, an unsent one, and one in another chat are left alone",
    arguments: ["edit_message", "unsend_message"], ["message-a", "gone", "message-b", "none"])
  func notChangeable(_ tool: String, _ message: String) async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, tool,
      tool == "edit_message"
        ? ["message_id": .string(message), "text": .string("BB test")]
        : ["message_id": .string(message)])
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
  }

  @Test("Each change stops at Messages' own time limit")
  func windows() async {
    let harness = Self.harness()
    harness.clock.advance(by: .seconds(MCPMessageTools.unsendWindow + 1))
    #expect(
      (await Self.call(harness, "unsend_message", ["message_id": .string("mine")])).isToolError)
    let edit: [String: JSONValue] = ["message_id": .string("mine"), "text": .string("BB test")]
    #expect(!(await Self.call(harness, "edit_message", edit)).isToolError)
    harness.clock.advance(by: .seconds(MCPMessageTools.editWindow))
    #expect((await Self.call(harness, "edit_message", edit)).isToolError)
    #expect(harness.target.sent.count == 1)
  }

  @Test("Taking a message back is not held up by the send just before it")
  func unsendIsNotMetered() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 1))
    #expect(!(await Self.call(harness, "send_message", ["text": .string("BB test")])).isToolError)
    #expect(
      !(await Self.call(harness, "unsend_message", ["message_id": .string("mine")])).isToolError)
    #expect(harness.sending.value.notices.map(\.tool) == ["send_message", "unsend_message"])

    // The switch and the allowlist still hold.
    let off = Self.harness(SendSettings(allowSending: false))
    #expect((await Self.call(off, "unsend_message", ["message_id": .string("mine")])).isToolError)
    var settings = SendSettings()
    settings.allowlists["client-1"] = [MCPHarness.chatB]
    let confined = Self.harness(settings)
    #expect(
      (await Self.call(confined, "unsend_message", ["message_id": .string("mine")])).isToolError)
  }

  // MARK: - Polls

  private static let options: JSONValue = .array([.string("Noon"), .string("One")])

  @Test("A poll is sent with its question and choices")
  func createsPoll() async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "create_poll", ["title": .string("BB test"), "options": Self.options])
    #expect(!reply.isToolError)
    #expect(harness.target.sent == [.init(chatID: MCPHarness.chatA, content: "BB test|Noon|One")])
  }

  @Test(
    "A poll needs two choices, each with something to read",
    arguments: [
      .array([.string("Noon")]), .array([.string("Noon"), .string(" ")]),
      .array([.string("Noon"), .int(1)]), .array([.string("Noon"), .string("\u{200B}")]),
      .string("Noon"),
    ] as [JSONValue])
  func refusedPolls(_ options: JSONValue) async {
    let harness = Self.harness()
    let reply = await Self.call(
      harness, "create_poll", ["title": .string("BB test"), "options": options])
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
  }

  @Test("A vote is the whole selection, and an empty one takes it back")
  func votes() async {
    let harness = Self.harness()
    let poll: [String: JSONValue] = ["message_id": .string("message-a")]
    _ = await Self.call(
      harness, "vote_in_poll",
      poll.merging(["option_ids": .array([.string("1"), .string("2")])]) { $1 })
    harness.clock.advance(by: .seconds(10))
    _ = await Self.call(harness, "vote_in_poll", poll.merging(["option_ids": .array([])]) { $1 })
    #expect(harness.target.sent.map(\.content) == ["1|2", ""])
    // Left out is not the same as empty: nothing may be taken back by accident.
    harness.clock.advance(by: .seconds(10))
    #expect((await Self.call(harness, "vote_in_poll", poll)).isToolError)
  }

  @Test("Poll tools are listed only on a Mac that has polls")
  func pollListing() async {
    let harness = Self.harness { $0.pollsAvailable = false }
    let listing = await harness.legacy("tools/list", caller: Self.sender)
    let names = listing.result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    #expect(names.contains("edit_message"))
    #expect(!names.contains("create_poll"))
    #expect(
      (await Self.call(
        harness, "create_poll", ["title": .string("BB test"), "options": Self.options])).isToolError
    )
  }

  @Test("Reading a poll names who chose what, and spends one message of the read budget")
  func readsPoll() async {
    var data = ScriptedDataSource.Script()
    data.rows = [MCPHarness.chatA: 1]
    data.polls["message-a"] = (
      MCPHarness.chatA,
      MCPPoll(
        id: "message-a", title: "Lunch?",
        options: [
          .init(id: "1", text: "Noon", voters: [.init(address: "someone@example.com", name: "Sam")])
        ])
    )
    let harness = MCPHarness(data, readLimit: 1)
    let ask: [String: JSONValue] = ["message_id": .string("message-a")]
    let reply = await Self.call(harness, "get_poll", ask)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPPollTools.getPoll).isEmpty)
    let option = reply.structured?["options"]?[0]
    #expect(option?["voters"]?[0]?["name"] == .string("Sam"))
    #expect((await Self.call(harness, "get_poll", ask)).isToolError)
  }

  // MARK: - Scheduled messages

  /// A Send Later message is known by its GUID, which is longer than a row number.
  private static let held = "11111111-0000-0000-0000-000000000007"

  @Test("Waiting messages are listed, and one is canceled only through its own chat")
  func scheduled() async {
    var data = ScriptedDataSource.Script()
    data.scheduled = [
      MCPScheduledMessage(
        id: "7", chatID: MCPHarness.chatA, text: "BB test", dueAt: ManualClock().now),
      MCPScheduledMessage(
        id: Self.held, chatID: MCPHarness.chatA, text: "BB test", dueAt: ManualClock().now,
        scheduler: .sendLater),
    ]
    let harness = Self.harness(SendSettings(sendsPerHour: 1), data: data) {
      $0.scheduled = ["7": 1, Self.held: 1]
    }
    let list = await harness.call("list_scheduled_messages", caller: Self.sender)
    #expect(
      MCPSchemaCheck.problems(list.structured, against: MCPScheduledTools.listScheduledMessages)
        .isEmpty)
    #expect(
      list.structured?["scheduled_messages"]?.arrayValue?.map { $0["scheduled_with"] }
        == [.string("bluebubbles"), .string("send_later")])
    #expect(list.structured?["includes_send_later"] == .bool(true))
    let id: [String: JSONValue] = ["scheduled_message_id": .string("7")]
    #expect(
      (await Self.call(
        harness, "cancel_scheduled_message",
        id.merging(["chat_id": .string(MCPHarness.chatB)]) { $1 })).isToolError)
    #expect(harness.target.sent.isEmpty)
    let canceled = await Self.call(harness, "cancel_scheduled_message", id)
    #expect(canceled.structured?["canceled"] == .bool(true))
    let other = await Self.call(
      harness, "cancel_scheduled_message", ["scheduled_message_id": .string(Self.held)])
    #expect(other.structured?["canceled"] == .bool(true))
    #expect(harness.target.sent.map(\.content) == ["7", Self.held])
  }
}
