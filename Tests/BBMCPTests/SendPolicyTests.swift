//  SendPolicyTests
//  What an assistant may send, when, and what is recorded each time it may not.
//
//  Sending is the one thing here that reaches other people, so each rule is asserted from
//  the outside, through `tools/call`: the refusal the caller reads, the record of it (which
//  rule, which token, never the chat or the text), and that the target was asked to send
//  nothing. The target is scripted, so no test here reaches Messages; the rate limit and the
//  repeat window run on a clock the test moves.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBInterfaces
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP sending rules")
struct SendPolicyTests {

  private static let sender = MCPHarness.caller([.read, .send])
  private static let text = "BB test body"

  private static func harness(
    _ settings: SendSettings = SendSettings(),
    target: ScriptedSendTarget.Script? = nil
  ) -> MCPHarness {
    guard let target else { return MCPHarness(sending: settings) }
    return MCPHarness(sending: settings, target: target)
  }

  private static func send(
    _ harness: MCPHarness, to chat: String = MCPHarness.chatA, text: String = SendPolicyTests.text,
    requestID: String? = nil, caller: MCPCaller = SendPolicyTests.sender
  ) async -> MCPReply {
    var arguments: [String: JSONValue] = ["chat_id": .string(chat), "text": .string(text)]
    if let requestID { arguments["client_request_id"] = .string(requestID) }
    return await harness.call("send_message", arguments, caller: caller)
  }

  /// Asserts one refusal: a tool error, nothing sent, and exactly one record naming `reason`.
  private static func expectRefused(
    _ reply: MCPReply, _ harness: MCPHarness, _ reason: MCPToolFailure.Denial,
    tool: String = "send_message", client: String = "client-1",
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(reply.isToolError, sourceLocation: sourceLocation)
    #expect(reply.structured == nil, sourceLocation: sourceLocation)
    #expect(
      harness.target.sent.isEmpty, "a refused send reached the target",
      sourceLocation: sourceLocation)
    #expect(
      harness.sending.value.refusals
        == [MCPSendRefusal(tool: tool, clientID: client, reason: reason)],
      sourceLocation: sourceLocation)
    #expect(harness.sending.value.notices.isEmpty, sourceLocation: sourceLocation)
    // The tool-call record says the same thing, as a denial.
    #expect(harness.records.value.last?.outcome == .denied, sourceLocation: sourceLocation)
    #expect(harness.records.value.last?.denial == reason, sourceLocation: sourceLocation)
  }

  // MARK: - A send that is allowed

  @Test("With the switch on and the grant held, a send reaches the target and is announced")
  func sends() async {
    let harness = Self.harness()
    let reply = await Self.send(harness)
    #expect(!reply.isToolError)
    #expect(harness.target.sent == [.init(chatID: MCPHarness.chatA, content: Self.text)])
    #expect(reply.structured?["message_id"] == .string("sent-1"))
    #expect(reply.structured?["chat_id"] == .string(MCPHarness.chatA))
    #expect(reply.structured?["duplicate"] == .bool(false))
    #expect(reply.structured?["sent_at"]?.stringValue != nil)
    #expect(reply.structured?["error_code"] == .null)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.sendMessage).isEmpty)
    #expect(harness.sending.value.refusals.isEmpty)
    #expect(
      harness.sending.value.notices
        == [MCPSendNotice(tool: "send_message", clientID: "client-1", chatName: "Chat 1")])
    #expect(harness.records.value.last?.outcome == .success)
  }

  /// Messages writes the row of a message it could not deliver as it writes any other, so a
  /// message id and a time alone would read as a send that went.
  @Test("A send Messages did not deliver says so first, and is still announced")
  func notDelivered() async {
    var script = ScriptedSendTarget.Script(chats: [MCPHarness.chatA: 1])
    script.errorCode = 22
    let harness = Self.harness(target: script)
    let reply = await Self.send(harness)
    #expect(reply.structured?["error_code"] == .int(22))
    #expect(reply.text?.hasPrefix(MCPSendTools.notDelivered(22)) == true)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.sendMessage).isEmpty)
    // It reached Messages, so the person hears of it as of any send.
    #expect(harness.sending.value.notices.count == 1)
  }

  @Test("The sending tools say they change things and reach people outside the server")
  func annotations() {
    for tool in [
      MCPSendTools.sendMessage, MCPSendTools.sendAttachment, MCPSendTools.scheduleMessage,
      MCPSendTools.reactToMessage,
    ] {
      #expect(tool.grant == .send)
      #expect(tool.annotations == .send)
      #expect(!tool.annotations.readOnly)
      #expect(!tool.annotations.idempotent)
      #expect(tool.annotations.openWorld)
    }
  }

  // MARK: - The switch, then the grant

  @Test("With Allow Sending off, no token sends, and the switch is the rule that refuses")
  func switchOff() async {
    for caller in [Self.sender, MCPHarness.caller([.read])] {
      let harness = Self.harness(SendSettings(allowSending: false))
      Self.expectRefused(
        await Self.send(harness, caller: caller), harness, .sendingDisabled)
    }
  }

  @Test("An endpoint handed no send gate refuses every send as switched off")
  func noGate() async {
    let harness = MCPHarness()
    let reply = await Self.send(harness)
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
    #expect(harness.records.value.last?.denial == .sendingDisabled)
  }

  @Test("The switch is read on each call, so turning it off stops the next send")
  func switchIsLive() async {
    let harness = Self.harness()
    #expect(!(await Self.send(harness)).isToolError)
    harness.sending.withLock { $0.allowSending = false }
    harness.clock.advance(by: 10)
    #expect((await Self.send(harness)).isToolError)
    #expect(harness.target.sent.count == 1)
    #expect(harness.sending.value.refusals.map(\.reason) == [.sendingDisabled])
  }

  @Test("A token without the send grant is refused, and the refusal names the grant")
  func grantMissing() async {
    let harness = Self.harness()
    let reply = await Self.send(harness, caller: MCPHarness.caller([.read, .contacts]))
    Self.expectRefused(reply, harness, .grantMissing)
    #expect(reply.text?.contains(MCPGrant.send.label) == true)
  }

  // MARK: - Where the request came from, and the allowlist

  /// The matrix of decision 2: remote or not, and no allowlist, one naming the chat, one
  /// naming another chat, or an empty one.
  @Test(
    "A remote caller sends only to its allowlist; a local one honors an allowlist it has",
    arguments: [
      (false, nil, nil),
      (false, [MCPHarness.chatA], nil),
      (false, [MCPHarness.chatB], MCPToolFailure.Denial.chatNotAllowed),
      (false, [], MCPToolFailure.Denial.chatNotAllowed),
      (true, nil, MCPToolFailure.Denial.allowlistRequired),
      (true, [MCPHarness.chatA], nil),
      (true, [MCPHarness.chatB], MCPToolFailure.Denial.chatNotAllowed),
      (true, [], MCPToolFailure.Denial.chatNotAllowed),
    ] as [(Bool, [String]?, MCPToolFailure.Denial?)])
  func reachAndAllowlist(
    isRemote: Bool, allowlist: [String]?, refusal: MCPToolFailure.Denial?
  ) async {
    var settings = SendSettings()
    if let allowlist { settings.allowlists["client-1"] = allowlist }
    let harness = Self.harness(settings)
    let reply = await Self.send(
      harness, caller: MCPHarness.caller([.read, .send], isRemote: isRemote))
    if let refusal {
      Self.expectRefused(reply, harness, refusal)
    } else {
      #expect(!reply.isToolError)
      #expect(harness.target.sent.count == 1)
    }
  }

  @Test("An allowlist entry spelled differently admits the chat it resolves to, by its row")
  func allowlistMatchesByRow() async {
    let other = "any;-;someone@example.com"
    var settings = SendSettings()
    settings.allowlists["client-1"] = ["any;-;nobody@example.com", other]
    let harness = Self.harness(
      settings, target: .init(chats: [MCPHarness.chatA: 1, other: 1, MCPHarness.chatB: 2]))
    #expect(!(await Self.send(harness)).isToolError)
    // The requested identifier is what is sent to, not the allowlist's spelling of it.
    #expect(harness.target.sent.map(\.chatID) == [MCPHarness.chatA])
    harness.clock.advance(by: 10)
    #expect((await Self.send(harness, to: MCPHarness.chatB)).isToolError)
    #expect(harness.sending.value.refusals.map(\.reason) == [.chatNotAllowed])
  }

  @Test("A token with an allowlist cannot learn which other chats exist")
  func allowlistHidesExistence() async {
    var settings = SendSettings()
    settings.allowlists["client-1"] = [MCPHarness.chatA]
    let harness = Self.harness(settings)
    let missing = await Self.send(harness, to: "iMessage;-;nobody@example.com")
    let present = await Self.send(harness, to: MCPHarness.chatB)
    #expect(missing.text == present.text)
    #expect(harness.sending.value.refusals.map(\.reason) == [.chatNotAllowed, .chatNotAllowed])
  }

  // MARK: - Existing chats only

  @Test("A chat_id that names no chat is refused, and creates none")
  func unknownChat() async {
    let harness = Self.harness()
    Self.expectRefused(
      await Self.send(harness, to: "iMessage;-;nobody@example.com"), harness, .unknownChat)
  }

  @Test("No tool under the send grant takes an address, a path or a subject")
  func noWiderArguments() async {
    let allowed: [String: Set<String>] = [
      "send_message": [
        "chat_id", "text", "client_request_id", "reply_to_message_id", "effect", "formatting",
        "link_preview",
      ],
      "send_attachment": ["chat_id", "file_name", "client_request_id"],
      "schedule_message": [
        "chat_id", "text", "send_at", "client_request_id", "repeat", "repeat_every",
        "repeat_until",
      ],
      "react_to_message": [
        "chat_id", "message_id", "reaction", "emoji", "remove", "client_request_id",
      ],
      "edit_message": ["chat_id", "message_id", "text", "formatting", "client_request_id"],
      "unsend_message": ["chat_id", "message_id"],
      "create_poll": ["chat_id", "title", "options", "client_request_id"],
      "vote_in_poll": ["chat_id", "message_id", "option_ids", "client_request_id"],
      "add_poll_option": ["chat_id", "message_id", "text", "client_request_id"],
      "cancel_scheduled_message": ["chat_id", "scheduled_message_id"],
    ]
    for tool in MCPToolRegistry.standard.tools where tool.grant == .send {
      #expect(
        Set(tool.inputSchema["properties"]?.objectKeys ?? []) == allowed[tool.name],
        "\(tool.name)")
      // Every one names its chat, which is what the allowlist is judged on.
      #expect(
        tool.inputSchema["required"]?.arrayValue?.contains(.string("chat_id")) == true,
        "\(tool.name)")
    }
    let harness = Self.harness()
    let reply = await harness.call(
      "send_message",
      [
        "chat_id": .string(MCPHarness.chatA), "text": .string(Self.text),
        "address": .string("someone@example.com"),
      ], caller: Self.sender)
    #expect(reply.isToolError)
    #expect(harness.target.sent.isEmpty)
  }

  // MARK: - Content bounds

  /// Tag characters spell "HI" invisibly; the zero-width space and the override draw nothing.
  static let hidden = "\u{E0048}\u{E0049}\u{200B}\u{202E}"

  @Test("What is sent is only what a reader can see; text that is only hidden is refused")
  func hiddenCharactersAreNotSent() async {
    let harness = Self.harness()
    #expect(!(await Self.send(harness, text: "BB \(Self.hidden)test")).isToolError)
    #expect(harness.target.sent.map(\.content) == ["BB test"])

    let refused = Self.harness()
    Self.expectRefused(
      await Self.send(refused, text: Self.hidden + " " + Self.hidden), refused, .contentRefused)
  }

  @Test("Text is one to 2,000 characters; outside that nothing is sent")
  func contentBounds() async {
    for text in ["", "   ", String(repeating: "a", count: MCPSendTools.textLimit + 1)] {
      let harness = Self.harness()
      Self.expectRefused(await Self.send(harness, text: text), harness, .contentRefused)
    }
    let harness = Self.harness()
    let longest = String(repeating: "a", count: MCPSendTools.textLimit)
    #expect(!(await Self.send(harness, text: longest)).isToolError)
    #expect(harness.target.sent.first?.content.count == MCPSendTools.textLimit)
  }

  @Test("A refused send draws on no budget")
  func refusalsAreFree() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 1))
    _ = await Self.send(harness, text: "")
    _ = await Self.send(harness, to: "iMessage;-;nobody@example.com")
    #expect(!(await Self.send(harness)).isToolError)
  }

  // MARK: - The rate limit

  @Test("Two sends by one token are at least three seconds apart")
  func gap() async {
    let harness = Self.harness()
    #expect(!(await Self.send(harness)).isToolError)
    harness.clock.advance(by: 2.9)
    let early = await Self.send(harness)
    #expect(early.isToolError)
    #expect(harness.sending.value.refusals.map(\.reason) == [.rateLimited])
    #expect(harness.target.sent.count == 1)
    harness.clock.advance(by: 0.1)
    #expect(!(await Self.send(harness)).isToolError)
    #expect(harness.target.sent.count == 2)
  }

  @Test("A token sends its hourly number and no more, until the hour has passed")
  func hourlyLimit() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 3))
    for _ in 0..<3 {
      #expect(!(await Self.send(harness)).isToolError)
      harness.clock.advance(by: 60)
    }
    let over = await Self.send(harness)
    #expect(over.isToolError)
    #expect(over.text?.contains("3 sends") == true)
    #expect(harness.sending.value.refusals.last?.reason == .rateLimited)
    #expect(harness.target.sent.count == 3)

    // Another token has its own hour.
    let other = MCPHarness.caller([.read, .send], id: "client-2")
    #expect(!(await Self.send(harness, caller: other)).isToolError)

    // The first send leaves the window an hour after it was made.
    harness.clock.advance(by: 3_600 - 180 - 1)
    #expect((await Self.send(harness)).isToolError)
    harness.clock.advance(by: 2)
    #expect(!(await Self.send(harness)).isToolError)
  }

  @Test("The hourly number is read on each send, so lowering it holds at once")
  func limitIsLive() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 10))
    #expect(!(await Self.send(harness)).isToolError)
    harness.clock.advance(by: 5)
    harness.sending.withLock { $0.sendsPerHour = 1 }
    #expect((await Self.send(harness)).isToolError)
  }

  @Test("The stored limit is held to 1 through 120, and unset or unreadable means 20")
  func storedLimit() {
    #expect(MCPSendLimiter.limit(stored: "") == 20)
    #expect(MCPSendLimiter.limit(stored: "many") == 20)
    #expect(MCPSendLimiter.limit(stored: " 45 ") == 45)
    #expect(MCPSendLimiter.limit(stored: "0") == 1)
    #expect(MCPSendLimiter.limit(stored: "-3") == 1)
    #expect(MCPSendLimiter.limit(stored: "5000") == 120)
    #expect(MCPSendLimiter.limitRange == 1...120)
    #expect(MCPSendLimiter.minimumGap == 3)
  }

  @Test("The limiter grants, then names how long is left of the gap or the hour")
  func limiter() async {
    let clock = ManualClock()
    let limiter = MCPSendLimiter(clock: clock)
    #expect(await limiter.remaining(for: "a", limit: 2) == 2)
    #expect(await limiter.reserve(for: "a", limit: 2) == .granted)
    clock.advance(by: 1)
    #expect(await limiter.reserve(for: "a", limit: 2) == .tooSoon(retryAfter: 2))
    clock.advance(by: 9)
    #expect(await limiter.reserve(for: "a", limit: 2) == .granted)
    #expect(await limiter.remaining(for: "a", limit: 2) == 0)
    clock.advance(by: 10)
    #expect(await limiter.reserve(for: "a", limit: 2) == .spent(retryAfter: 3_580))
    // A refused reservation is not counted.
    clock.advance(by: 3_580)
    #expect(await limiter.remaining(for: "a", limit: 2) == 1)
    #expect(await limiter.reserve(for: "b", limit: 2) == .granted)
  }

  // MARK: - Repeats

  @Test("A retry with the same client_request_id sends nothing and returns the first result")
  func repeatIsSuppressed() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 2))
    let first = await Self.send(harness, requestID: "request-a")
    // At once: a retry is not held to the gap, because it is not a send.
    let retry = await Self.send(harness, requestID: "request-a")
    #expect(!retry.isToolError)
    #expect(retry.structured?["duplicate"] == .bool(true))
    #expect(retry.structured?["message_id"] == first.structured?["message_id"])
    #expect(retry.structured?["sent_at"] == first.structured?["sent_at"])
    #expect(harness.target.sent.count == 1)
    #expect(harness.sending.value.notices.count == 1)
    #expect(harness.sending.value.refusals.isEmpty)

    // And it drew on no budget: one send of the two is still left.
    let status = await harness.call("get_server_status", caller: Self.sender)
    #expect(status.structured?["send_budget"]?["remaining"]?.intValue == 1)
  }

  @Test("The suppression lasts ten minutes, and is each token's own")
  func repeatWindow() async {
    let harness = Self.harness()
    _ = await Self.send(harness, requestID: "request-a")
    harness.clock.advance(by: 599)
    #expect(
      (await Self.send(harness, requestID: "request-a")).structured?["duplicate"] == .bool(true))

    // Another token's use of the same identifier is its own send.
    let other = MCPHarness.caller([.read, .send], id: "client-2")
    #expect(
      (await Self.send(harness, requestID: "request-a", caller: other)).structured?["duplicate"]
        == .bool(false))
    #expect(harness.target.sent.count == 2)

    harness.clock.advance(by: 2)
    #expect(
      (await Self.send(harness, requestID: "request-a")).structured?["duplicate"] == .bool(false))
    #expect(harness.target.sent.count == 3)
  }

  @Test("An identifier reused for a different send is refused, not answered with the old one")
  func reusedIdentifier() async {
    let harness = Self.harness()
    _ = await Self.send(harness, requestID: "request-a")
    harness.clock.advance(by: 10)
    let reused = await Self.send(harness, text: "BB test other", requestID: "request-a")
    #expect(reused.isToolError)
    #expect(harness.target.sent.count == 1)
    #expect(harness.sending.value.refusals.map(\.reason) == [.contentRefused])
  }

  @Test("A send that failed or was refused releases its identifier for the retry")
  func failureReleasesTheIdentifier() async {
    let harness = Self.harness(
      target: .init(chats: [MCPHarness.chatA: 1], failure: MCPDataError.messagesUnavailable))
    let failed = await Self.send(harness, requestID: "request-a")
    #expect(failed.isToolError)
    #expect(harness.records.value.last?.outcome == .failure)
    #expect(harness.sending.value.refusals.isEmpty)
    // Refused by the gap this time, which must not hold the identifier either.
    #expect((await Self.send(harness, requestID: "request-a")).isToolError)
    harness.clock.advance(by: 5)
    let retried = await Self.send(harness, requestID: "request-a")
    #expect(retried.structured?["duplicate"] == .bool(false))
    #expect(harness.target.sent.count == 1)
  }

  /// A retry follows a timeout more than anything else, and after one the message may be out.
  @Test(
    "A send nobody confirmed keeps its identifier, so its retry sends nothing",
    arguments: [
      InterfaceError.messagesUnconfirmed("no answer"), CancellationError(), TimedOut(),
      // A read that failed after Messages had accepted the send.
      POSIXError(.EIO),
    ] as [any Error])
  func unconfirmedKeepsTheIdentifier(_ error: any Error) async {
    let harness = Self.harness(target: .init(chats: [MCPHarness.chatA: 1], failure: error))
    let first = await Self.send(harness, requestID: "request-a")
    #expect(first.isToolError)
    #expect(first.text?.contains("it may have") == true)
    harness.clock.advance(by: 10)
    let retry = await Self.send(harness, requestID: "request-a")
    #expect(retry.isToolError)
    #expect(retry.text?.contains("Nothing was sent again") == true)
    #expect(harness.target.sent.isEmpty)
    // Sending it again is a decision, made with an identifier of its own.
    #expect(!(await Self.send(harness, requestID: "request-b")).isToolError)
    #expect(harness.target.sent.count == 1)
  }

  @Test("A send Messages refused gives its identifier up")
  func refusalReleasesTheIdentifier() async {
    let harness = Self.harness(
      target: .init(
        chats: [MCPHarness.chatA: 1], failure: InterfaceError.messagesFailed("no such chat")))
    #expect((await Self.send(harness, requestID: "request-a")).isToolError)
    harness.clock.advance(by: 5)
    #expect(!(await Self.send(harness, requestID: "request-a")).isToolError)
    #expect(harness.target.sent.count == 1)
  }

  @Test("A retry that arrives while the first call is still sending is not sent beside it")
  func claimWhileInFlight() async {
    let clock = ManualClock()
    let replays = MCPSendReplays(clock: clock)
    #expect(await replays.claim(clientID: "a", requestID: "1", content: 7) == .fresh)
    #expect(await replays.claim(clientID: "a", requestID: "1", content: 7) == .inFlight)
    #expect(await replays.claim(clientID: "a", requestID: "1", content: 8) == .differentContent)
    let message = MCPSentMessage(id: "sent-1", sentAt: clock.now)
    await replays.settle(clientID: "a", requestID: "1", as: .finished(message))
    #expect(await replays.claim(clientID: "a", requestID: "1", content: 7) == .finished(message))
    await replays.settle(clientID: "a", requestID: "1", as: nil)
    #expect(await replays.claim(clientID: "a", requestID: "1", content: 7) == .fresh)
  }

  // MARK: - Reactions

  private static func react(
    _ harness: MCPHarness, message: String = "message-a", reaction: String = "love",
    chat: String = MCPHarness.chatA
  ) async -> MCPReply {
    await harness.call(
      "react_to_message",
      ["chat_id": .string(chat), "message_id": .string(message), "reaction": .string(reaction)],
      caller: sender)
  }

  @Test("A reaction is one of six names on a message in that chat, under the same rules")
  func reactions() async {
    let harness = Self.harness()
    let reply = await Self.react(harness)
    #expect(!reply.isToolError)
    #expect(
      harness.target.sent
        == [.init(chatID: MCPHarness.chatA, content: "love", messageID: "message-a")])
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.reactToMessage).isEmpty)
    #expect(harness.sending.value.notices.map(\.tool) == ["react_to_message"])
    #expect(
      MCPReaction.allCases.map(\.rawValue) == [
        "love", "like", "dislike", "laugh", "emphasize", "question",
      ])
    // The same limiter as a message: the gap holds across the two tools.
    #expect((await Self.send(harness)).isToolError)
    #expect(harness.sending.value.refusals.map(\.reason) == [.rateLimited])
  }

  @Test("A reaction outside the six, or to a message in another chat, is refused")
  func reactionContent() async {
    for (message, reaction) in [
      ("message-a", "-love"), ("message-a", "emoji"), ("message-b", "like"),
    ] {
      let harness = Self.harness()
      Self.expectRefused(
        await Self.react(harness, message: message, reaction: reaction), harness,
        .contentRefused, tool: "react_to_message")
    }
  }

  @Test("A reaction meets the allowlist and the switch as a message does")
  func reactionRules() async {
    var settings = SendSettings()
    settings.allowlists["client-1"] = [MCPHarness.chatB]
    let confined = Self.harness(settings)
    Self.expectRefused(
      await Self.react(confined), confined, .chatNotAllowed, tool: "react_to_message")

    let off = Self.harness(SendSettings(allowSending: false))
    Self.expectRefused(await Self.react(off), off, .sendingDisabled, tool: "react_to_message")
  }

  // MARK: - Listing

  private static func listed(_ harness: MCPHarness, _ caller: MCPCaller) async -> [String] {
    let reply = await harness.legacy("tools/list", caller: caller)
    return reply.result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
  }

  @Test("The sending tools are listed only with the grant and while Allow Sending is on")
  func listing() async {
    let on = Self.harness()
    #expect(
      await Self.listed(on, Self.sender).suffix(10)
        == [
          "send_message", "send_attachment", "schedule_message", "cancel_scheduled_message",
          "react_to_message", "edit_message", "unsend_message", "create_poll", "vote_in_poll",
          "add_poll_option",
        ])
    #expect(!(await Self.listed(on, MCPHarness.caller([.read]))).contains("send_message"))

    let off = Self.harness(SendSettings(allowSending: false))
    let names = await Self.listed(off, Self.sender)
    let changing = Set(MCPToolRegistry.standard.tools.filter { $0.grant == .send }.map(\.name))
    #expect(changing.isDisjoint(with: names))
  }

  @Test("A reaction can be any one emoji, or be taken back, and never both kinds at once")
  func emojiReactions() async {
    func react(_ extra: [String: JSONValue]) async -> (MCPReply, MCPHarness) {
      let harness = Self.harness()
      let base: [String: JSONValue] = [
        "chat_id": .string(MCPHarness.chatA), "message_id": .string("message-a"),
      ]
      let arguments = base.merging(extra) { first, _ in first }
      return (await harness.call("react_to_message", arguments, caller: Self.sender), harness)
    }
    for (extra, sent) in [
      (["emoji": .string("🎉")], "emoji🎉"), (["emoji": .string("👨‍👩‍👧")], "emoji👨‍👩‍👧"),
      (["reaction": .string("love"), "remove": .bool(true)], "-love"),
      (["emoji": .string("🎉"), "remove": .bool(true)], "-emoji🎉"),
    ] as [([String: JSONValue], String)] {
      let (reply, harness) = await react(extra)
      #expect(!reply.isToolError)
      #expect(harness.target.sent.map(\.content) == [sent])
    }
    for extra in [
      [:], ["emoji": .string("7")], ["emoji": .string("ok")], ["emoji": .string("🎉🎉")],
      ["emoji": .string("🎉"), "reaction": .string("love")],
    ] as [[String: JSONValue]] {
      let (reply, harness) = await react(extra)
      Self.expectRefused(reply, harness, .contentRefused, tool: "react_to_message")
    }
  }

  @Test("react_to_message is listed only while the helper is connected, and refused without it")
  func reactionNeedsTheHelper() async {
    let harness = Self.harness(
      target: .init(
        chats: [MCPHarness.chatA: 1], messages: [1: ["message-a"]], privateAPIConnected: false))
    let names = await Self.listed(harness, Self.sender)
    #expect(names.contains("send_message"))
    #expect(!names.contains("react_to_message"))
    #expect((await Self.react(harness)).isToolError)
    #expect(harness.target.sent.isEmpty)

    harness.target.script.withLock { $0.privateAPIConnected = true }
    #expect(await Self.listed(harness, Self.sender).contains("react_to_message"))
    #expect(!(await Self.react(harness)).isToolError)
  }

  // MARK: - The budget in the status

  @Test("get_server_status reports the calling token's send budget")
  func statusReportsTheBudget() async {
    let harness = Self.harness(SendSettings(sendsPerHour: 5))
    _ = await Self.send(harness)
    let mine = await harness.call("get_server_status", caller: Self.sender)
    #expect(mine.structured?["send_budget"]?["sending_enabled"] == .bool(true))
    #expect(mine.structured?["send_budget"]?["sends_per_hour"]?.intValue == 5)
    #expect(mine.structured?["send_budget"]?["remaining"]?.intValue == 4)
    #expect(mine.structured?["permissions"]?["send_messages"] == .bool(true))
    #expect(MCPSchemaCheck.problems(mine.structured, against: MCPReadTools.getServerStatus).isEmpty)

    // Another token's is its own, and one without the grant has none.
    let other = await harness.call(
      "get_server_status", caller: MCPHarness.caller([.read, .send], id: "client-2"))
    #expect(other.structured?["send_budget"]?["remaining"]?.intValue == 5)
    let reader = await harness.call("get_server_status", caller: MCPHarness.caller([.read]))
    #expect(reader.structured?["send_budget"]?["remaining"]?.intValue == 0)

    harness.sending.withLock { $0.allowSending = false }
    let off = await harness.call("get_server_status", caller: Self.sender)
    #expect(off.structured?["send_budget"]?["sending_enabled"] == .bool(false))
    #expect(off.structured?["send_budget"]?["remaining"]?.intValue == 0)
  }

  // MARK: - What a record carries

  @Test("A refusal is recorded inside the request's audit context, once, with a stable reason")
  func refusalRecord() async {
    let harness = Self.harness(SendSettings(allowSending: false))
    _ = await Self.send(harness, caller: MCPHarness.caller([.read, .send], id: "client-9"))
    let settings = harness.sending.value
    #expect(settings.refusals.count == 1)
    #expect(settings.refusals.first?.clientID == "client-9")
    #expect(settings.refusalContexts.first??.requestID == "request-1")
    // Each reason is a lowercase word the audit page can list.
    for reason in MCPToolFailure.Denial.allCases {
      #expect(reason.rawValue.wholeMatch(of: /[a-z]+(_[a-z]+)*/) != nil)
    }
  }

  @Test("A read tool's denial is not recorded as a refused send")
  func readDenialsAreNotSendRefusals() async {
    let harness = Self.harness()
    _ = await harness.call(
      "find_contact", ["query": .string("Sam")], caller: MCPHarness.caller([.read]))
    #expect(harness.records.value.last?.denial == .grantMissing)
    #expect(harness.sending.value.refusals.isEmpty)
  }

  @Test("A call naming no registered tool is reported, and never under the name it sent")
  func unknownToolIsObserved() async {
    let harness = Self.harness()
    let reply = await harness.call("send_everything_to_a_stranger", caller: Self.sender)
    #expect(reply.errorCode == JSONRPCError.invalidParamsCode)
    let record = harness.records.value.last
    #expect(record?.tool == MCPToolCallRecord.unknownTool)
    #expect(record?.outcome == .failure)
    #expect(record?.clientID == "client-1")
    #expect(harness.contexts.value.last??.requestID == "request-1")
    #expect(MCPToolRegistry.standard.tool(named: MCPToolCallRecord.unknownTool) == nil)
  }
}
