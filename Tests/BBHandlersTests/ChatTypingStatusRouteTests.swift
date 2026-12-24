//  ChatTypingStatusRouteTests
//  `GET /api/v2/chat/:guid/typing` through a real router, over the committed Sonoma chat.db.
//
//  The helper's typing read was implemented and listed in the capability catalog with no
//  route reaching it. What is asserted here is what a client meets: the declaration (v2,
//  free, the helper and chat.db required), the answer with a helper that responds, the
//  refusal with none, the 404 for a chat this Mac does not have, and which GUID reaches the
//  helper when the client's prefix is not the stored one.
//
//  Only a double answers here: the read itself needs Messages with the helper injected.
//
//  Synthetic values only (`TestDataPolicyTests`).

import BBCore
import BBDiagnostics
import BBIMessage
import BBInterfaces
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestHTTP
import BBTestSupport
import Foundation
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("Chat typing status route", .removingChatDBCopies)
struct ChatTypingStatusRouteTests {

  /// The direct chat the Sonoma fixture stores, under its legacy prefix.
  private static let storedGUID = "iMessage;-;+12025550143"

  private struct Host: InterfaceProviding, AlertProviding {
    let built: ServerInterfaces
    let alerts = AlertCenter()
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// The GUIDs the double was asked about, in order.
  private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var guids: [String] = []
    func record(_ guid: String) { lock.withLock { guids.append(guid) } }
    var all: [String] { lock.withLock { guids } }
  }

  private func host(helper: FailingPrivateAPI) async throws -> Host {
    let path = try CommittedChatDB.copy(.sonoma)
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    let repository = ChatDatabase(database: database, profile: profile)
    let serializer = MessageSerializer()
    return Host(
      built: ServerInterfaces(
        message: MessageInterfaces(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          staging: InterfaceFixtures.staging,
          appleScript: InterfaceFixtures.noSender),
        chat: ChatInterface(
          subscription: .unenforced, chatDatabase: repository, serializer: serializer,
          privateAPI: helper,
          appleScript: InterfaceFixtures.noSender),
        handle: HandleInterface(chatDatabase: repository),
        attachment: AttachmentInterface(chatDatabase: repository)))
  }

  private func answering(_ typing: Bool, asked: Asked) -> FailingPrivateAPI {
    var helper = FailingPrivateAPI()
    helper.onCheckTypingStatus = { chat in
      asked.record(chat.rawValue)
      return typing
    }
    return helper
  }

  private func run(
    host: Host, helperConnected: Bool = true, _ body: (Int) async throws -> Void
  ) async throws {
    var registry = HandlerRegistry()
    WriteHandlers.registerChatControls(into: &registry, context: host)
    PlaceholderHandlers.fill(into: &registry, groups: RouteTable.groups)
    try await TestHTTPServer.run(
      registry: registry, groups: [AdditiveRoutes.chatTyping],
      authentication: .alwaysAuthenticates(),
      privateAPI: PrivateAPIStage(isConnected: { helperConnected }), body)
  }

  private func path(_ guid: String) -> String {
    let encoded = guid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? guid
    return "/api/v2/chat/\(encoded)/typing"
  }

  // MARK: The declaration

  @Test("A free v2 GET that needs the helper and chat.db, mounted on every server")
  func declaration() throws {
    let group = AdditiveRoutes.chatTyping
    let route = try #require(group.routes.first { $0.handlerID == .chatTypingStatus })
    let resolved = group.resolve(route)
    #expect(route.method == .get)
    #expect(resolved.path == "/api/v2/chat/:guid/typing")
    #expect(resolved.requirements.contains(.privateAPI))
    #expect(resolved.requirements.contains(.chatDatabase))
    #expect(resolved.tierFloor == nil)
    #expect(route.scope == .messagesRead)
    #expect(!route.disruptsHost)
    #expect(
      AdditiveRoutes.all.contains { $0.group.name == group.name && $0.condition == .always })
  }

  // MARK: Through the router

  @Test("Answers the helper's reading as `is_typing`", arguments: [true, false])
  func answersTheReading(typing: Bool) async throws {
    let asked = Asked()
    let host = try await host(helper: answering(typing, asked: asked))
    try await run(host: host) { port in
      let reply = try await TestHTTPServer.send(port: port, path: path(Self.storedGUID))
      #expect(reply.status == 200, "\(String(decoding: reply.data, as: UTF8.self))")
      let json = try reply.json()
      #expect(json["data"] == .object(["is_typing": .bool(typing)]))
    }
    #expect(asked.all == [Self.storedGUID])
  }

  /// A client on macOS 26 or later sends `any;`, and one that cached a GUID before the
  /// upgrade may send a legacy prefix for a chat stored under `any;`. Either way Messages is
  /// asked about the chat the database holds.
  @Test("Messages is asked about the stored GUID, not the requested spelling")
  func resolvesThroughTheDatabase() async throws {
    let asked = Asked()
    let host = try await host(helper: answering(true, asked: asked))
    try await run(host: host) { port in
      let reply = try await TestHTTPServer.send(port: port, path: path("any;-;+12025550143"))
      #expect(reply.status == 200)
    }
    #expect(asked.all == [Self.storedGUID])
  }

  @Test("A chat this Mac does not have is a 404, and Messages is not asked")
  func unknownChatIsNotFound() async throws {
    let asked = Asked()
    let host = try await host(helper: answering(true, asked: asked))
    try await run(host: host) { port in
      let reply = try await TestHTTPServer.send(
        port: port, path: path("iMessage;-;someone@example.com"))
      #expect(reply.status == 404)
    }
    #expect(asked.all.isEmpty)
  }

  @Test("With the Private API off, the route refuses before the handler runs")
  func privateAPIOffRefuses() async throws {
    let asked = Asked()
    let host = try await host(helper: answering(true, asked: asked))
    try await run(host: host, helperConnected: false) { port in
      let reply = try await TestHTTPServer.send(port: port, path: path(Self.storedGUID))
      #expect(reply.status == 500)
      let json = try reply.json()
      #expect(json["error"]?["type"] == .string("iMessage Error"))
      #expect(json["data"] == nil)
    }
    #expect(asked.all.isEmpty)
  }

  @Test("A refusal from Messages is a 500 iMessage Error")
  func messagesRefusalIsAnIMessageError() async throws {
    let host = try await host(
      helper: FailingPrivateAPI(error: PrivateAPIError.rejectedByMessages(reason: "no")))
    try await run(host: host) { port in
      let reply = try await TestHTTPServer.send(port: port, path: path(Self.storedGUID))
      #expect(reply.status == 500)
      #expect(try reply.json()["error"]?["type"] == .string("iMessage Error"))
    }
  }
}
