//  ScheduleMessageTests
//  `schedule_message`: a send decided now and made later, under the rules a send meets now.
//
//  Asserted from the outside, through `tools/call`, against the scripted target, so nothing
//  here queues a real message. The harness clock starts at 2023-11-14T22:13:20Z and moves
//  only when a test moves it, so the scheduling window is judged on a time the test knows.
//  What the scheduler does with the message when it is due is `ScheduledMessageDispatchTests`.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP schedule_message")
struct ScheduleMessageTests {

  private static let sender = MCPHarness.caller([.read, .send])
  private static let text = "BB test schedule body"
  /// 09:00 at UTC-5 on the morning after the harness clock's start.
  private static let nineAM = "2023-11-15T09:00:00-05:00"
  private static let nineAMInstant = Date(timeIntervalSince1970: 1_700_056_800)

  private static func schedule(
    _ harness: MCPHarness, to chat: String = MCPHarness.chatA, text: String = Self.text,
    at sendAt: String = Self.nineAM, requestID: String? = nil,
    caller: MCPCaller = Self.sender
  ) async -> MCPReply {
    var arguments: [String: JSONValue] = [
      "chat_id": .string(chat), "text": .string(text), "send_at": .string(sendAt),
    ]
    if let requestID { arguments["client_request_id"] = .string(requestID) }
    return await harness.call("schedule_message", arguments, caller: caller)
  }

  /// One refusal: a tool error, nothing queued, and exactly one record naming `reason`.
  private static func expectRefused(
    _ reply: MCPReply, _ harness: MCPHarness, _ reason: MCPToolFailure.Denial,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(reply.isToolError, sourceLocation: sourceLocation)
    #expect(
      harness.target.sent.isEmpty, "a refused schedule was queued", sourceLocation: sourceLocation)
    #expect(
      harness.sending.value.refusals
        == [MCPSendRefusal(tool: "schedule_message", clientID: "client-1", reason: reason)],
      sourceLocation: sourceLocation)
    #expect(harness.sending.value.notices.isEmpty, sourceLocation: sourceLocation)
  }

  // MARK: - A schedule that is allowed

  @Test("A schedule reaches the target for its token, is announced with its time, and answers it")
  func schedules() async {
    let harness = MCPHarness(sending: SendSettings())
    let reply = await Self.schedule(harness)
    #expect(!reply.isToolError)
    #expect(
      harness.target.sent == [
        .init(
          chatID: MCPHarness.chatA, content: Self.text, scheduledFor: Self.nineAMInstant,
          clientID: "client-1")
      ])
    #expect(reply.structured?["scheduled_message_id"] == .string("1"))
    #expect(reply.structured?["scheduled_with"] == .string("bluebubbles"))
    #expect(reply.structured?["scheduled_for"] == .string("2023-11-15T14:00:00.000Z"))
    #expect(
      reply.structured?["scheduled_for_local"]
        == .string(MCPSendTools.localTimestamp(Self.nineAMInstant)))
    #expect(reply.structured?["chat_id"] == .string(MCPHarness.chatA))
    #expect(reply.structured?["duplicate"] == .bool(false))
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.scheduleMessage).isEmpty)
    #expect(
      harness.sending.value.notices == [
        MCPSendNotice(
          tool: "schedule_message", clientID: "client-1", chatName: "Chat 1",
          scheduledFor: Self.nineAMInstant, scheduler: .server)
      ])
    #expect(harness.records.value.last?.outcome == .success)
  }

  @Test("The time in this Mac's zone is the same instant, written with that zone's offset")
  func localTimestamp() throws {
    let zone = try #require(TimeZone(secondsFromGMT: -5 * 3_600))
    #expect(MCPSendTools.localTimestamp(Self.nineAMInstant, in: zone) == Self.nineAM)
  }

  // MARK: - The time

  @Test("A time with its offset or Z is read as that instant; seconds may be left out")
  func offsetsAreHonored() throws {
    for spelling in [
      Self.nineAM, "2023-11-15T14:00:00Z", "2023-11-15T14:00Z", "2023-11-15t14:00:00z",
      "2023-11-15T09:00-05:00", "2023-11-15T14:00:00.000Z", "2023-11-15T15:00:00+01:00",
    ] {
      #expect(MCPSendTools.instant(spelling) == Self.nineAMInstant, "\(spelling)")
    }
  }

  @Test("A time with no offset, or in any other form, is refused and nothing is queued")
  func timeWithoutOffsetIsRefused() async {
    for spelling in [
      "2023-11-15T09:00:00", "2023-11-15 09:00:00-05:00", "2023-11-15", "tomorrow at 9",
      "2023-11-15T09:00:00-0500", "1700056800",
    ] {
      #expect(MCPSendTools.instant(spelling) == nil, "\(spelling)")
      let harness = MCPHarness(sending: SendSettings())
      let reply = await Self.schedule(harness, at: spelling)
      Self.expectRefused(reply, harness, .contentRefused)
      #expect(reply.text?.contains("UTC offset") == true)
    }
  }

  @Test("A time is a minute to 30 days ahead; outside that nothing is queued")
  func window() async {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    let tooSoon = now.addingTimeInterval(MCPSendTools.scheduleLead - 1)
    let tooLate = now.addingTimeInterval(MCPSendTools.scheduleHorizon + 1)
    for date in [now.addingTimeInterval(-3_600), now, tooSoon, tooLate] {
      let harness = MCPHarness(sending: SendSettings())
      let reply = await Self.schedule(harness, at: ISO8601Timestamp.string(from: date))
      Self.expectRefused(reply, harness, .contentRefused)
      // The refusal says what time it is on the server, so a model can correct itself.
      #expect(reply.text?.contains("2023-11-14T22:13:20.000Z") == true)
    }
    for date in [
      now.addingTimeInterval(MCPSendTools.scheduleLead),
      now.addingTimeInterval(MCPSendTools.scheduleHorizon),
    ] {
      let harness = MCPHarness(sending: SendSettings())
      #expect(!(await Self.schedule(harness, at: ISO8601Timestamp.string(from: date))).isToolError)
      #expect(harness.target.sent.first?.scheduledFor == date)
    }
  }

  // MARK: - The rules a send meets

  @Test("Off, without the grant, off the allowlist or to no chat, nothing is queued")
  func sendingRules() async {
    let off = MCPHarness(sending: SendSettings(allowSending: false))
    Self.expectRefused(await Self.schedule(off), off, .sendingDisabled)

    let reader = MCPHarness(sending: SendSettings())
    let unGranted = await Self.schedule(reader, caller: MCPHarness.caller([.read]))
    #expect(unGranted.isToolError)
    #expect(reader.target.sent.isEmpty)
    #expect(reader.records.value.last?.denial == .grantMissing)

    let confined = MCPHarness(
      sending: SendSettings(allowlists: ["client-1": [MCPHarness.chatB]]))
    Self.expectRefused(await Self.schedule(confined), confined, .chatNotAllowed)

    let remote = MCPHarness(sending: SendSettings())
    let fromOutside = await Self.schedule(
      remote, caller: MCPHarness.caller([.read, .send], isRemote: true))
    Self.expectRefused(fromOutside, remote, .allowlistRequired)

    let nowhere = MCPHarness(sending: SendSettings())
    Self.expectRefused(
      await Self.schedule(nowhere, to: "iMessage;-;nobody@example.com"), nowhere, .unknownChat)

    let empty = MCPHarness(sending: SendSettings())
    Self.expectRefused(await Self.schedule(empty, text: "  "), empty, .contentRefused)
  }

  @Test("Scheduling spends the send limit when it is queued, shared with sending now")
  func scheduleSpendsTheLimit() async {
    let harness = MCPHarness(sending: SendSettings(sendsPerHour: 2))
    #expect(!(await Self.schedule(harness)).isToolError)
    harness.clock.advance(by: 1)
    let tooSoon = await Self.schedule(harness, at: "2023-11-15T10:00:00-05:00")
    #expect(tooSoon.isToolError)
    #expect(harness.records.value.last?.denial == .rateLimited)

    harness.clock.advance(by: 10)
    #expect(!(await Self.schedule(harness, at: "2023-11-15T10:00:00-05:00")).isToolError)
    harness.clock.advance(by: 10)
    let spent = await harness.call(
      "send_message",
      ["chat_id": .string(MCPHarness.chatA), "text": .string(Self.text)], caller: Self.sender)
    #expect(spent.isToolError)
    #expect(harness.records.value.last?.denial == .rateLimited)
    #expect(harness.target.sent.count == 2)
  }

  @Test("A retry with the same client_request_id queues nothing and answers the first message")
  func repeatIsAnsweredOnce() async {
    let harness = MCPHarness(sending: SendSettings())
    let first = await Self.schedule(harness, requestID: "birthday-1")
    let retry = await Self.schedule(harness, requestID: "birthday-1")
    #expect(!retry.isToolError)
    #expect(retry.structured?["duplicate"] == .bool(true))
    #expect(retry.structured?["scheduled_message_id"] == first.structured?["scheduled_message_id"])
    #expect(retry.structured?["scheduled_for"] == first.structured?["scheduled_for"])
    #expect(harness.target.sent.count == 1)
    #expect(harness.sending.value.notices.count == 1)

    // The same identifier for another time is another message, and is refused.
    harness.clock.advance(by: 10)
    let moved = await Self.schedule(
      harness, at: "2023-11-15T10:00:00-05:00", requestID: "birthday-1")
    #expect(moved.isToolError)
    #expect(harness.records.value.last?.denial == .contentRefused)
    #expect(harness.target.sent.count == 1)
  }

  @Test("A message Send Later took is said to be, and a retry says so again")
  func sendLaterIsNamed() async {
    let harness = MCPHarness(sending: SendSettings())
    harness.target.script.withLock { $0.scheduler = .sendLater }
    for _ in 1...2 {
      let reply = await Self.schedule(harness, requestID: "birthday-1")
      #expect(reply.structured?["scheduled_with"] == .string("send_later"))
      #expect(
        MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.scheduleMessage).isEmpty)
    }
    #expect(harness.sending.value.notices.map(\.scheduler) == [.sendLater])
  }

  /// The message is queued, so "nothing was scheduled" would be false, and an assistant told
  /// that queues it a second time.
  @Test("A retry is still a repeat once its time is too near to schedule")
  func repeatAfterTheWindowClosed() async {
    let harness = MCPHarness(sending: SendSettings())
    let due = harness.clock.now.addingTimeInterval(70)
    let sendAt = ISO8601Timestamp.string(from: due)
    let first = await Self.schedule(harness, at: sendAt, requestID: "soon-1")
    #expect(!first.isToolError)
    harness.clock.advance(by: 15)
    let retry = await Self.schedule(harness, at: sendAt, requestID: "soon-1")
    #expect(retry.structured?["duplicate"] == .bool(true))
    #expect(retry.structured?["scheduled_message_id"] == first.structured?["scheduled_message_id"])
    #expect(harness.target.sent.count == 1)
    #expect(harness.sending.value.refusals.isEmpty)
  }

  @Test("The description tells a model to send only what it was asked, with an offset")
  func descriptionSaysTheRules() {
    let description = MCPSendTools.scheduleMessage.description
    #expect(description.contains("schedule only what you were asked to send"))
    #expect(description.contains("UTC offset"))
    #expect(description.contains("2,000 characters"))
  }

  @Test("A scheduled message keeps only what a reader can see, as a send does")
  func hiddenCharactersAreNotQueued() async {
    let harness = MCPHarness(sending: SendSettings())
    #expect(!(await Self.schedule(harness, text: "BB \(SendPolicyTests.hidden)test")).isToolError)
    #expect(harness.target.sent.map(\.content) == ["BB test"])

    let refused = MCPHarness(sending: SendSettings())
    Self.expectRefused(
      await Self.schedule(refused, text: SendPolicyTests.hidden), refused, .contentRefused)
  }
}
