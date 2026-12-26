//  AnswerEventTests
//  `reaction.added`, `poll.voted` and `message.failed`: a person's answer without words, and
//  a message that did not go out.
//
//  A thumbs up is a yes, so the failure worth most is an assistant hearing its own, or one
//  that was taken back, and acting on it.

import BBCore
import BBLicenseModel
import BBMCP
import Foundation
import Testing

@Suite("MCP answer events")
struct AnswerEventTests {

  private static let chat = MCPHarness.chatA

  private static func harness(
    subscription: SubscriptionGate = .unenforced
  ) -> MCPHarness {
    var script = ScriptedDataSource.Script()
    script.rows = [chat: 1, MCPHarness.chatB: 2]
    var target = ScriptedSendTarget.Script()
    target.chats = [chat: 1]
    target.messages = [1: ["question", "poll"]]
    target.privateAPIConnected = true
    target.pollsAvailable = true
    return MCPHarness(
      script, sending: SendSettings(allowSending: true), target: target,
      subscription: subscription)
  }

  private static func message(
    _ id: String, _ text: String?, fromMe: Bool, own: Bool = false
  ) -> MCPMessage {
    MCPMessage(
      id: id, chatID: chat, isFromMe: fromMe, isInOwnChat: own,
      sender: fromMe ? nil : MCPParticipant(address: "someone@example.com", name: nil),
      sentAt: Date(timeIntervalSince1970: 1_700_000_000), text: text)
  }

  private static func react(
    _ harness: MCPHarness, _ id: String, _ name: String = "like", emoji: String = "\u{1F44D}",
    to target: MCPMessage? = message("question", "Publish it?", fromMe: true),
    fromMe: Bool = false, withSelf: Bool = false, after seconds: TimeInterval = 0
  ) async {
    harness.data.script.withLock {
      $0.reactions.append(
        MCPReactionEvent(
          event: MCPRecentMessage(
            message: message(id, "Liked", fromMe: fromMe, own: withSelf), chat: MCPChat(id: chat)),
          name: name, emoji: emoji, target: target))
    }
    await harness.events.record(
      MCPArrival(
        kind: .reactionAdded, messageID: id, chatRow: 1, isFromMe: fromMe, isWithSelf: withSelf,
        text: name == "emoji" ? emoji : name, hasAttachments: false,
        sentAt: harness.clock.now.addingTimeInterval(seconds)))
  }

  private static func poll(
    _ harness: MCPHarness, _ event: String, _ cursor: String?,
    _ arguments: [String: JSONValue] = [:]
  ) async -> MCPReply {
    await harness.modern(
      "events/poll",
      params: [
        "name": .string(event), "arguments": .object(arguments),
        "cursor": cursor.map { .string($0) } ?? .null,
      ])
  }

  private static func ids(_ reply: MCPReply) -> [String] {
    reply.result?["events"]?.arrayValue?.compactMap { $0["eventId"]?.stringValue } ?? []
  }

  private static func start(_ harness: MCPHarness, _ event: String) async throws -> String {
    try #require(await poll(harness, event, nil).result?["cursor"]?.stringValue)
  }

  // MARK: - Reactions

  @Test("A reaction carries who, which and the message it is on, and is no message")
  func reaction() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "reaction.added")
    await Self.react(harness, "yes")
    let reply = await Self.poll(harness, "reaction.added", start)
    #expect(Self.ids(reply) == ["yes"])
    let data = try #require(reply.result?["events"]?[0]?["data"])
    #expect(data["reaction"] == .string("like"))
    #expect(data["emoji"] == .string("\u{1F44D}"))
    #expect(data["author"] == .string("someone_else"))
    #expect(data["from"]?["address"] == .string("someone@example.com"))
    #expect(data["message"]?["message_id"] == .string("question"))
    #expect(data["message"]?["text"] == .string("Publish it?"))
    #expect(data["text"] == nil && data["untrusted_text"] == nil)
    #expect(Self.ids(await Self.poll(harness, "message.received", start)).isEmpty)
    let listed = await harness.modern("events/list")
    let schema = try #require(
      listed.result?["events"]?.arrayValue?.first { $0["name"] == .string("reaction.added") }?[
        "payloadSchema"])
    #expect(MCPSchemaCheck.problems(data, schema: schema, at: "reaction").isEmpty)
  }

  @Test("A reaction to somebody else's message is reported only when asked for")
  func onlyOnOwnMessages() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "reaction.added")
    await Self.react(harness, "theirs", to: Self.message("m", "lunch?", fromMe: false))
    await Self.react(harness, "gone", to: nil)
    #expect(Self.ids(await Self.poll(harness, "reaction.added", start)).isEmpty)
    let all = await Self.poll(harness, "reaction.added", start, ["any_message": .bool(true)])
    #expect(Self.ids(all) == ["theirs", "gone"])
    let elsewhere = await Self.poll(
      harness, "message.received", start, ["any_message": .bool(true)])
    #expect(elsewhere.errorCode == -32602)
  }

  @Test("A reaction taken back before the poll is never handed over")
  func takenBack() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "reaction.added")
    await Self.react(harness, "yes")
    harness.data.script.withLock { $0.reactions = [] }
    #expect(Self.ids(await Self.poll(harness, "reaction.added", start)).isEmpty)
  }

  @Test("An assistant's own reaction is not a yes, in either copy, and the person's after it is")
  func ownReaction() async throws {
    for (arguments, name, emoji) in [
      (["reaction": .string("like")], "like", "\u{1F44D}"),
      (["emoji": .string("\u{1F680}")], "emoji", "\u{1F680}"),
    ] as [([String: JSONValue], String, String)] {
      let harness = Self.harness()
      let start = try await Self.start(harness, "reaction.added")
      let sent = await harness.call(
        "react_to_message",
        arguments.merging(
          ["chat_id": .string(Self.chat), "message_id": .string("question")],
          uniquingKeysWith: { first, _ in first }),
        caller: MCPHarness.caller([.read, .send]))
      #expect(!sent.isToolError)
      // The second copy is on the other copy of the message, so its target is another id.
      await Self.react(harness, "sent", name, emoji: emoji, fromMe: true, withSelf: true, after: 1)
      await Self.react(
        harness, "received", name, emoji: emoji,
        to: Self.message("copy", "Publish it?", fromMe: false, own: true), withSelf: true,
        after: 9)
      #expect(
        Self.ids(await Self.poll(harness, "reaction.added", start)).isEmpty,
        "the assistant approved its own request")
      await Self.react(
        harness, "person", name, emoji: emoji, fromMe: true, withSelf: true, after: 60)
      #expect(Self.ids(await Self.poll(harness, "reaction.added", start)) == ["person"])
    }
  }

  @Test("The owner's one reaction in their own chat is one event, whichever copy comes first")
  func selfCopies() async throws {
    for sentFirst in [true, false] {
      let harness = Self.harness()
      let start = try await Self.start(harness, "reaction.added")
      await Self.react(harness, "first", fromMe: sentFirst, withSelf: true)
      await Self.react(harness, "second", fromMe: !sentFirst, withSelf: true, after: 5)
      #expect(Self.ids(await Self.poll(harness, "reaction.added", start)) == ["first"])
    }
  }

  // MARK: - Votes

  private static func vote(
    _ harness: MCPHarness, _ id: String, _ optionIDs: [String], fromMe: Bool = false
  ) async {
    let poll = MCPPoll(
      id: "poll", title: "Which color?",
      options: [
        .init(
          id: "a", text: "Blue", voters: [MCPParticipant(address: "someone@example.com", name: nil)]
        ),
        .init(id: "b", text: "Green"),
      ])
    harness.data.script.withLock {
      $0.votes.append(
        MCPVoteEvent(
          event: MCPRecentMessage(
            message: message(id, nil, fromMe: fromMe), chat: MCPChat(id: chat)),
          poll: poll, optionIDs: optionIDs))
    }
    await harness.events.record(
      MCPArrival(
        kind: .pollVoted, messageID: id, chatRow: 1, isFromMe: fromMe, isWithSelf: false,
        text: MCPPollTools.arrivalText, hasAttachments: false, sentAt: harness.clock.now))
  }

  @Test("A vote carries the choice and the poll, and one taken back carries no choice")
  func votes() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "poll.voted")
    await Self.vote(harness, "v1", ["a"])
    await Self.vote(harness, "v2", [])
    let reply = await Self.poll(harness, "poll.voted", start)
    #expect(Self.ids(reply) == ["v1", "v2"])
    let events = try #require(reply.result?["events"]?.arrayValue)
    #expect(
      events[0]["data"]?["chosen"]
        == .array([.object(["option_id": .string("a"), "text": .string("Blue")])]))
    #expect(events[0]["data"]?["poll"]?["poll_id"] == .string("poll"))
    #expect(events[1]["data"]?["chosen"] == .array([]))
    let listed = await harness.modern("events/list")
    let schema = try #require(
      listed.result?["events"]?.arrayValue?.first { $0["name"] == .string("poll.voted") }?[
        "payloadSchema"])
    #expect(
      MCPSchemaCheck.problems(try #require(events[0]["data"]), schema: schema, at: "vote").isEmpty)
  }

  @Test("An assistant's own vote is not an answer")
  func ownVote() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "poll.voted")
    let sent = await harness.call(
      "vote_in_poll",
      [
        "chat_id": .string(Self.chat), "message_id": .string("poll"),
        "option_ids": .array([.string("a")]),
      ], caller: MCPHarness.caller([.read, .send]))
    #expect(!sent.isToolError)
    await Self.vote(harness, "mine", ["a"], fromMe: true)
    let all: [String: JSONValue] = ["include_from_me": .bool(true)]
    #expect(Self.ids(await Self.poll(harness, "poll.voted", start, all)).isEmpty)
    await Self.vote(harness, "theirs", ["a"])
    #expect(Self.ids(await Self.poll(harness, "poll.voted", start, all)) == ["theirs"])
  }

  @Test("Votes need the plan polls need, and the refusal says so; the rest do not")
  func paid() async {
    let harness = Self.harness(subscription: SubscriptionGate { LicenseStatus.none })
    let refused = await Self.poll(harness, "poll.voted", nil)
    #expect(refused.errorCode == -32024)
    #expect(refused.error?["message"]?.stringValue?.contains("subscription") == true)
    #expect(harness.records.value.last?.denial == MCPToolFailure.Denial.subscriptionRequired)
    for event in ["message.received", "reaction.added", "message.failed"] {
      #expect(await Self.poll(harness, event, nil).error == nil)
    }
  }

  // MARK: - A message that did not go out

  @Test("A failed message is reported once, an assistant's own included, and nobody else's")
  func failures() async throws {
    let harness = Self.harness()
    let start = try await Self.start(harness, "message.failed")
    _ = await harness.call(
      "send_message", ["chat_id": .string(Self.chat), "text": .string("Done")],
      caller: MCPHarness.caller([.read, .send]))
    harness.data.script.withLock {
      $0.messages = [Self.chat: [Self.message("sent", "Done", fromMe: true)]]
    }
    func arrival(_ id: String, _ kind: MCPEventKind, fromMe: Bool) -> MCPArrival {
      MCPArrival(
        kind: kind, messageID: id, chatRow: 1, isFromMe: fromMe, isWithSelf: false, text: "Done",
        hasAttachments: false, sentAt: harness.clock.now)
    }
    await harness.events.record(arrival("sent", .messageReceived, fromMe: true))
    for _ in 0..<2 {
      await harness.events.recordFailure(arrival("sent", .messageReceived, fromMe: true))
    }
    await harness.events.recordFailure(arrival("reaction", .reactionAdded, fromMe: true))
    await harness.events.recordFailure(arrival("theirs", .messageReceived, fromMe: false))
    #expect(Self.ids(await Self.poll(harness, "message.failed", start)) == ["sent"])
    #expect(Self.ids(await Self.poll(harness, "message.received", start)).isEmpty)
  }
}
