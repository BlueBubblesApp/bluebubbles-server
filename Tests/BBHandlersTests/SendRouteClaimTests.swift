//  SendRouteClaimTests
//  Every route that takes a `tempGuid` claims it, so a retry waits or is answered instead of
//  sending twice.
//
//  A send holds its response until its row appears, long enough for a client to time out and
//  retry. `SendCacheTests` holds what a claim is; this holds that every send route takes one,
//  through `WriteHandlers.send(claiming:on:interfaces:reply:_:)`. Send Later is the route
//  that echoed a `tempGuid` and claimed nothing. The sticker and chunk routes have suites of
//  their own (`StickerSendTests`, `AttachmentChunkTests`).
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAppleScript
import BBContacts
import BBCore
import BBHTTPAPI
import BBMedia
import BBPersistence
import BBTestCore
import BBTestSupport
import Foundation
import GRDB
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Send route claims")
struct SendRouteClaimTests {

  private static let tempGUID = "temp-claim-0001"
  private static let chat = "any;-;someone@example.com"
  private static let target = "00000000-0000-0000-0000-000000000001"

  private struct Host: InterfaceProviding, UploadStoring, SendDeduplicating {
    let uploads: UploadStore
    let built: ServerInterfaces
    let sendCache = SendCache()
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// Interfaces whose helper refuses everything: no send leaves this process.
  ///
  /// - Parameter chatScripts: what creating a chat without the helper runs. Unreachable by
  ///   default, so a test that does not mean to get that far fails if it does.
  private func host(
    chatScripts: AppleScriptMessageSender = InterfaceFixtures.noSender
  ) throws -> Host {
    let repository = try InterfaceFixtures.chatDatabase()
    let serializer = InterfaceFixtures.serializer
    return Host(
      uploads: UploadStore(
        directory: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-send-claim-\(UUID().uuidString)")),
      built: ServerInterfaces(
        message: MessageInterfaces(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          privateAPI: FailingPrivateAPI(),
          staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender),
        chat: ChatInterface(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          appleScript: chatScripts),
        handle: HandleInterface(chatDatabase: repository),
        attachment: AttachmentInterface(chatDatabase: repository)))
  }

  private func registry(_ host: Host) -> HandlerRegistry {
    var registry = HandlerRegistry()
    WriteHandlers.registerSending(into: &registry, context: host)
    WriteHandlers.registerMultipart(into: &registry, context: host)
    WriteHandlers.registerAppMessages(into: &registry, context: host)
    WriteHandlers.registerScheduling(into: &registry, context: host)
    return registry
  }

  /// A body each route accepts up to its send, carrying the shared `tempGuid`.
  private static let routes: [(HandlerID, [String: JSONValue])] = [
    (.messageSendText, ["message": .string("BB test claim")]),
    (.messageSendAttachment, ["filePath": .string("claim.png")]),
    (
      .messageSendMultipart,
      ["parts": .array([.object(["text": .string("BB test claim")])])]
    ),
    (
      .messageSendApp,
      [
        "balloonBundleId": .string("com.example.app"),
        "url": .string("data:?claim=1"),
      ]
    ),
    (
      .messageSendGamePigeon,
      ["fields": .object(["game": .string("claim")])]
    ),
    (.messageCreatePoll, ["title": .string("BB test"), "options": .array([.string("a")])]),
    (.messageAddPollOption, ["text": .string("b")]),
    (.messageVotePoll, ["optionIds": .array([.string("a")])]),
    (.messageSendLater, ["message": .string("BB test claim"), "scheduledFor": .int(1)]),
  ]

  private func request(_ body: [String: JSONValue]) throws -> APIRequestContext {
    var body = body
    body["chatGuid"] = .string(Self.chat)
    body["tempGuid"] = .string(Self.tempGUID)
    return APIRequestContext(
      method: .post, path: "/api/v2/message/claim",
      pathParameters: ["guid": Self.target],
      headers: ["Content-Type": "application/json"],
      body: try JSONEncoder().encode(JSONValue.object(body)))
  }

  @Test(
    "A different send under a tempGuid still in flight is refused, on every route that takes one",
    arguments: routes.map(\.0.rawValue))
  func duplicateIsRefused(route: String) async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let (id, body) = try #require(Self.routes.first { $0.0.rawValue == route })
    let handler = try #require(registry(host).handler(for: id))

    // Another send, still waiting on its row: this request is not a retry of it.
    #expect(await host.sendCache.holdInFlight(Self.tempGUID))
    let error = await #expect(throws: BadRequest.self) { _ = try await handler(request(body)) }
    #expect(
      error?.errorMessage == "Message is already queued to be sent (Temp GUID: \(Self.tempGUID))!")
  }

  @Test(
    "A send that fails gives its tempGuid back, so the retry is not refused",
    arguments: routes.map(\.0.rawValue))
  func failedSendReleases(route: String) async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let (id, body) = try #require(Self.routes.first { $0.0.rawValue == route })
    let handler = try #require(registry(host).handler(for: id))

    await #expect(throws: (any Error).self) { _ = try await handler(request(body)) }
    #expect(
      await host.sendCache.holdInFlight(Self.tempGUID), "\(route) kept its claim after failing")
  }

  /// A retry that arrives after its send answered is given that answer. The helper here
  /// refuses everything, so a route that sent again would throw: being answered at all is
  /// the proof nothing was sent, and it holds that each route claims under its own request.
  @Test(
    "A retry of a send that answered is given that answer, on every route that takes one",
    arguments: routes.map(\.0.rawValue))
  func answeredSendIsAnsweredAgain(route: String) async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let (id, body) = try #require(Self.routes.first { $0.0.rawValue == route })
    let handler = try #require(registry(host).handler(for: id))

    // The first send, answered with a marker no route would produce.
    let retry = try request(body)
    let claim = SendClaim(Self.tempGUID, for: retry, fields: try retry.values())
    let marker = JSONValue.object(["answered": .string(route)])
    guard case .send(let ticket) = await host.sendCache.admit(claim, answering: RouteResult.self)
    else {
      Issue.record("the first send was not admitted")
      return
    }
    await host.sendCache.finish(ticket, of: claim, answering: RouteResult.data(marker))

    guard case .data(let data, _, _) = try await handler(retry) else {
      Issue.record("\(route) answered a retry with something other than the remembered data")
      return
    }
    #expect(data == marker)
  }

  /// A retry that arrives while its send is still running waits for it and is given its
  /// answer, so the person is not shown a failure for a message that is sending. The helper
  /// here refuses everything: a route that sent instead of waiting would throw.
  @Test(
    "A retry of a send still running waits and is given its answer, on every route",
    arguments: routes.map(\.0.rawValue))
  func runningSendIsWaitedFor(route: String) async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let (id, body) = try #require(Self.routes.first { $0.0.rawValue == route })
    let handler = try #require(registry(host).handler(for: id))

    let retry = try request(body)
    let claim = SendClaim(Self.tempGUID, for: retry, fields: try retry.values())
    guard case .send(let ticket) = await host.sendCache.admit(claim, answering: RouteResult.self)
    else {
      Issue.record("the first send was not admitted")
      return
    }
    async let answered = handler(retry)
    try await waitUntil("\(route) to wait on the running send") {
      await host.sendCache.waitingCount == 1
    }
    let marker = JSONValue.object(["answered": .string(route)])
    await host.sendCache.finish(ticket, of: claim, answering: RouteResult.data(marker))

    guard case .data(let data, _, _) = try await answered else {
      Issue.record("\(route) answered a waiting retry with something other than the answer")
      return
    }
    #expect(data == marker)
  }

  /// The attachment route's form file is the send's alone: Messages sends from the copy
  /// staged in its own container, and a retry uploads the file again. So nothing of it is
  /// left in the upload store once the send ends, failed here.
  @Test("An attachment that came in the form is not left in the upload store")
  func formAttachmentIsDiscarded() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let handler = try #require(registry(host).handler(for: .messageSendAttachment))
    let boundary = "bb-attachment-boundary"
    var body = ""
    for (field, value) in [("chatGuid", Self.chat), ("tempGuid", Self.tempGUID)] {
      body +=
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"\r\n\r\n\(value)\r\n"
    }
    body +=
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"attachment\"; "
      + "filename=\"claim.png\"\r\nContent-Type: image/png\r\n\r\nBB test\r\n--\(boundary)--\r\n"
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
      body: Data(body.utf8))

    await #expect(throws: (any Error).self) { _ = try await handler(request) }
    let left = (try? FileManager.default.contentsOfDirectory(atPath: host.uploads.directory.path))
    #expect(left?.isEmpty ?? true, "the attachment outlived its send: \(left ?? [])")
  }

  // MARK: - chat/new

  /// `chat/new` sends its first message as a side effect of creating the chat, so a create
  /// that carries one claims its `tempGuid` like a send route; one that carries none sends
  /// nothing and claims nothing.
  private func chatCreate(_ host: Host) throws -> RouteHandler {
    var registry = HandlerRegistry()
    WriteHandlers.registerChatAdministration(into: &registry, context: host)
    return try #require(registry.handler(for: .chatCreate))
  }

  private func createRequest(message: String?) throws -> APIRequestContext {
    var body: [String: JSONValue] = [
      "addresses": .array([.string("someone@example.com")]),
      "tempGuid": .string(Self.tempGUID),
    ]
    if let message { body["message"] = .string(message) }
    return APIRequestContext(
      method: .post, path: "/api/v1/chat/new",
      headers: ["Content-Type": "application/json"],
      body: try JSONEncoder().encode(JSONValue.object(body)))
  }

  private static let duplicate =
    "Message is already queued to be sent (Temp GUID: \(tempGUID))!"

  @Test("A create that sends a message under another send's tempGuid is refused as a send is")
  func createWithMessageClaims() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let handler = try chatCreate(host)

    #expect(await host.sendCache.holdInFlight(Self.tempGUID))
    let error = await #expect(throws: BadRequest.self) {
      _ = try await handler(createRequest(message: "BB test claim"))
    }
    #expect(error?.errorMessage == Self.duplicate)
  }

  @Test("A create that sends nothing neither claims nor is refused for a tempGuid in flight")
  func createWithoutMessageClaimsNothing() async throws {
    let host = try host()
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let handler = try chatCreate(host)

    #expect(await host.sendCache.holdInFlight(Self.tempGUID))
    // Refused for its own reason (no Private API, so a first message is required), never as
    // a duplicate, and the claim it did not take is still the first sender's.
    do {
      _ = try await handler(createRequest(message: nil))
      Issue.record("a create with no message and no Private API was answered")
    } catch let error as BadRequest {
      #expect(error.errorMessage != Self.duplicate)
    } catch {}
    #expect(
      !(await host.sendCache.holdInFlight(Self.tempGUID)),
      "the create released a claim it never took")
  }

  @Test("A create that fails gives its tempGuid back")
  func failedCreateReleases() async throws {
    // Messages refuses the script that would have created the chat by sending to it.
    let host = try host(chatScripts: AppleScriptMessageSender(runner: FailingScriptRunner()))
    defer { try? FileManager.default.removeItem(at: host.uploads.directory) }
    let handler = try chatCreate(host)

    await #expect(throws: (any Error).self) {
      _ = try await handler(createRequest(message: "BB test claim"))
    }
    #expect(
      await host.sendCache.holdInFlight(Self.tempGUID), "chat/new kept its claim after failing")
  }
}
