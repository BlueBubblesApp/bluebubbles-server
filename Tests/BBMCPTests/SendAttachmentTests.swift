//  SendAttachmentTests
//  `send_attachment`: a file goes out under the rules a text does, is named and never
//  located, and does not come back to its sender as a new message.
//
//  Which files the folder gives up is `OutgoingFilesTests`.

import BBCore
import BBInterfaces
import Foundation
import Testing

@testable import BBMCP

@Suite("MCP send_attachment")
struct SendAttachmentTests {

  private static let sender = MCPHarness.caller([.read, .send])

  private static func harness(_ settings: SendSettings = SendSettings()) -> MCPHarness {
    var target = ScriptedSendTarget.Script(chats: [MCPHarness.chatA: 1, MCPHarness.chatB: 2])
    target.files = ["menu.pdf": file("menu.pdf")]
    return MCPHarness(sending: settings, target: target)
  }

  private static func file(_ name: String, bytes: Int = 10) -> OutgoingFiles.File {
    OutgoingFiles.File(
      name: name, byteCount: bytes, modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
  }

  private static func send(
    _ harness: MCPHarness, _ name: String = "menu.pdf", to chat: String = MCPHarness.chatA,
    requestID: String? = nil, caller: MCPCaller = sender
  ) async -> MCPReply {
    var arguments: [String: JSONValue] = ["chat_id": .string(chat), "file_name": .string(name)]
    if let requestID { arguments["client_request_id"] = .string(requestID) }
    return await harness.call("send_attachment", arguments, caller: caller)
  }

  @Test("A file in the folder is sent and announced")
  func sends() async {
    let harness = Self.harness()
    let reply = await Self.send(harness)
    #expect(!reply.isToolError)
    #expect(harness.target.sent == [.init(chatID: MCPHarness.chatA, content: "menu.pdf")])
    #expect(
      MCPSchemaCheck.problems(reply.structured, against: MCPSendTools.sendAttachment).isEmpty)
    #expect(harness.sending.value.notices.map(\.tool) == ["send_attachment"])
  }

  @Test("A name that is no file there is refused, and the refusal names the folder")
  func missing() async {
    let harness = Self.harness()
    let reply = await Self.send(harness, "/etc/passwd")
    #expect(reply.isToolError)
    #expect(reply.text?.contains("~/outgoing") == true)
    #expect(harness.target.sent.isEmpty)
    #expect(harness.sending.value.refusals.map(\.reason) == [.contentRefused])
  }

  @Test("The grant, the switch and the hourly limit hold for a file as for a text")
  func rules() async {
    let reader = Self.harness()
    let unGranted = await Self.send(reader, caller: MCPHarness.caller([.read]))
    #expect(unGranted.isToolError && reader.target.sent.isEmpty)
    let off = Self.harness(SendSettings(allowSending: false))
    #expect((await Self.send(off)).isToolError && off.target.sent.isEmpty)
    let harness = Self.harness()
    #expect(!(await Self.send(harness)).isToolError)
    #expect((await Self.send(harness)).isToolError, "sent twice inside the gap")
    #expect(harness.target.sent.count == 1)
  }

  @Test("A retry sends nothing, though the file has changed or gone since")
  func retries() async {
    let harness = Self.harness()
    #expect(!(await Self.send(harness, requestID: "r")).isToolError)
    #expect(
      (await Self.send(harness, requestID: "r")).structured?["duplicate"] == .bool(true))
    harness.target.script.withLock { $0.files["menu.pdf"] = Self.file("menu.pdf", bytes: 11) }
    #expect(
      (await Self.send(harness, requestID: "r")).structured?["duplicate"] == .bool(true))
    harness.target.script.withLock { $0.files = [:] }
    #expect(
      (await Self.send(harness, requestID: "r")).structured?["duplicate"] == .bool(true))
    #expect(harness.target.sent.count == 1)
  }

  @Test("The folder is reported only to a token that can send")
  func folder() async {
    let harness = Self.harness()
    let sending = await harness.call("get_server_status", [:], caller: Self.sender)
    #expect(sending.structured?["attachment_folder"] == .string("~/outgoing"))
    let reading = await harness.call(
      "get_server_status", [:], caller: MCPHarness.caller([.read]))
    #expect(reading.structured?["attachment_folder"] == .null)
    let viewing = await harness.call(
      "get_server_status", [:], caller: MCPHarness.caller([.read, .attachments]))
    #expect(viewing.structured?["attachment_folder"] == .string("~/outgoing"))
  }

  @Test("A file saved for one token is no file at all to another")
  func savedForAnother() async {
    for (owner, isSent) in [(Self.sender.clientID, true), ("another-token", false)] {
      let harness = Self.harness()
      harness.target.script.withLock {
        $0.files["menu.pdf"] = OutgoingFiles.File(
          name: "menu.pdf", byteCount: 10, modifiedAt: Date(), savedFor: owner)
      }
      let reply = await Self.send(harness)
      #expect(reply.isToolError != isSent)
      #expect(harness.target.sent.isEmpty != isSent)
      if !isSent {
        let missing = await Self.send(harness, "gone.pdf")
        #expect(
          reply.text == missing.text?.replacingOccurrences(of: "gone.pdf", with: "menu.pdf"))
      }
    }
  }

  @Test("Neither copy of a file an assistant sent to its owner is reported as new")
  func isNoEvent() async throws {
    let clock = ManualClock()
    let log = MCPEventLog(clock: clock)
    _ = try await log.following(MCPExpectedSend(text: "", chatRow: 1)) {
      MCPSentMessage(id: nil, sentAt: nil)
    }
    for (id, fromMe) in [("sent", true), ("received", false), ("person", true)] {
      clock.advance(by: 1)
      await log.record(
        MCPArrival(
          messageID: id, chatRow: 1, isFromMe: fromMe, isWithSelf: true, text: "\u{FFFC}",
          hasAttachments: true, sentAt: clock.now))
    }
    #expect(await log.slice(after: log.cursor(at: 0)).entries.map(\.messageID) == ["person"])
  }
}
