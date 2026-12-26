//  ChatContactSharingDeclineRouteTests
//  `POST /api/v2/chat/:guid/share/contact/decline` through a real router, over the committed
//  Sonoma chat.db.
//
//  v1 can share this account's contact card with a chat and ask whether to offer it, but not
//  answer no. What is asserted here is what a client meets: the declaration (v2, free, the
//  helper and chat.db required), the answer when Messages accepts, the refusal with no
//  helper, the 404 for a chat this Mac does not have, and which GUID reaches the helper when
//  the client's prefix is not the stored one.
//
//  Only a double answers here: the decline itself needs Messages with the helper injected.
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

@Suite("Chat contact sharing decline route", .removingChatDBCopies)
struct ChatContactSharingDeclineRouteTests {

  /// The direct chat the Sonoma fixture stores, under its legacy prefix.
  private static let storedGUID = "iMessage;-;+12025550143"

  private struct Host: InterfaceProviding, AccountProviding, AlertProviding {
    let built: ServerInterfaces
    let helper: FailingPrivateAPI
    let alerts = AlertCenter()
    func interfaces() async -> ServerInterfaces? { built }
    func accountInterface() async -> AccountInterface { AccountInterface(privateAPI: helper) }
  }

  /// The GUIDs the double was asked to decline, in order.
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
        attachment: AttachmentInterface(chatDatabase: repository)),
      helper: helper)
  }

  private func accepting(_ asked: Asked) -> FailingPrivateAPI {
    var helper = FailingPrivateAPI()
    helper.onDenyNickname = { chat in asked.record(chat.rawValue) }
    return helper
  }

  private func run(
    host: Host, helperConnected: Bool = true, _ body: (Int) async throws -> Void
  ) async throws {
    var registry = HandlerRegistry()
    MediaHandlers.register(into: &registry, context: host)
    PlaceholderHandlers.fill(into: &registry, groups: RouteTable.groups)
    try await TestHTTPServer.run(
      registry: registry, groups: [AdditiveRoutes.chatContactSharing],
      authentication: .alwaysAuthenticates(),
      privateAPI: PrivateAPIStage(isConnected: { helperConnected }), body)
  }

  private func decline(_ guid: String, port: Int) async throws -> TestHTTPServer.Reply {
    let encoded = guid.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? guid
    return try await TestHTTPServer.send(
      port: port, method: "POST", path: "/api/v2/chat/\(encoded)/share/contact/decline")
  }

  // MARK: The declaration

  @Test("A free v2 POST that needs the helper and chat.db, mounted on every server")
  func declaration() throws {
    let group = AdditiveRoutes.chatContactSharing
    let route = try #require(
      group.routes.first { $0.handlerID == .chatDeclineContactSharing })
    let resolved = group.resolve(route)
    #expect(route.method == .post)
    #expect(resolved.path == "/api/v2/chat/:guid/share/contact/decline")
    #expect(resolved.requirements.contains(.privateAPI))
    #expect(resolved.requirements.contains(.chatDatabase))
    #expect(resolved.tierFloor == nil)
    #expect(route.scope == .chatsWrite)
    #expect(!route.disruptsHost)
    #expect(
      AdditiveRoutes.all.contains { $0.group.name == group.name && $0.condition == .always })
  }

  // MARK: Through the router

  @Test("Messages is asked to decline for the stored chat, and the answer carries no data")
  func declines() async throws {
    let asked = Asked()
    let host = try await host(helper: accepting(asked))
    try await run(host: host) { port in
      let reply = try await decline(Self.storedGUID, port: port)
      #expect(reply.status == 200, "\(String(decoding: reply.data, as: UTF8.self))")
      #expect(try reply.json()["data"] == nil)
    }
    #expect(asked.all == [Self.storedGUID])
  }

  /// A client on macOS 26 or later sends `any;`, and one that cached a GUID before the
  /// upgrade may send a legacy prefix for a chat stored under `any;`. Either way Messages is
  /// asked about the chat the database holds.
  @Test("Messages is asked about the stored GUID, not the requested spelling")
  func resolvesThroughTheDatabase() async throws {
    let asked = Asked()
    let host = try await host(helper: accepting(asked))
    try await run(host: host) { port in
      let reply = try await decline("any;-;+12025550143", port: port)
      #expect(reply.status == 200)
    }
    #expect(asked.all == [Self.storedGUID])
  }

  @Test("A chat this Mac does not have is a 404, and Messages is not asked")
  func unknownChatIsNotFound() async throws {
    let asked = Asked()
    let host = try await host(helper: accepting(asked))
    try await run(host: host) { port in
      let reply = try await decline("iMessage;-;someone@example.com", port: port)
      #expect(reply.status == 404)
    }
    #expect(asked.all.isEmpty)
  }

  @Test("With the Private API off, the route refuses before the handler runs")
  func privateAPIOffRefuses() async throws {
    let asked = Asked()
    let host = try await host(helper: accepting(asked))
    try await run(host: host, helperConnected: false) { port in
      let reply = try await decline(Self.storedGUID, port: port)
      #expect(reply.status == 500)
      #expect(try reply.json()["error"]?["type"] == .string("iMessage Error"))
    }
    #expect(asked.all.isEmpty)
  }

  @Test("A refusal from Messages is a 500 iMessage Error")
  func messagesRefusalIsAnIMessageError() async throws {
    let host = try await host(
      helper: FailingPrivateAPI(error: PrivateAPIError.rejectedByMessages(reason: "no")))
    try await run(host: host) { port in
      let reply = try await decline(Self.storedGUID, port: port)
      #expect(reply.status == 500)
      #expect(try reply.json()["error"]?["type"] == .string("iMessage Error"))
    }
  }
}
