//  AttachmentDownloadTests
//  `AttachmentInterface.download`, without HTTP: which file is served, under what name and
//  type, and the order the route refuses in.
//
//  The order is the part a refactor breaks without noticing. The route finds the row and
//  resolves its file BEFORE it reads `quality`, `width` and `height`, so an unknown GUID is a
//  404 whatever the query says; the options are handed in as a closure for exactly that, and
//  these tests count its calls.

import BBCore
import BBIMessage
import BBInterfaces
import BBMedia
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("Attachment download")
struct AttachmentDownloadTests {
  @Test("An unknown GUID is the reference's 404, and the options are never read")
  func unknownAttachment() async throws {
    let attachments = AttachmentInterface(
      chatDatabase: try InterfaceFixtures.attachment(guid: "attachment-1", filename: "/tmp/x"))
    let asked = Locked(0)
    await #expect(throws: InterfaceError.notFound(ReferenceMessages.attachmentNotFound)) {
      _ = try await attachments.download(guid: "attachment-2") {
        asked.withLock { $0 += 1 }
        return AttachmentInterface.DownloadOptions()
      }
    }
    #expect(asked.value == 0)
  }

  @Test("A row whose file is gone is refused before the options are read")
  func missingFile() async throws {
    let gone = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-download-gone-\(UUID().uuidString).txt").path
    let attachments = AttachmentInterface(
      chatDatabase: try InterfaceFixtures.attachment(guid: "attachment-1", filename: gone))
    let asked = Locked(0)
    await #expect(throws: InterfaceError.self) {
      _ = try await attachments.download(guid: "attachment-1") {
        asked.withLock { $0 += 1 }
        return AttachmentInterface.DownloadOptions()
      }
    }
    #expect(asked.value == 0)
  }

  @Test("The stored file is served as stored when the original is asked for")
  func originalIsServedAsStored() async throws {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-download-\(UUID().uuidString).txt")
    try Data("BB test download".utf8).write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    let attachments = AttachmentInterface(
      chatDatabase: try InterfaceFixtures.attachment(guid: "attachment-1", filename: file.path))
    let row = try #require(try await attachments.find(guid: "attachment-1"))
    let asked = Locked(0)

    let served = try await attachments.download(guid: "attachment-1") {
      asked.withLock { $0 += 1 }
      return AttachmentInterface.DownloadOptions(original: true)
    }

    #expect(asked.value == 1)
    #expect(served.path == file.path)
    // No conversion, so the stored name, which this row does not record.
    #expect(served.filename == nil)
    #expect(served.contentType == AttachmentMetadataReader.effectiveMimeType(for: row))
    #expect(
      try await attachments.download(
        guid: "attachment-1", options: AttachmentInterface.DownloadOptions(original: true))
        == served)
  }
}
