//  EditFormattingRouteTests
//  An edit's `textFormatting` reaches the helper, or the request is refused.
//
//  An edit replaces a message's text and its formatting together, so formatting the server
//  drops on the way turns a bold message plain on every device in the conversation, with a 200
//  on it. Both edit routes are driven here with a helper that records what it was asked for and
//  then refuses: what matters is what arrived, not the row that would follow.

import BBCore
import BBHTTPAPI
import BBIMessage
import BBMedia
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing
import os

@testable import BBHandlers
@testable import BBInterfaces

@Suite("Formatting on an edit", .removingChatDBCopies)
struct EditFormattingRouteTests {

  private static let message = MessageEventFixture.outgoingGUID

  private struct Host: InterfaceProviding, UploadStoring, SendDeduplicating {
    let uploads = UploadStore(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-edit-formatting-\(UUID().uuidString)"))
    let built: ServerInterfaces
    let sendCache = SendCache()
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// What the helper was asked to write, one entry per edit that reached it.
  private final class Asked: Sendable {
    private let state = OSAllocatedUnfairLock<[[FormattedRange]]>(initialState: [])
    var edits: [[FormattedRange]] { state.withLock { $0 } }
    func record(_ formatting: [FormattedRange]) { state.withLock { $0.append(formatting) } }
  }

  /// Runs `route` over a copy of the fixture whose outgoing message Send Later still holds.
  private func run(
    _ route: HandlerID, _ body: [String: JSONValue], osMajorVersion: Int = 15
  ) async throws -> (asked: Asked, error: (any Error)?) {
    let path = try CommittedChatDB.copy(.sequoia)
    try await DatabaseQueue(path: path.path).write { db in
      try db.execute(
        sql: "UPDATE message SET schedule_type = 2, schedule_state = 2 WHERE guid = ?",
        arguments: [Self.message])
    }
    let database = try ReadOnlyDatabase(path: path.path)
    let repository = ChatDatabase(
      database: database,
      profile: try await SchemaProfile.detect(in: database, osMajorVersion: 15))
    let asked = Asked()
    var helper = FailingPrivateAPI()
    let refusal = helper.error
    helper.onEdit = {
      asked.record($0)
      throw refusal
    }
    helper.onEditScheduled = {
      asked.record($0)
      throw refusal
    }
    let serializer = InterfaceFixtures.serializer
    let host = Host(
      built: ServerInterfaces(
        message: MessageInterfaces(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          privateAPI: helper, staging: InterfaceFixtures.staging,
          appleScript: InterfaceFixtures.noSender, osMajorVersion: osMajorVersion),
        chat: ChatInterface(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          appleScript: InterfaceFixtures.noSender),
        handle: HandleInterface(chatDatabase: repository),
        attachment: AttachmentInterface(chatDatabase: repository)))
    var registry = HandlerRegistry()
    WriteHandlers.registerMutation(into: &registry, context: host)
    WriteHandlers.registerScheduling(into: &registry, context: host)
    let handler = try #require(registry.handler(for: route))
    do {
      _ = try await handler(
        APIRequestContext(
          method: .post, path: "/api/edit", pathParameters: ["guid": Self.message],
          headers: ["Content-Type": "application/json"],
          body: try JSONEncoder().encode(JSONValue.object(body))))
      return (asked, nil)
    } catch {
      return (asked, error)
    }
  }

  private static let text: JSONValue = .string("now bold")
  private static let sent: [String: JSONValue] = [
    "editedMessage": text, "backwardsCompatibilityMessage": .string("Edited"),
  ]
  private static let scheduled: [String: JSONValue] = [
    "chatGuid": .string("any;-;someone@example.com"), "message": text,
  ]
  static let routes: [(HandlerID, [String: JSONValue])] = [
    (.messageEdit, sent), (.messageReschedule, scheduled),
  ]

  private static func formatting(start: Int, length: Int) -> [String: JSONValue] {
    [
      "textFormatting": .array([
        .object([
          "start": .int(start), "length": .int(length),
          "styles": .array([.string("bold")]), "effect": .string("shake"),
        ])
      ])
    ]
  }

  @Test("The formatting asked for is the formatting the helper is handed", arguments: [0, 1])
  func formattingArrives(_ index: Int) async throws {
    let (route, body) = Self.routes[index]
    let result = try await run(
      route, body.merging(Self.formatting(start: 4, length: 4)) { $1 })
    #expect(
      result.asked.edits == [
        [FormattedRange(start: 4, length: 4, styles: [.bold], effect: .shake)]
      ])
  }

  @Test("An edit that asks for none is still made, plain", arguments: [0, 1])
  func plainEdit(_ index: Int) async throws {
    let (route, body) = Self.routes[index]
    #expect(try await run(route, body).asked.edits == [[]])
  }

  @Test("A range past the text is refused before Messages is asked", arguments: [0, 1])
  func rangePastTheText(_ index: Int) async throws {
    let (route, body) = Self.routes[index]
    let result = try await run(
      route, body.merging(Self.formatting(start: 4, length: 5)) { $1 })
    #expect(result.asked.edits.isEmpty)
    #expect((result.error as? any HTTPError)?.status == 400)
  }

  @Test("Formatting is refused on Sonoma, and a plain edit is not")
  func refusedOnSonoma() async throws {
    let formatted = try await run(
      .messageEdit, Self.sent.merging(Self.formatting(start: 4, length: 4)) { $1 },
      osMajorVersion: 14)
    #expect(formatted.asked.edits.isEmpty)
    #expect((formatted.error as? any HTTPError)?.status == 400)
    #expect(
      try await run(.messageEdit, Self.sent, osMajorVersion: 14).asked.edits == [[]])
  }

  @Test("Formatting with no new text to style is refused, not ignored")
  func formattingWithoutText() async throws {
    var body = Self.scheduled.merging(Self.formatting(start: 0, length: 1)) { $1 }
    body["message"] = nil
    body["scheduledFor"] = .int(4_102_444_800_000)
    let result = try await run(.messageReschedule, body)
    #expect(result.asked.edits.isEmpty)
    #expect(result.error is BadRequest)
  }
}
