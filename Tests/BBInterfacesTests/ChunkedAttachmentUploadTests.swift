//  ChunkedAttachmentUploadTests
//  A chunked transfer through `ChunkedAttachmentUpload`, without HTTP: each request read and
//  refused in the route's order, slices stored in any order, and the slices KEPT whenever the
//  completing request fails, so a retry of it finds the transfer whole.
//
//  The send is refused by `FailingPrivateAPI`, which reports itself connected so the send
//  takes the helper and is refused there; the failing script runner guards a fall back to
//  AppleScript. A send that succeeds waits for its row in chat.db, which a fixture cannot
//  produce, so the discard after a good send is held by the order of the code and by the
//  route-level `AttachmentChunkTests`.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAppleScript
import BBCore
import BBMedia
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBInterfaces

@Suite("Chunked attachment upload")
struct ChunkedAttachmentUploadTests {

  static let transfer = "chunk-transfer-under-test"

  private static func store() -> UploadStore {
    UploadStore(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-chunked-\(UUID().uuidString)"))
  }

  /// A request's fields as a form carries them: strings, coerced by the typed reads.
  private static func values(
    index: Int, total: Int, complete: Bool, extra: [String: String] = [:]
  ) -> RequestValues {
    var fields: [String: JSONValue] = [
      "attachmentGuid": .string(transfer), "name": .string("clip.bin"),
      "chunkIndex": .string("\(index)"), "totalChunks": .string("\(total)"),
      "isComplete": .string(complete ? "true" : "false"),
    ]
    for (key, value) in extra { fields[key] = .string(value) }
    return RequestValues(.object(fields), coercingStrings: true)
  }

  private static func chunk(
    index: Int, total: Int, complete: Bool, extra: [String: String] = [:]
  ) throws -> ChunkedAttachmentUpload.Chunk {
    try ChunkedAttachmentUpload.Chunk(
      v1: values(index: index, total: total, complete: complete, extra: extra),
      bytes: .data(Data("slice \(index)".utf8)))
  }

  private static func refusingSender() throws -> MessageSender {
    MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer, privateAPI: FailingPrivateAPI(),
      staging: InterfaceFixtures.staging,
      appleScript: AppleScriptMessageSender(runner: FailingScriptRunner())
    ).sender
  }

  // MARK: - Reading a request

  @Test("A request is refused in the route's order: the slice, the fields, then the index")
  func refusalsComeInOrder() throws {
    let whole = Self.values(index: 0, total: 1, complete: false)

    let missing = #expect(throws: InterfaceError.self) {
      _ = try ChunkedAttachmentUpload.Chunk(v1: whole, bytes: nil)
    }
    #expect(missing == .invalidRequest(ReferenceMessages.chunkNotProvided))
    let empty = #expect(throws: InterfaceError.self) {
      _ = try ChunkedAttachmentUpload.Chunk(v1: whole, bytes: .data(Data()))
    }
    #expect(empty == .invalidRequest(ReferenceMessages.chunkNotProvided))

    // An empty slice is refused before a missing transfer id is noticed.
    #expect(throws: InterfaceError.invalidRequest(ReferenceMessages.chunkNotProvided)) {
      _ = try ChunkedAttachmentUpload.Chunk(v1: RequestValues(.object([:])), bytes: nil)
    }
    #expect(throws: InterfaceError.self) {
      _ = try ChunkedAttachmentUpload.Chunk(
        v1: RequestValues(.object([:])), bytes: .data(Data("x".utf8)))
    }

    let outOfRange = #expect(throws: InterfaceError.self) {
      _ = try Self.chunk(index: 2, total: 2, complete: false)
    }
    #expect(outOfRange == .invalidRequest(ReferenceMessages.chunkIndexOutOfRange))
  }

  @Test("An index the validator passes as a fraction is truncated, as `parseInt` reads it")
  func fractionalIndexTruncates() throws {
    let values = RequestValues(
      .object([
        "attachmentGuid": .string(Self.transfer), "name": .string("clip.bin"),
        "chunkIndex": .string("1.5"), "totalChunks": .string("3"),
      ]), coercingStrings: true)
    let chunk = try ChunkedAttachmentUpload.Chunk(v1: values, bytes: .data(Data("x".utf8)))
    #expect(chunk.index == 1)
    #expect(chunk.total == 3)
  }

  // MARK: - Storing

  @Test("Each slice is stored and answered with what remains; only `isComplete` completes")
  func slicesAreReceipted() throws {
    let uploads = ChunkedAttachmentUpload(uploads: Self.store())

    let first = try uploads.receive(try Self.chunk(index: 2, total: 3, complete: false))
    #expect(first == .init(transferID: Self.transfer, index: 2, total: 3, isComplete: false))
    #expect(first.remaining == 0)
    #expect(
      ChunkedAttachmentUpload.serialize(first)
        == .object([
          "attachmentGuid": .string(Self.transfer), "chunkIndex": .int(2),
          "totalChunks": .int(3), "remainingChunks": .int(0),
        ]))
    #expect(ChunkedAttachmentUpload.message(for: first) == "Chunk 2/2 uploaded successfully.")

    // The last index is not the signal; the flag is.
    let last = try uploads.receive(try Self.chunk(index: 0, total: 3, complete: true))
    #expect(last.isComplete)
  }

  // MARK: - Completing

  @Test("A transfer with a slice missing is refused, and keeps the slices it has")
  func missingSliceKeepsTheRest() async throws {
    let store = Self.store()
    let uploads = ChunkedAttachmentUpload(uploads: store)
    _ = try uploads.receive(try Self.chunk(index: 0, total: 3, complete: false))
    let last = try Self.chunk(
      index: 2, total: 3, complete: true, extra: ["chatGuid": "any;-;someone@example.com"])
    _ = try uploads.receive(last)

    let error = await #expect(throws: UploadError.self) {
      _ = try await uploads.send(last, through: try Self.refusingSender())
    }
    #expect(error == .missingChunks(expected: 3, found: 2))

    // The slice that was missing arrives, and the retry finds the transfer whole.
    _ = try uploads.receive(try Self.chunk(index: 1, total: 3, complete: false))
    #expect(
      try store.assembleChunks(transfer: Self.transfer, expecting: 3, named: "clip.bin")
        .hasSuffix("clip.bin"))
  }

  @Test("A send Messages refuses keeps every slice, so retrying the request can send")
  func refusedSendKeepsTheSlices() async throws {
    let store = Self.store()
    let uploads = ChunkedAttachmentUpload(uploads: store)
    _ = try uploads.receive(try Self.chunk(index: 0, total: 2, complete: false))
    let last = try Self.chunk(
      index: 1, total: 2, complete: true, extra: ["chatGuid": "any;-;someone@example.com"])
    _ = try uploads.receive(last)

    await #expect(throws: InterfaceError.self) {
      _ = try await uploads.send(last, through: try Self.refusingSender())
    }
    // Still whole: the retry would not be told "Missing chunks".
    let joined = try store.assembleChunks(transfer: Self.transfer, expecting: 2, named: "c.bin")
    #expect(try Data(contentsOf: URL(fileURLWithPath: joined)) == Data("slice 0slice 1".utf8))
  }

  @Test("The completing request must name its chat, and is refused before joining")
  func completingRequestNeedsAChat() async throws {
    let uploads = ChunkedAttachmentUpload(uploads: Self.store())
    let last = try Self.chunk(index: 0, total: 1, complete: true)
    _ = try uploads.receive(last)

    await #expect(throws: InterfaceError.self) {
      _ = try await uploads.send(last, through: try Self.refusingSender())
    }
  }
}
