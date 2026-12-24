//  AttachmentChunkTests
//  `POST /message/attachment/chunk` takes the reference's request, through the real handler.
//
//  The route's handler read JSON (`attachmentChunkData` in base64, `attachmentName`, `index`)
//  while its validation applied the reference's rule set (`name`, `chunkIndex`,
//  `totalChunks`), so no request could satisfy both, and the reference's own request — the
//  multipart form the recorded fixture holds — failed in the handler. `SendShapeTests`
//  compared the RESPONSE and so could not see it. These drive the REQUEST.
//
//  No send reaches Messages: the helper here refuses every call, and so does the AppleScript
//  runner, so the completing request is followed exactly as far as Messages and stopped
//  there. Both record the file they were handed, because the recorded request says
//  `method: apple-script` and is obeyed, while the hand-built forms name no method and go
//  to the connected helper.

import BBAppleScript
import BBCore
import BBHTTPAPI
import BBMedia
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Logging
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Attachment chunk route")
struct AttachmentChunkTests {

  static let fixture = "post_api_v1_message_attachment_chunk-5baa61-200.json"
  static let transfer = "fixture-chunk-transfer"

  // MARK: - Harness

  private struct Host: InterfaceProviding, UploadStoring, SendDeduplicating {
    let uploads: UploadStore
    let built: ServerInterfaces?
    /// Every file a send handed to Messages: its name and its bytes.
    let handedToMessages: Locked<[(name: String, bytes: Data)]>
    let sendCache = SendCache()
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// Interfaces whose every route to Messages refuses. `FailingPrivateAPI` reports itself
  /// connected, so a send with no `method` takes the helper and is refused there; one that
  /// says `apple-script` reaches the runner and is refused there. The attachment either
  /// hands over is recorded in `handed` first, because the joined file is deleted once the
  /// send ends and the copy staged for Messages is then all that is left of it.
  private static func refusingInterfaces(
    recording handed: Locked<[(name: String, bytes: Data)]>
  ) throws -> ServerInterfaces {
    let repository = try InterfaceFixtures.chatDatabase()
    let serializer = InterfaceFixtures.serializer
    var helper = FailingPrivateAPI()
    let refusal = helper.error
    helper.onSendAttachment = { request in
      let file = URL(fileURLWithPath: request.filePath)
      let bytes = try Data(contentsOf: file)
      handed.withLock { $0.append((file.lastPathComponent, bytes)) }
      throw refusal
    }
    return ServerInterfaces(
      message: MessageInterfaces(
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        privateAPI: helper,
        staging: InterfaceFixtures.staging,
        appleScript: AppleScriptMessageSender(runner: FileRecordingRunner(handed: handed))),
      chat: ChatInterface(
        subscription: .unenforced, chatDatabase: repository, serializer: serializer,
        appleScript: InterfaceFixtures.noSender),
      handle: HandleInterface(chatDatabase: repository),
      attachment: AttachmentInterface(chatDatabase: repository))
  }

  private func host(sending: Bool = false) throws -> Host {
    let handed = Locked<[(name: String, bytes: Data)]>([])
    return Host(
      uploads: UploadStore(
        directory: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-chunks-\(UUID().uuidString)")),
      built: sending ? try Self.refusingInterfaces(recording: handed) : nil,
      handedToMessages: handed)
  }

  private func run(_ request: APIRequestContext, on host: Host) async throws -> RouteResult {
    var registry = HandlerRegistry()
    UploadHandlers.register(into: &registry, context: host)
    let handler = try #require(registry.handler(for: .messageSendAttachmentChunk))
    return try await handler(request)
  }

  /// A chunk request in the reference's shape: text fields, then the slice under `chunk`.
  private func form(
    index: Int, total: Int, complete: Bool, chunk: Data? = Data("slice".utf8),
    name: String = "clip.mov"
  ) -> APIRequestContext {
    let boundary = "bb-chunk-boundary"
    var body = Data()
    for (field, value) in [
      ("attachmentGuid", Self.transfer), ("chatGuid", "any;-;person@example.com"),
      ("name", name), ("chunkIndex", "\(index)"), ("totalChunks", "\(total)"),
      ("isComplete", complete ? "true" : "false"),
    ] {
      body.append(
        Data(
          "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n"
            .utf8))
    }
    if let chunk {
      body.append(
        Data(
          ("--\(boundary)\r\nContent-Disposition: form-data; name=\"chunk\"; "
            + "filename=\"blob\"\r\nContent-Type: application/octet-stream\r\n\r\n").utf8))
      body.append(chunk)
      body.append(Data("\r\n".utf8))
    }
    body.append(Data("--\(boundary)--\r\n".utf8))
    return APIRequestContext(
      method: .post, path: "/api/v1/message/attachment/chunk",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"], body: body)
  }

  /// The recorded request, exactly as the reference received it.
  private func recordedRequest() throws -> APIRequestContext {
    let recorded = try JSONValue.parse(
      try Data(contentsOf: Repository.url("Fixtures/http/\(Self.fixture)")))
    let request = try #require(recorded["request"])
    return APIRequestContext(
      method: .post, path: "/api/v1/message/attachment/chunk",
      headers: ["Content-Type": try #require(request["headers"]?["content-type"]?.stringValue)],
      body: Data(try #require(request["body"]?["value"]?.stringValue).utf8))
  }

  /// The joined files still in the store, outside any transfer's slices. A send deletes
  /// the file it joined however it ends, so this is empty after every completing request.
  private func joinedFilesLeft(in uploads: UploadStore) throws -> [URL] {
    let manager = FileManager.default
    return try manager.contentsOfDirectory(at: uploads.directory, includingPropertiesForKeys: nil)
      .filter { !$0.lastPathComponent.hasPrefix("chunks-") }
      .flatMap { try manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
  }

  /// The names of the files the sends handed to Messages, in order.
  private func handedNames(_ host: Host) -> [String] {
    host.handedToMessages.withLock { $0.map(\.name) }
  }

  private func rendered(_ error: any Error) throws -> (status: Int, envelope: JSONValue) {
    let (status, envelope) = ErrorRenderer.render(error, logger: Logger(label: "test"))
    return (status, try JSONValue.parse(try envelope.encoded()))
  }

  // MARK: - The recorded request

  @Test("The recorded request reads as the reference's fields and slice")
  func recordedRequestParses() throws {
    let (values, chunk) = try UploadHandlers.chunkRequest(try recordedRequest())
    #expect(values.string("name") == "fixture.png")
    #expect(values.string("attachmentGuid")?.hasPrefix("fixture-chunk-") == true)
    #expect(try ChunkedAttachmentUpload.Chunk.number("chunkIndex", in: values) == 0)
    #expect(try ChunkedAttachmentUpload.Chunk.number("totalChunks", in: values) == 1)
    #expect(values.truthy("isComplete"))
    #expect(chunk?.isEmpty == false, "the slice is the `chunk` part")
  }

  @Test("The recorded request is stored, assembled under `name`, and sent as it asks")
  func recordedRequestReachesTheSend() async throws {
    let host = try host(sending: true)
    // Refused by AppleScript, which is the point: the reference's request says
    // `method: apple-script`, and the helper is connected.
    let error = await #expect(throws: (any Error).self) {
      _ = try await run(try recordedRequest(), on: host)
    }
    let (status, envelope) = try rendered(try #require(error))
    #expect(status == 500)
    #expect(envelope["error"]?["type"]?.stringValue == "iMessage Error")
    #expect(envelope["error"]?["message"]?.stringValue?.contains("Missing chunks") == false)

    #expect(handedNames(host) == ["fixture.png"])
    #expect(try joinedFilesLeft(in: host.uploads).isEmpty, "the joined file outlived its send")
  }

  // MARK: - Slices before the last

  @Test("The completing send is matched under the transfer id, as the attachment route's is")
  func completingSendCarriesTheTransferAsTempGUID() throws {
    // `tempGUID` is what makes `SentMessages.announceMatch` publish the row as a
    // `new-message` carrying `tempGuid`; `SendHydrationTests` holds that half. This holds the
    // handler's half: the chunk route names the transfer, or no match is ever published.
    let (values, _) = try UploadHandlers.chunkRequest(
      form(index: 0, total: 1, complete: true))
    let request = try MessageSender.SendAttachmentRequest.chunk(
      v1: values, chatGUID: "any;-;person@example.com", filePath: "/tmp/clip.mov",
      transferID: Self.transfer)
    #expect(request.tempGUID == Self.transfer)
    // And through a promotion to multipart, which a reply or a subject forces.
    let promoted = try MessageSender.SendAttachmentRequest.chunk(
      v1: RequestValues(
        .object(["selectedMessageGuid": .string("00000000-0000-0000-0000-000000000001")])),
      chatGUID: "any;-;person@example.com", filePath: "/tmp/clip.mov",
      transferID: Self.transfer)
    #expect(promoted.asMultipart.tempGUID == Self.transfer)
  }

  @Test("A slice that does not complete answers with the reference's keys and message")
  func intermediateSlice() async throws {
    // No interfaces: storing a slice must not need chat.db or Messages.
    let result = try await run(form(index: 1, total: 3, complete: false), on: try host())
    guard case .data(let data?, _, let message) = result else {
      Issue.record("expected data, got \(result)")
      return
    }
    #expect(
      data
        == .object([
          "attachmentGuid": .string(Self.transfer), "chunkIndex": .int(1),
          "totalChunks": .int(3), "remainingChunks": .int(1),
        ]))
    #expect(message == "Chunk 1/2 uploaded successfully.")
  }

  @Test("Slices may arrive in any order and are joined by index")
  func outOfOrderSlices() async throws {
    let host = try host(sending: true)
    for index in [2, 0] {
      _ = try await run(
        form(index: index, total: 3, complete: false, chunk: Data("\(index)".utf8)), on: host)
    }
    // The last INDEX arrived first; only `isComplete` sends, on whichever slice carries it.
    _ = try? await run(form(index: 1, total: 3, complete: true, chunk: Data("1".utf8)), on: host)

    #expect(handedNames(host) == ["clip.mov"])
    #expect(host.handedToMessages.withLock { $0.first?.bytes } == Data("012".utf8))
  }

  @Test("A completing request whose send fails can be retried and finds every slice")
  func failedSendKeepsTheSlices() async throws {
    let host = try host(sending: true)
    _ = try await run(form(index: 0, total: 2, complete: false), on: host)
    for _ in 0..<2 {
      let error = await #expect(throws: (any Error).self) {
        _ = try await run(form(index: 1, total: 2, complete: true), on: host)
      }
      // The send's refusal both times; never "Missing chunks", which is what deleting the
      // slices before the send had worked would have produced on the retry.
      let (_, envelope) = try rendered(try #require(error))
      #expect(envelope["error"]?["message"]?.stringValue?.contains("Missing chunks") == false)
    }
    // Joined again for the retry, and each joined file deleted when its send ended.
    #expect(handedNames(host) == ["clip.mov", "clip.mov"])
    #expect(try joinedFilesLeft(in: host.uploads).isEmpty)
  }

  @Test("A slice is stored under the sanitized `name` the transfer gives")
  func nameIsSanitized() async throws {
    let host = try host(sending: true)
    _ = try? await run(
      form(index: 0, total: 1, complete: true, name: #"C:\Users\someone\clip.mov"#), on: host)
    #expect(handedNames(host) == ["clip.mov"])
  }

  // MARK: - Refusals, in the reference's words

  @Test("Completing a transfer with a slice missing is the reference's 500")
  func missingSlice() async throws {
    let host = try host(sending: true)
    let error = await #expect(throws: (any Error).self) {
      _ = try await run(form(index: 1, total: 2, complete: true), on: host)
    }
    let (status, envelope) = try rendered(try #require(error))
    #expect(status == 500)
    #expect(envelope["message"]?.stringValue == "Attachment Chunk Send Error")
    #expect(envelope["error"]?["type"]?.stringValue == "iMessage Error")
    #expect(
      envelope["error"]?["message"]?.stringValue
        == "Missing chunks. Expected 2 chunks, but found 1.")
  }

  @Test("No slice, an empty slice and a JSON body are each the validator's one refusal")
  func noSlice() async throws {
    let json = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment/chunk",
      headers: ["Content-Type": "application/json"],
      body: Data(#"{"attachmentGuid":"t","name":"x.png","chunkIndex":0,"totalChunks":1}"#.utf8))
    for request in [
      form(index: 0, total: 1, complete: false, chunk: nil),
      form(index: 0, total: 1, complete: false, chunk: Data()),
      json,
    ] {
      // `InterfaceError.invalidRequest`, which renders as the 400 the handler's `BadRequest`
      // did; `RequestMapperRefusalTests` holds the envelope.
      let error = await #expect(throws: InterfaceError.self) {
        _ = try await run(request, on: try host())
      }
      #expect(error == .invalidRequest(ReferenceMessages.chunkNotProvided))
    }
  }

  @Test("An index at or past the total is refused before anything is stored")
  func indexPastTheEnd() async throws {
    let host = try host()
    let error = await #expect(throws: InterfaceError.self) {
      _ = try await run(form(index: 2, total: 2, complete: false), on: host)
    }
    #expect(error == .invalidRequest(ReferenceMessages.chunkIndexOutOfRange))
    #expect(!FileManager.default.fileExists(atPath: host.uploads.directory.path))
  }
}

/// An AppleScript runner that records the file a send hands it, then refuses, as Messages
/// refusing the script would.
private struct FileRecordingRunner: AppleScriptRunning {
  let handed: Locked<[(name: String, bytes: Data)]>

  func run(
    key: String, source: String, handler: String,
    arguments: [AppleScriptValue], target: String, timeout: Duration
  ) async throws -> String? {
    for case .path(let path) in arguments {
      let file = URL(fileURLWithPath: path)
      let bytes = try Data(contentsOf: file)
      handed.withLock { $0.append((file.lastPathComponent, bytes)) }
    }
    throw AppleScriptError.executionFailed(number: -1, message: "recorded")
  }
}
