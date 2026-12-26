//  StickerSendTests
//  The sticker route claims its `tempGuid` the way every other send does.
//
//  A sticker carries a file and holds its response until the row is written, so it is the
//  send a client is likeliest to time out on and repeat, and a repeat places a second
//  sticker in a real conversation. `SendCacheTests` holds what a claim is; this holds that
//  the route takes one, and gives it back when the send fails so the retry is not refused.
//  What the interface does with the `tempGuid` once the send succeeds is in
//  `SendHydrationTests`.

import BBAppleScript
import BBContacts
import BBCore
import BBHTTPAPI
import BBMedia
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Sticker send route")
struct StickerSendTests {

  private static let tempGUID = "fixture-sticker-temp"

  private struct Host: InterfaceProviding, UploadStoring, SendDeduplicating {
    let uploads: UploadStore
    let built: ServerInterfaces
    let sendCache = SendCache()
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// Interfaces whose helper refuses everything, over a database with no rows: the send
  /// never leaves this process whichever check stops it.
  private func host() throws -> Host {
    let repository = try InterfaceFixtures.chatDatabase()
    let serializer = InterfaceFixtures.serializer
    return Host(
      uploads: UploadStore(
        directory: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-sticker-send-\(UUID().uuidString)")),
      built: ServerInterfaces(
        message: MessageInterfaces(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          privateAPI: FailingPrivateAPI(),
          staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender),
        chat: ChatInterface(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          appleScript: InterfaceFixtures.noSender),
        handle: HandleInterface(chatDatabase: repository),
        attachment: AttachmentInterface(chatDatabase: repository)))
  }

  private func run(on host: Host) async throws -> RouteResult {
    var registry = HandlerRegistry()
    WriteHandlers.registerMutation(into: &registry, context: host)
    let handler = try #require(registry.handler(for: .messageSendSticker))
    let boundary = "bb-sticker-boundary"
    var body = ""
    for (field, value) in [
      ("chatGuid", "any;-;someone@example.com"),
      ("selectedMessageGuid", "00000000-0000-0000-0000-000000000001"),
      ("tempGuid", Self.tempGUID),
    ] {
      body +=
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n"
    }
    body +=
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"attachment\"; "
      + "filename=\"sticker.png\"\r\nContent-Type: image/png\r\n\r\nBB test\r\n--\(boundary)--\r\n"
    return try await handler(
      APIRequestContext(
        method: .post, path: "/api/v2/message/sticker",
        headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
        body: Data(body.utf8)))
  }

  @Test("A sticker under another send's tempGuid still in flight is refused, in its words")
  func duplicateInFlightIsRefused() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    // The first send, still waiting on its row.
    #expect(await host.sendCache.holdInFlight(Self.tempGUID))

    let error = await #expect(throws: BadRequest.self) { _ = try await run(on: host) }
    #expect(
      error?.errorMessage
        == "Message is already queued to be sent (Temp GUID: \(Self.tempGUID))!")
  }

  @Test("A sticker send that fails gives its tempGuid back, so the retry is not refused")
  func failedSendReleasesTheClaim() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }

    await #expect(throws: (any Error).self) { _ = try await run(on: host) }
    // Not the duplicate refusal: the route got past its claim and failed at the send.
    #expect(await host.sendCache.holdInFlight(Self.tempGUID))
  }

  /// The sticker image came in the form, so it is the send's alone: Messages sends from the
  /// copy staged in its own container, and a retry uploads the image again.
  @Test("A sticker image that came in the form is not left in the upload store")
  func formImageIsDiscarded() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    await #expect(throws: (any Error).self) { _ = try await run(on: host) }
    let left = (try? FileManager.default.contentsOfDirectory(atPath: host.uploads.directory.path))
    #expect(left?.isEmpty ?? true, "the sticker image outlived its send: \(left ?? [])")
  }
}
