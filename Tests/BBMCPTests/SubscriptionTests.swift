//  SubscriptionTests
//  A tool that needs a paid plan, on a server with and without one.

import BBCore
import BBLicenseModel
import BBMCP
import Foundation
import Testing

@Suite("MCP tools that need a subscription")
struct SubscriptionTests {

  private static let sender = MCPHarness.caller([.read, .send, .chats])
  private static let poll: [String: JSONValue] = [
    "chat_id": .string(MCPHarness.chatA), "title": .string("Lunch?"),
    "options": .array([.string("Yes"), .string("No")]),
  ]

  private static func harness(_ license: LicenseStatus?) -> MCPHarness {
    MCPHarness(
      sending: .init(allowSending: true),
      subscription: license.map { status in SubscriptionGate { status } } ?? .unenforced)
  }

  private static func active() -> LicenseStatus {
    .active(
      EntitlementToken(
        version: 1, subject: "lk_test", tier: .pro, features: [], machine: "test",
        issuedAt: Date(), expiresAt: Date().addingTimeInterval(86_400), subscriptionEndsAt: nil,
        identifier: "test", isPerpetual: false))
  }

  @Test("Without a plan a paid tool sends nothing, and says what to tell the person")
  func refused() async throws {
    let harness = Self.harness(LicenseStatus.none)
    let reply = await harness.call("create_poll", Self.poll, caller: Self.sender)
    #expect(reply.isToolError)
    let text = reply.text ?? ""
    #expect(text.contains("subscription"))
    #expect(text.contains(LicenseLinks.purchase))
    #expect(text.contains("Tell the person"))
    #expect(harness.target.sent.isEmpty)
    #expect(harness.records.value.last?.denial == .subscriptionRequired)
  }

  @Test("Somebody who may already have paid is not told to buy it again")
  func alreadyPaid() async throws {
    for status in [LicenseStatus.unverifiable(since: nil), .revoked, .machineMismatch] {
      let reply = await Self.harness(status).call("create_poll", Self.poll, caller: Self.sender)
      #expect(reply.isToolError)
      #expect(reply.text?.contains(LicenseLinks.purchase) == false)
      #expect(reply.text?.contains("Settings, Subscription") == true)
    }
  }

  @Test("With a plan, or a build that cannot check one, it runs")
  func allowed() async throws {
    for status in [Self.active(), nil] {
      let reply = await Self.harness(status).call("create_poll", Self.poll, caller: Self.sender)
      #expect(!reply.isToolError, "\(reply.text ?? "")")
    }
  }

  @Test("A free tool never asks, and the status tool names the paid ones")
  func freeAndReported() async throws {
    let harness = Self.harness(LicenseStatus.none)
    let sent = await harness.call(
      "send_message",
      ["chat_id": .string(MCPHarness.chatA), "text": .string("Hello")],
      caller: Self.sender)
    #expect(!sent.isToolError)
    let status = await harness.call("get_server_status", [:], caller: Self.sender)
    let subscription = status.structured?["subscription"]
    #expect(subscription?["active"] == .bool(false))
    #expect(
      subscription?["tools_needing_one"]?.arrayValue?.contains(.string("create_poll")) == true)
  }
}
