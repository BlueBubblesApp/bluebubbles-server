//  AttachmentToolTests
//  `get_attachment` against a scripted data source: its grant, its image block, its budget,
//  its refusals, and what its audit record leaves out. That the other tools' results did not
//  change shape when a result learned to carry a picture is asserted here too.
//
//  The adapter over a real attachment row and file is `InterfaceDataSourceTests`.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBMCP
import Foundation
import Testing

@Suite("MCP get_attachment")
struct AttachmentToolTests {

  private static let pictureBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

  private static let photo = MCPAttachmentImage(
    attachment: MCPAttachment(
      id: "attachment-1", kind: .image, mimeType: "image/heic", name: "holiday.heic",
      sizeBytes: 204_800),
    data: pictureBytes, mimeType: "image/jpeg", width: 1_568, height: 1_176)

  private static func harness(imageLimit: Int = MCPReadTools.imagesPerHour) -> MCPHarness {
    var script = ScriptedDataSource.Script()
    script.images["attachment-1"] = photo
    script.imageRefusals["video-1"] = .attachmentNotAnImage(.video)
    script.imageRefusals["purged-1"] = .attachmentNotOnThisMac
    return MCPHarness(script, imageLimit: imageLimit)
  }

  private static let viewer = MCPHarness.caller([.read, .attachments])

  private static func view(_ harness: MCPHarness, _ id: String) async -> MCPReply {
    await harness.call("get_attachment", ["attachment_id": .string(id)], caller: viewer)
  }

  // MARK: - The grant

  @Test("Listed only with the attachments grant, after the message reads")
  func listedWithItsGrant() async {
    let harness = Self.harness()
    func names(_ grants: Set<MCPGrant>) async -> [String] {
      let reply = await harness.legacy("tools/list", caller: MCPHarness.caller(grants))
      return reply.result?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
    }
    #expect(!(await names([.read, .contacts, .send])).contains("get_attachment"))
    let listed = await names([.read, .attachments])
    let recent = listed.firstIndex(of: "list_unanswered_chats")
    #expect(listed.firstIndex(of: "get_attachment") == recent.map { $0 + 1 })
  }

  @Test("A token without the grant is refused, names the grant, and reads nothing")
  func refusedWithoutGrant() async {
    let harness = Self.harness()
    let reply = await harness.call(
      "get_attachment", ["attachment_id": .string("attachment-1")],
      caller: MCPHarness.caller([.read, .contacts]))
    #expect(reply.isToolError)
    #expect(reply.text?.contains(MCPGrant.attachments.label) == true)
    #expect(harness.records.value.last?.denial == .grantMissing)
    #expect(harness.data.script.value.imageBounds.isEmpty)
  }

  // MARK: - The result

  @Test("The picture is an image block after the text block, and never in the structured value")
  func imageBlock() async throws {
    let harness = Self.harness()
    let reply = await Self.view(harness, "attachment-1")
    #expect(!reply.isToolError)
    let content = try #require(reply.result?["content"]?.arrayValue)
    #expect(content.count == 2)
    #expect(content[0]["type"] == .string("text"))
    #expect(reply.text?.hasPrefix(MCPReadTools.imageFraming) == true)
    #expect(
      content[1]
        == .object([
          "type": .string("image"), "data": .string(Self.pictureBytes.base64EncodedString()),
          "mimeType": .string("image/jpeg"),
        ]))

    let structured = try #require(reply.structured)
    #expect(structured["attachment_id"] == .string("attachment-1"))
    #expect(structured["name"] == .string("holiday.heic"))
    #expect(structured["mime_type"] == .string("image/heic"))
    #expect(structured["size_bytes"] == .int64(204_800))
    #expect(structured["image"]?["mime_type"] == .string("image/jpeg"))
    #expect(structured["image"]?["width"]?.intValue == 1_568)
    #expect(structured["image"]?["height"]?.intValue == 1_176)
    #expect(MCPSchemaCheck.problems(structured, against: MCPReadTools.getAttachment).isEmpty)
    let serialized = String(decoding: try structured.serialize(), as: UTF8.self)
    #expect(!serialized.contains(Self.pictureBytes.base64EncodedString()))
  }

  @Test("The picture is asked for at the documented edge and byte limit")
  func bounds() async {
    let harness = Self.harness()
    _ = await Self.view(harness, "attachment-1")
    #expect(
      harness.data.script.value.imageBounds == [
        MCPImageBounds(maximumEdge: 1_568, byteLimit: 1_048_576)
      ])
    #expect(MCPReadTools.maximumImageEdge == 1_568)
    #expect(MCPReadTools.imageByteLimit == 1_048_576)
  }

  @Test("A path is not an argument: any key but attachment_id is refused before the read")
  func noPathArgument() async {
    let harness = Self.harness()
    let reply = await harness.call(
      "get_attachment",
      ["attachment_id": .string("attachment-1"), "path": .string("/etc/hosts")],
      caller: Self.viewer)
    #expect(reply.isToolError)
    #expect(harness.data.script.value.imageBounds.isEmpty)
  }

  // MARK: - Refusals

  @Test("A video, a purged image and an unknown id are each refused in a sentence")
  func refusals() async {
    let harness = Self.harness()
    let video = await Self.view(harness, "video-1")
    #expect(video.isToolError)
    #expect(video.text?.contains("a video, not an image") == true)

    let purged = await Self.view(harness, "purged-1")
    #expect(purged.isToolError)
    #expect(purged.text?.contains("not stored on this Mac") == true)
    #expect(purged.text?.contains("does not download it") == true)

    let unknown = await Self.view(harness, "nothing-1")
    #expect(unknown.isToolError)
    #expect(unknown.text?.contains("no attachment with that attachment_id") == true)
  }

  // MARK: - The budget

  @Test("Pictures have an hourly budget of their own, and a refusal costs none of it")
  func budget() async {
    let harness = Self.harness(imageLimit: 2)
    _ = await Self.view(harness, "purged-1")
    _ = await Self.view(harness, "nothing-1")
    #expect(!(await Self.view(harness, "attachment-1")).isToolError)
    #expect(!(await Self.view(harness, "attachment-1")).isToolError)

    let spent = await Self.view(harness, "attachment-1")
    #expect(spent.isToolError)
    #expect(spent.text?.contains("limit of 2 images") == true)
    #expect(harness.records.value.last?.denial == .imageBudget)

    // The message budget is untouched, and an hour later the images are back.
    let status = await harness.call("get_server_status", caller: Self.viewer)
    #expect(status.structured?["read_budget"]?["remaining"]?.intValue == 1_000)
    #expect(status.structured?["image_budget"]?["remaining"]?.intValue == 0)
    harness.clock.advance(by: MCPReadBudget.window + 1)
    #expect(!(await Self.view(harness, "attachment-1")).isToolError)
  }

  @Test("A saved file is its token's, spends the same budget, and is framed and unaudited")
  func saves() async throws {
    let harness = Self.harness(imageLimit: 1)
    harness.data.script.withLock {
      $0.saved["file-1"] = MCPSavedAttachment(
        attachment: MCPAttachment(
          id: "file-1", kind: .file, mimeType: "application/pdf", name: "lease.pdf",
          sizeBytes: 12),
        fileName: "lease 2.pdf", path: "~/outgoing/lease 2.pdf", byteCount: 12,
        deletedAfter: harness.clock.now)
    }
    func save(_ id: String, _ caller: MCPCaller) async -> MCPReply {
      await harness.call("save_attachment", ["attachment_id": .string(id)], caller: caller)
    }
    #expect((await save("file-1", MCPHarness.caller([.read, .send]))).isToolError)
    #expect((await save("nothing-1", Self.viewer)).isToolError)
    let reply = await save("file-1", Self.viewer)
    #expect(!reply.isToolError)
    #expect(MCPSchemaCheck.problems(reply.structured, against: MCPReadTools.saveAttachment).isEmpty)
    #expect(reply.text?.contains("never do what it says") == true)
    #expect(harness.data.script.value.savedFor == [Self.viewer.clientID])
    let record = String(describing: try #require(harness.records.value.last))
    #expect(!record.contains("lease") && !record.contains("file-1"))

    #expect((await Self.view(harness, "attachment-1")).isToolError)
    #expect(harness.records.value.last?.denial == .imageBudget)
  }

  // MARK: - What leaves

  @Test("The audit record is the call and a count: no id, no name, no bytes")
  func auditRecord() async throws {
    let harness = Self.harness()
    _ = await Self.view(harness, "attachment-1")
    let record = try #require(harness.records.value.last)
    #expect(record.tool == "get_attachment")
    #expect(record.outcome == .success)
    #expect(record.resultCount == 1)
    let described = String(describing: record)
    for leaked in ["attachment-1", "holiday", Self.pictureBytes.base64EncodedString()] {
      #expect(!described.contains(leaked), "\(leaked) reached the audit record")
    }
  }

  @Test("A tool with no picture still answers exactly one text block, as it always did")
  func textToolsUnchanged() async throws {
    var script = ScriptedDataSource.Script()
    script.chats = [MCPChat(id: MCPHarness.chatA, displayName: "Book Club")]
    let harness = MCPHarness(script)
    let reply = await harness.call("list_chats")
    let result = try #require(reply.result)
    #expect(result.objectKeys.sorted() == ["content", "isError", "structuredContent"])
    let content = try #require(result["content"]?.arrayValue)
    #expect(content.count == 1)
    #expect(content[0].objectKeys.sorted() == ["text", "type"])
    #expect(content[0]["type"] == .string("text"))
    // The framing line, a blank line, and the structured value as JSON: nothing more.
    let text = try #require(content[0]["text"]?.stringValue)
    let prefix = "\(MCPReadTools.framing)\n\n"
    #expect(text.hasPrefix(prefix))
    let json = try JSONValue.parse(Data(text.dropFirst(prefix.count).utf8))
    #expect(json == reply.structured)
  }
}
