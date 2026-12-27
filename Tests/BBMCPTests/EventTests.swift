//  EventTests
//  `events/list` and `events/poll`: what an assistant is told of, once, and what it never is.
//
//  The two failures worth most here are silent. An assistant that hears its own reply answers
//  itself, and a text to oneself that Messages stores twice makes it do the work twice.

import BBCore
import BBInterfaces
import BBMCP
import Foundation
import Testing

@Suite("MCP events")
struct EventTests {

  private static let chatA = MCPHarness.chatA
  private static let chatB = MCPHarness.chatB

  private static func harness(
    readLimit: Int = 1_000, capacity: Int = 100, sending: SendSettings? = nil
  ) -> MCPHarness {
    var script = ScriptedDataSource.Script()
    script.rows = [chatA: 1, chatB: 2]
    script.messages = [chatA: [], chatB: []]
    return MCPHarness(script, readLimit: readLimit, sending: sending, eventCapacity: capacity)
  }

  /// A message Messages has just written, in the database and in the log.
  private static func arrive(
    _ harness: MCPHarness, _ id: String, _ text: String?, in chat: String = chatA,
    fromMe: Bool = false, withSelf: Bool = false, attachments: Bool = false,
    after seconds: TimeInterval = 0
  ) async {
    let sentAt = harness.clock.now.addingTimeInterval(seconds)
    harness.data.script.withLock {
      $0.messages[chat, default: []].append(
        MCPMessage(
          id: id, chatID: chat, isFromMe: fromMe, isInOwnChat: withSelf,
          sender: fromMe ? nil : MCPParticipant(address: "someone@example.com", name: nil),
          sentAt: sentAt, text: text))
    }
    await harness.events.record(
      MCPArrival(
        messageID: id, chatRow: chat == chatA ? 1 : 2, isFromMe: fromMe, isWithSelf: withSelf,
        text: text, hasAttachments: attachments, sentAt: sentAt))
  }

  private static func poll(
    _ harness: MCPHarness, _ cursor: String?, _ arguments: [String: JSONValue] = [:],
    extra: [String: JSONValue] = [:], caller: MCPCaller = MCPHarness.caller()
  ) async -> MCPReply {
    var params: [String: JSONValue] = [
      "name": .string("message.received"), "arguments": .object(arguments),
      "cursor": cursor.map { .string($0) } ?? .null,
    ]
    for (key, value) in extra { params[key] = value }
    return await harness.modern("events/poll", params: params, caller: caller)
  }

  private static func ids(_ reply: MCPReply) -> [String] {
    reply.result?["events"]?.arrayValue?.compactMap { $0["eventId"]?.stringValue } ?? []
  }

  private static func cursor(_ reply: MCPReply) throws -> String {
    try #require(reply.result?["cursor"]?.stringValue)
  }

  // MARK: - The protocol

  @Test("The extension is advertised to a modern client and to no other")
  func advertised() async throws {
    let harness = Self.harness()
    let discover = await harness.modern("server/discover")
    #expect(
      discover.result?["capabilities"]?["extensions"]?["io.modelcontextprotocol/events"]
        == .object([:]))
    let handshake = await harness.legacy(
      "initialize", params: .object(["protocolVersion": .string("2025-06-18")]))
    #expect(handshake.result?["capabilities"]?["extensions"] == nil)
    #expect(await harness.legacy("events/list").errorCode == -32601)

    let without = MCPEndpoint(data: harness.data)
    let reply = MCPReply(
      response: await without.handle(
        MCPHTTPRequest(
          method: "POST",
          headers: [
            "MCP-Protocol-Version": MCPHarness.modernVersion, "Mcp-Method": "events/list",
          ],
          body: Data(
            #"""
            {"jsonrpc":"2.0","id":1,"method":"events/list","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}
            """#.utf8)), caller: MCPHarness.caller()))
    #expect(reply.errorCode == -32601, "an endpoint with no event log offered events")
  }

  @Test("Every event is listed, delivered by polling, with both schemas")
  func listed() async throws {
    let reply = await Self.harness().modern("events/list")
    #expect(reply.result?["resultType"] == .string("complete"))
    let events = try #require(reply.result?["events"]?.arrayValue)
    #expect(
      events.compactMap { $0["name"]?.stringValue }
        == ["message.received", "reaction.added", "poll.voted", "message.failed"])
    for event in events {
      #expect(event["delivery"] == .array([.string("poll")]))
      #expect(event["inputSchema"]?["type"] == .string("object"))
      #expect(event["payloadSchema"]?["type"] == .string("object"))
    }
    #expect(events[0]["payloadSchema"]?["properties"]?["is_own_chat"] != nil)
  }

  @Test("A poll's Mcp-Name header must be the event it polls")
  func nameHeader() async {
    let harness = Self.harness()
    let params: [String: JSONValue] = ["name": .string("message.received")]
    for header in ["", "message.sent"] {
      let reply = await harness.modern(
        "events/poll", params: params, headers: ["Mcp-Name": header])
      #expect(reply.status == 400)
      #expect(reply.errorCode == -32020)
    }
  }

  @Test("An unknown event, an unknown argument and an unknown chat are each refused")
  func refusals() async {
    let harness = Self.harness()
    let unknown = await harness.modern("events/poll", params: ["name": .string("message.sent")])
    #expect(unknown.errorCode == -32023)
    #expect(unknown.error?["data"]?["kind"] == .string("event"))
    #expect(await Self.poll(harness, nil, ["chatid": .string("x")]).errorCode == -32602)
    #expect(await Self.poll(harness, nil, ["chat_id": .string("nope")]).errorCode == -32602)
    #expect(await Self.poll(harness, nil, caller: MCPHarness.caller([])).errorCode == -32024)
  }

  // MARK: - Delivery

  @Test("The first poll starts from now, and each message after it is delivered once, in order")
  func delivery() async throws {
    let harness = Self.harness()
    await Self.arrive(harness, "before", "already here")
    let first = await Self.poll(harness, nil)
    #expect(Self.ids(first).isEmpty)
    #expect(first.result?["truncated"] == .bool(false))

    await Self.arrive(harness, "one", "hello")
    await Self.arrive(harness, "two", "there", in: Self.chatB)
    // Announced twice, as a client's own send is.
    await Self.arrive(harness, "two", "there", in: Self.chatB)
    let second = await Self.poll(harness, try Self.cursor(first))
    #expect(Self.ids(second) == ["one", "two"])
    let data = try #require(second.result?["events"]?[0]?["data"])
    #expect(data["text"] == .null)
    #expect(data["untrusted_text"] == .string("hello"))
    #expect(data["notice"] == .string(MCPReadTools.eventNotice))
    #expect(data["chat_id"] == .string(Self.chatA))
    #expect(data["is_own_chat"] == .bool(false))
    #expect(Self.ids(await Self.poll(harness, try Self.cursor(second))).isEmpty)
    #expect(Self.ids(await Self.poll(harness, try Self.cursor(first))) == ["one", "two"])
  }

  @Test("A page that is not the last says so, and the next carries on from it")
  func paging() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    for number in 1...5 { await Self.arrive(harness, "m\(number)", "text \(number)") }
    let page = await Self.poll(harness, start, extra: ["maxEvents": .int(3)])
    #expect(Self.ids(page) == ["m1", "m2", "m3"])
    #expect(page.result?["hasMore"] == .bool(true))
    let rest = await Self.poll(harness, try Self.cursor(page))
    #expect(Self.ids(rest) == ["m4", "m5"])
    #expect(rest.result?["hasMore"] == .bool(false))
  }

  @Test("A subscription hears its chat, its marker, and the owner only when asked")
  func filters() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    await Self.arrive(harness, "a", "\u{1F6E0} fix the hours")
    await Self.arrive(harness, "b", "lunch?", in: Self.chatB)
    await Self.arrive(harness, "mine", "\u{1F6E0} and the logo", fromMe: true)
    #expect(Self.ids(await Self.poll(harness, start)) == ["a", "b"])
    #expect(Self.ids(await Self.poll(harness, start, ["chat_id": .string(Self.chatB)])) == ["b"])
    #expect(
      Self.ids(
        await Self.poll(
          harness, start,
          ["starts_with": .string("\u{1F6E0}"), "include_from_me": .bool(true)])) == ["a", "mine"])
  }

  @Test("A subscription to the owner's own chat hears nothing anybody else sends, or is sent")
  func ownChatOnly() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    await Self.arrive(harness, "theirs", "hello", in: Self.chatB)
    await Self.arrive(harness, "to-them", "hi", in: Self.chatB, fromMe: true)
    await Self.arrive(harness, "mine", "fix the hours", fromMe: true, withSelf: true)
    for others in [false, true] {
      let reply = await Self.poll(
        harness, start, ["own_chat_only": .bool(true), "include_from_me": .bool(others)])
      #expect(Self.ids(reply) == ["mine"])
    }
  }

  @Test("What is no longer held, and a cursor from before a restart, are reported as a gap")
  func gaps() async throws {
    let harness = Self.harness(capacity: 2)
    let start = try Self.cursor(await Self.poll(harness, nil))
    for number in 1...4 { await Self.arrive(harness, "m\(number)", "text \(number)") }
    let reply = await Self.poll(harness, start)
    #expect(Self.ids(reply) == ["m3", "m4"])
    #expect(reply.result?["truncated"] == .bool(true))

    let restarted = await Self.poll(Self.harness(), start)
    #expect(restarted.error == nil)
    #expect(restarted.result?["truncated"] == .bool(true))
    #expect(try Self.cursor(restarted) != start)

    harness.clock.advance(by: 60)
    let old = await Self.poll(harness, start, extra: ["maxAgeMs": .int(1_000)])
    #expect(Self.ids(old).isEmpty)
    #expect(old.result?["truncated"] == .bool(true))
  }

  // MARK: - An assistant's own sends

  @Test("A reply is not an event, in either copy, and the same words written after it are")
  func echoes() async throws {
    let harness = Self.harness(sending: SendSettings())
    let start = try Self.cursor(await Self.poll(harness, nil))
    let sent = await harness.call(
      "send_message", ["chat_id": .string(Self.chatA), "text": .string("Done")],
      caller: MCPHarness.caller([.read, .send]))
    #expect(!sent.isToolError)
    await Self.arrive(harness, "sent", "Done", fromMe: true, withSelf: true, after: 1)
    await Self.arrive(harness, "received", "Done", withSelf: true, after: 13)
    #expect(Self.ids(await Self.poll(harness, start)).isEmpty, "the assistant heard itself")
    await Self.arrive(harness, "person", "Done", fromMe: true, withSelf: true, after: 60)
    #expect(Self.ids(await Self.poll(harness, start)) == ["person"])
  }

  @Test("Somebody repeating a reply's words is heard")
  func repeatedByAnother() async throws {
    let harness = Self.harness(sending: SendSettings())
    let start = try Self.cursor(await Self.poll(harness, nil))
    _ = await harness.call(
      "send_message", ["chat_id": .string(Self.chatA), "text": .string("OK")],
      caller: MCPHarness.caller([.read, .send]))
    await Self.arrive(harness, "theirs", "OK", after: 5)
    #expect(Self.ids(await Self.poll(harness, start)) == ["theirs"])
  }

  @Test("A send Messages refused leaves the owner's same words to be heard")
  func failedSend() async throws {
    let harness = Self.harness(sending: SendSettings())
    harness.target.script.withLock { $0.failure = InterfaceError.messagesFailed("no") }
    let start = try Self.cursor(await Self.poll(harness, nil))
    let failed = await harness.call(
      "send_message", ["chat_id": .string(Self.chatA), "text": .string("yes")],
      caller: MCPHarness.caller([.read, .send]))
    #expect(failed.isToolError)
    await Self.arrive(harness, "typed", "yes", fromMe: true, withSelf: true, after: 5)
    #expect(Self.ids(await Self.poll(harness, start)) == ["typed"])
  }

  /// Nothing has been sent yet, so there is nothing to leave out: the scheduler makes the send
  /// known when it makes it.
  @Test("Scheduling a message does not silence the owner's same words")
  func schedulingIsNoSend() async throws {
    let harness = Self.harness(sending: SendSettings())
    let start = try Self.cursor(await Self.poll(harness, nil))
    let due = harness.clock.now.addingTimeInterval(120)
    let queued = await harness.call(
      "schedule_message",
      [
        "chat_id": .string(Self.chatA), "text": .string("yes"),
        "send_at": .string(ISO8601Timestamp.string(from: due)),
      ], caller: MCPHarness.caller([.read, .send]))
    #expect(!queued.isToolError)
    await Self.arrive(harness, "typed", "yes", fromMe: true, withSelf: true, after: 125)
    #expect(Self.ids(await Self.poll(harness, start)) == ["typed"])
  }

  // MARK: - A text to yourself

  @Test("A text to yourself is one event and yours, whichever copy arrives first")
  func selfCopies() async throws {
    for sentFirst in [true, false] {
      let harness = Self.harness()
      let start = try Self.cursor(await Self.poll(harness, nil))
      await Self.arrive(harness, "first", "Change the hours", fromMe: sentFirst, withSelf: true)
      await Self.arrive(
        harness, "second", "Change the hours", fromMe: !sentFirst, withSelf: true, after: 12)
      let reply = await Self.poll(harness, start)
      #expect(Self.ids(reply) == ["first"])
      let data = reply.result?["events"]?[0]?["data"]
      #expect(data?["is_own_chat"] == .bool(true))
      #expect(data?["is_from_me"] == .bool(true))
      #expect(data?["from"] == .null)
      #expect(data?["text"] == .string("Change the hours"))
      #expect(data?["notice"] == .null)
    }
  }

  @Test("The same text sent to yourself twice is two events")
  func repeatedToSelf() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    for (index, id) in ["one", "two"].enumerated() {
      let offset = TimeInterval(index * 5)
      await Self.arrive(harness, id, "again", fromMe: true, withSelf: true, after: offset)
      await Self.arrive(harness, "\(id)-copy", "again", withSelf: true, after: offset + 1)
    }
    #expect(Self.ids(await Self.poll(harness, start)) == ["one", "two"])
  }

  @Test("A second copy that alone carries the photo is still delivered")
  func photoOnOneCopy() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    await Self.arrive(harness, "words", "Use this photo", withSelf: true)
    await Self.arrive(
      harness, "photo", "\u{FFFC}Use this photo", fromMe: true, withSelf: true, attachments: true)
    #expect(Self.ids(await Self.poll(harness, start)) == ["words", "photo"])
  }

  // MARK: - What a token may hear

  @Test("A token hears only the chats it may read, and a narrowed one from its next poll")
  func limitedToChats() async throws {
    let harness = Self.harness()
    let start = try Self.cursor(await Self.poll(harness, nil))
    await Self.arrive(harness, "a", "hello")
    await Self.arrive(harness, "b", "private", in: Self.chatB)
    #expect(Self.ids(await Self.poll(harness, start)) == ["a", "b"])
    harness.readable.withLock { $0["client-1"] = [Self.chatA] }
    #expect(Self.ids(await Self.poll(harness, start)) == ["a"])
    let refused = await Self.poll(harness, start, ["chat_id": .string(Self.chatB)])
    #expect(refused.errorCode == -32024)
    #expect(harness.records.value.last?.denial == .chatNotAllowed)
    harness.readable.withLock { $0["client-1"] = [] }
    #expect(Self.ids(await Self.poll(harness, start)).isEmpty)
  }

  @Test("A spent budget or an unreadable database pauses the subscription and loses nothing")
  func pauses() async throws {
    let harness = Self.harness(readLimit: 1)
    let start = try Self.cursor(await Self.poll(harness, nil))
    await Self.arrive(harness, "a", "one")
    await Self.arrive(harness, "b", "two")
    harness.data.script.withLock { $0.unavailable = true }
    let unreadable = await Self.poll(harness, start)
    #expect(unreadable.error == nil)
    #expect(try Self.cursor(unreadable) == start)
    harness.data.script.withLock { $0.unavailable = false }

    let first = await Self.poll(harness, start)
    #expect(Self.ids(first) == ["a"], "the failed read was charged for")
    let spent = await Self.poll(harness, try Self.cursor(first))
    #expect(spent.error == nil)
    #expect(Self.ids(spent).isEmpty)
    #expect(try Self.cursor(spent) == Self.cursor(first))
    #expect((spent.result?["nextPollMs"]?.intValue ?? 0) >= 60_000)
    harness.clock.advance(by: 3_601)
    #expect(Self.ids(await Self.poll(harness, try Self.cursor(spent))) == ["b"])
  }

  @Test("A poll is recorded when it hands something over, and is routine when it does not")
  func recording() async throws {
    let harness = Self.harness()
    let empty = await Self.poll(harness, nil)
    #expect(empty.response.isRoutine)
    #expect(harness.records.value.isEmpty)
    await Self.arrive(harness, "a", "hello")
    let full = await Self.poll(harness, try Self.cursor(empty))
    #expect(!full.response.isRoutine)
    let record = try #require(harness.records.value.first)
    #expect(record.tool == "events/poll")
    #expect(record.resultCount == 1)
  }
}
