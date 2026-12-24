//  RepeatingMessageTests
//  A series an assistant schedules: that it says when it ends, and what it may not be.

import BBCore
import BBInterfaces
import Foundation
import Testing

@testable import BBMCP

@Suite("An assistant's repeating message")
struct RepeatingMessageTests {

  /// The harness's clock stands at 2023-11-14T22:13:20Z.
  private static let sendAt = "2023-11-15T09:00:00-05:00"

  private static func schedule(
    _ harness: MCPHarness, _ extra: [String: JSONValue]
  ) async -> MCPReply {
    await harness.call(
      "schedule_message",
      [
        "chat_id": .string(MCPHarness.chatA), "text": .string("BB test"),
        "send_at": .string(sendAt),
      ].merging(extra) { $1 }, caller: MCPHarness.caller([.read, .send]))
  }

  @Test("A series reaches the target with its end, and the result and the alert say it repeats")
  func repeats() async {
    let harness = MCPHarness(sending: SendSettings())
    let reply = await Self.schedule(
      harness,
      [
        "repeat": .string("weekly"), "repeat_every": .int(2),
        "repeat_until": .string("2024-03-01T00:00:00Z"),
      ])
    let expected = ScheduleInterface.Repeats(
      .weekly, every: 2, endsAt: ISO8601Timestamp.date(from: "2024-03-01T00:00:00Z"))
    #expect(harness.target.sent.map(\.repeats) == [expected])
    #expect(harness.sending.value.notices.map(\.repeats) == [expected])
    #expect(reply.structured?["repeat"] == .string("weekly"))
    #expect(reply.structured?["repeat_every"] == .int(2))
    #expect(reply.structured?["repeat_until"] == .string("2024-03-01T00:00:00.000Z"))
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.scheduleMessage).isEmpty)
  }

  @Test("A message that does not repeat says so")
  func once() async {
    let harness = MCPHarness(sending: SendSettings())
    let reply = await Self.schedule(harness, [:])
    #expect(harness.target.sent.map(\.repeats) == [nil])
    #expect(reply.structured?["repeat"] == .null)
  }

  @Test("No end, too long a run, hourly, one send only and half a request are refused")
  func refusals() async {
    let march: JSONValue = .string("2024-03-01T00:00:00Z")
    let refused: [[String: JSONValue]] = [
      ["repeat": .string("daily")],
      ["repeat": .string("daily"), "repeat_until": .string("2025-03-01T00:00:00Z")],
      ["repeat": .string("daily"), "repeat_until": .string("2024-03-01T00:00:00")],
      ["repeat": .string("hourly"), "repeat_until": march],
      ["repeat": .string("yearly"), "repeat_until": march],
      ["repeat": .string("weekly"), "repeat_until": .string("2023-11-20T00:00:00Z")],
      ["repeat": .string("daily"), "repeat_every": .int(0), "repeat_until": march],
      ["repeat_until": march],
      ["repeat_every": .int(2)],
    ]
    for extra in refused {
      let harness = MCPHarness(sending: SendSettings())
      let reply = await Self.schedule(harness, extra)
      #expect(reply.isToolError, "\(extra)")
      #expect(reply.text?.contains("Nothing was scheduled") == true, "\(extra)")
      #expect(harness.target.sent.isEmpty, "\(extra)")
    }
  }
}
