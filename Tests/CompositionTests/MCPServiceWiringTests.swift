//  MCPServiceWiringTests
//  The MCP service is registered, and what it publishes is what the route answers with.
//
//  The route, the token stage and the protocol layer each have a suite of their own, and each
//  of those drives its piece against a stand-in for the others. What nothing else asserts is
//  the join: that the composition root registers the service, that the endpoint it publishes
//  is the one the mounted route reaches, that its setting reaches the router's reach check,
//  and that a tool call is recorded. Each of those can be missing with every other suite
//  green, and a missing one is silence: a route that answers 403 forever, a setting that does
//  nothing, an audit log with no MCP records in it.
//
//  So every request here goes through the router `HTTPService` builds, with the shipping
//  handlers and the shipping stages, over a committed chat.db. Only the MCP route is called.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBEvents
import BBHTTPAPI
import BBHTTPServer
import BBHandlers
import BBInterfaces
import BBMCP
import BBPersistence
import BBServiceKit
import BBSettings
import BBTestHTTP
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BlueBubblesServerCore

@Suite("MCP service wiring", .removingChatDBCopies)
struct MCPServiceWiringTests {

  private static let path = "/api/v2/mcp"

  /// A container over a committed chat.db, mounting what a default-configured server mounts.
  private static func context() async throws -> AppContext {
    let groups = await ServerComposition.routeGroups(authMode: .password, codecs: .legacyOnly())
    return try await AppContextFixture.make(
      chatDatabase: try ReadOnlyDatabase(path: try CommittedChatDB.copy(.sonoma).path),
      password: "correct-horse-battery-staple", additionalRouteGroups: groups)
  }

  /// Serves the router the HTTP service builds for `context`, with the shipping handlers.
  private static func serve<Result: Sendable>(
    _ context: AppContext, _ body: (Int) async throws -> Result
  ) async throws -> Result {
    let handlers = await ServerComposition.buildHandlers(
      context: context, authMode: .password, codecs: .legacyOnly())
    let service = HTTPService(host: HTTPServiceHost(context, handlers: handlers))
    let (router, _) = try await service.makeRouter()
    let listener = HTTPListener()
    try await listener.start(router: router, host: "127.0.0.1", port: 0)
    let outcome: Result
    do {
      outcome = try await body(try #require(await listener.port))
    } catch {
      await listener.stop()
      throw error
    }
    await listener.stop()
    return outcome
  }

  /// One JSON-RPC request to the route, as a client that declares no protocol version.
  private static func call(
    port: Int, token: String, method: String, params: String = "{}",
    headers: [String: String] = [:]
  ) async throws -> TestHTTPServer.Reply {
    var headers = headers
    headers["Authorization"] = "Bearer \(token)"
    return try await TestHTTPServer.send(
      port: port, method: "POST", path: path, headers: headers,
      body: Data(#"{"jsonrpc":"2.0","id":1,"method":"\#(method)","params":\#(params)}"#.utf8))
  }

  private static func toolNames(_ reply: TestHTTPServer.Reply) throws -> [String] {
    try reply.json()["result"]?["tools"]?.arrayValue?.compactMap { $0["name"]?.stringValue } ?? []
  }

  // MARK: - Registration

  @Test("The composition root registers the MCP service, and it ships switched off")
  func registered() async throws {
    let registry = ServiceRegistry<AppContext>(host: try await AppContextFixture.make())
    await ServerComposition.registerServices(in: registry, handlers: HandlerRegistry())
    #expect(
      await registry.manifests.map(\.id).contains(MCPService.id),
      "the MCP service is not registered, so nothing ever publishes an endpoint")
    #expect(MCPService.id == BuiltInManifests.ID.mcp)
    #expect(MCPService.manifest.dependencies == [BuiltInManifests.ID.http])
    #expect(BuiltInManifests.all.contains { $0.id == BuiltInManifests.ID.mcp })
    #expect(BuiltInManifests.disabledByDefault.contains(BuiltInManifests.ID.mcp))
  }

  @Test("The manifest's fields ship as local reach, sending and the bridge off, notifications on")
  func fieldDefaults() async throws {
    let context = try await AppContextFixture.make()
    try await ServiceSettingsBridge.seedDefaults(MCPService.manifest, store: context.settings)
    let scoped = context.scopedSettings(for: MCPService.manifest)
    #expect(await scoped.own(\MCPFields.exposure) == MCPExposure.thisMac.rawValue)
    #expect(await scoped.own(\MCPFields.allowSending) == false)
    #expect(await scoped.own(\MCPFields.allowStdioBridge) == false)
    #expect(await scoped.own(\MCPFields.notifyOnSend))
    // Every option of the reach field is a value the router understands.
    let field = try #require(
      MCPService.manifest.fields.first { $0.key == MCPFields.handle(\.exposure).key })
    guard case .select(let options) = field.kind else {
      Issue.record("the reach field is not a select")
      return
    }
    #expect(options.map(\.value) == MCPExposure.allCases.map(\.rawValue))
  }

  @Test("An unset or unreadable reach is this Mac only")
  func exposureFailsClosed() {
    #expect(MCPExposure(stored: "") == .thisMac)
    #expect(MCPExposure(stored: "everywhere") == .thisMac)
    #expect(MCPExposure(stored: "lan") == .localNetwork)
    #expect(MCPExposure(stored: "api") == .anywhere)
  }

  // MARK: - The route reaches the published endpoint

  @Test("With the service running, tools/list answers the read tools the token's grants allow")
  func toolsListEndToEnd() async throws {
    let context = try await Self.context()
    let reader = try await context.mcpClients.create(name: "Reader")
    let lookup = try await context.mcpClients.create(name: "Lookup", grants: [.read, .contacts])
    let service = MCPService(host: Self.host(context))
    try await service.start()

    let (plain, withContacts, chats) = try await Self.serve(context) { port in
      (
        try await Self.call(port: port, token: reader.token, method: "tools/list"),
        try await Self.call(port: port, token: lookup.token, method: "tools/list"),
        try await Self.call(
          port: port, token: reader.token, method: "tools/call",
          params: #"{"name":"list_chats","arguments":{}}"#)
      )
    }
    await service.stop()

    #expect(plain.status == 200)
    #expect(
      try Self.toolNames(plain) == [
        "get_server_status", "list_chats", "get_chat_messages", "search_messages",
        "get_recent_messages", "list_unanswered_chats", "get_poll", "list_scheduled_messages",
      ])
    #expect(
      try Self.toolNames(withContacts) == [
        "get_server_status", "list_chats", "get_chat_messages", "search_messages",
        "get_recent_messages", "list_unanswered_chats", "get_poll", "list_scheduled_messages",
        "find_contact",
      ])
    // And the tools read the container's own chat.db: rows from the committed fixture.
    #expect(chats.status == 200)
    let listed = try chats.json()["result"]?["structuredContent"]?["chats"]?.arrayValue
    #expect((listed?.count ?? 0) > 0, "list_chats returned no chat from the fixture database")
  }

  @Test("A new message on the bus reaches a poll through the route, for a token that may read it")
  func eventsEndToEnd() async throws {
    let context = try await Self.context()
    let direct = "iMessage;-;+12025550143"
    let own = try await context.mcpClients.create(
      name: "One chat", allowedChats: [direct], listLimits: .readingAndSending)
    let other = try await context.mcpClients.create(
      name: "Another", allowedChats: ["iMessage;+;chat000000000000000001"],
      listLimits: .readingAndSending)
    let service = MCPService(host: Self.host(context))
    #expect(await !context.events.activeSinks.contains(.mcp))
    try await service.start()
    #expect(await context.events.activeSinks.contains(.mcp))

    let message = "11111111-0000-0000-0000-000000000003"
    let (heard, unheard) = try await Self.serve(context) { port in
      let start = try await Self.poll(port: port, token: own.token, cursor: nil)
      await context.events.emit(
        ServerEvent(name: .newMessage, fullPayload: .object(["guid": .string(message)])))
      let sent = "11111111-0000-0000-0000-000000000002"
      await context.events.emit(
        ServerEvent(name: .messageSendError, fullPayload: .object(["guid": .string(sent)])))
      await context.events.settle()
      let cursor = start["cursor"]?.stringValue
      let failed = try await Self.poll(
        "message.failed", port: port, token: own.token, cursor: cursor)
      #expect(failed["events"]?.arrayValue?.map { $0["eventId"] } == [.string(sent)])
      return (
        try await Self.poll(port: port, token: own.token, cursor: cursor),
        try await Self.poll(port: port, token: other.token, cursor: cursor)
      )
    }
    await service.stop()
    #expect(heard["events"]?.arrayValue?.map { $0["eventId"] } == [.string(message)])
    #expect(heard["events"]?[0]?["data"]?["untrusted_text"] == .string("Sending a photo"))
    #expect(unheard["events"] == .array([]), "a token heard a chat it may not read")
    #expect(await !context.events.activeSinks.contains(.mcp))
  }

  /// The scheduler is another service, so what it sends for an assistant reaches the event log
  /// only through the container, and only while this service runs.
  @Test("A scheduled send is followed by the running service's log, and made without one too")
  func scheduledSendIsFollowed() async throws {
    let context = try await Self.context()
    let token = try await context.mcpClients.create(name: "Assistant").token
    let mine = MessageEventFixture.outgoingGUID
    let interfaces = try #require(await context.interfaces())
    let row = try #require(
      try await interfaces.message.find(
        guid: mine, query: MessageReader.Query(withChats: true, withHandle: false)))
    let chat = try #require(row.relations.chats.first?.guid)
    let request = MessageSender.SendTextRequest(
      chatGUID: chat, text: try #require(row.row.universalText()))

    // Announced while the send is under way, as Messages can write it before answering.
    @Sendable func announce() async {
      await context.events.emit(
        ServerEvent(name: .newMessage, fullPayload: .object(["guid": .string(mine)])))
      await context.events.settle()
    }
    func heard(_ outcome: Result<MessageSender.SendOutcome, any Error>) async throws -> [JSONValue?]
    {
      let service = MCPService(host: Self.host(context))
      try await service.start()
      let reply = try await Self.serve(context) { port in
        let start = try await Self.poll(port: port, token: token, cursor: nil)
        let sent = await Task {
          try await context.sendForAssistant(request) {
            await announce()
            return try outcome.get()
          }
        }.result
        #expect((try? sent.get()) != nil || (try? outcome.get()) == nil)
        return try await Self.poll(
          port: port, token: token, cursor: start["cursor"]?.stringValue,
          arguments: ["include_from_me": .bool(true)])
      }
      await service.stop()
      return reply["events"]?.arrayValue?.map { $0["eventId"] } ?? []
    }

    #expect(
      try await heard(
        .success(.init(backend: .privateAPI, messageGUID: mine, message: row))) == [])
    #expect(
      try await heard(.failure(InterfaceError.messagesFailed("no"))) == [.string(mine)],
      "a message was left out for a send that never went")

    let made = Locked(0)
    try await context.sendForAssistant(request) {
      made.withLock { $0 += 1 }
      return .init(backend: .appleScript)
    }
    #expect(made.value == 1)
  }

  private static func poll(
    _ event: String = "message.received", port: Int, token: String, cursor: String?,
    arguments: [String: JSONValue] = [:]
  ) async throws -> JSONValue {
    let version = "2026-07-28"
    let params: JSONValue = .object([
      "name": .string(event), "arguments": .object(arguments),
      "cursor": cursor.map { .string($0) } ?? .null,
      "_meta": .object([
        "io.modelcontextprotocol/protocolVersion": .string(version),
        "io.modelcontextprotocol/clientCapabilities": .object([:]),
      ]),
    ])
    let reply = try await call(
      port: port, token: token, method: "events/poll",
      params: String(decoding: try params.serialize(), as: UTF8.self),
      headers: [
        "MCP-Protocol-Version": version, "Mcp-Method": "events/poll",
        "Mcp-Name": event,
      ])
    return try #require(try reply.json()["result"])
  }

  @Test("mcp stdio relays through the route only while Allow Claude Desktop is on")
  func stdioBridgeEndToEnd() async throws {
    let context = try await Self.context()
    let reader = try await context.mcpClients.create(name: "Desktop")
    let service = MCPService(host: Self.host(context))
    try await service.start()
    let messages: [String] = [
      #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"test","version":"1"}}}"#,
      #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
      #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
    ]
    let initialize = Data(messages.joined(separator: "\n").utf8)

    func relay(port: Int) async throws -> [JSONValue] {
      let lines = Locked<[Data]>([])
      try await MCPCommandLine.relay(
        AsyncStream { continuation in
          for byte in initialize { continuation.yield(byte) }
          continuation.finish()
        },
        endpoint: try #require(MCPCommandLine.endpoint(port: port)), token: reader.token
      ) { line in lines.withLock { $0.append(line) } }
      return try lines.value.map { try JSONValue.parse($0) }
    }

    let (off, on) = try await Self.serve(context) { port in
      let off = try await relay(port: port)
      try await Self.set("true", \.allowStdioBridge, in: context)
      return (off, try await relay(port: port))
    }
    await service.stop()

    // Off: each request is answered with the switch's refusal; the notification with nothing.
    #expect(off.map { $0["id"] } == [.int(1), .int(2)])
    #expect(
      off.allSatisfy {
        $0["error"]?["message"]?.stringValue?.contains("Allow Claude Desktop") == true
      })
    // On: the handshake and the listing, the last a modern-era request in legacy framing.
    #expect(on.count == 2)
    #expect(on.first?["result"]?["protocolVersion"] == .string("2025-06-18"))
    #expect(on.last?["result"]?["tools"]?.arrayValue?.isEmpty == false)
  }

  /// The newest refusal `stream` holds, or nil when none comes within `wait`. A refusal is
  /// reported before the answer is sent, so one owed is already there; nil ends the stream.
  private static func nextRefusal(
    _ stream: AsyncStream<MCPRefusal>, wait: Duration = .seconds(5)
  ) async -> MCPRefusal? {
    try? await withTimeout(wait) {
      var iterator = stream.makeAsyncIterator()
      return await iterator.next()
    }
  }

  @Test("The connect panel's follower hears why the composed route refused a request")
  func refusalsReachTheRegistry() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Desktop")
    let service = MCPService(host: Self.host(context))
    try await service.start()

    try await Self.serve(context) { port in
      let wrong = context.mcpClients.refusals()
      let refused = try await Self.call(
        port: port, token: "bbmcp_" + String(repeating: "A", count: 43), method: "tools/list")
      #expect(refused.status == 401)
      let unknown = await Self.nextRefusal(wrong)
      #expect(unknown?.reason == .tokenUnknown)
      #expect(unknown?.clientID == nil)

      // Allow Claude Desktop is off by default, so the bridge's request is the route's 403,
      // decided before the token is read: it names no token, and the token is not counted as
      // used, which the app would read as connected.
      let bridge = context.mcpClients.refusals()
      let off = try await Self.call(
        port: port, token: minted.token, method: "tools/list",
        headers: [MCPStdioBridge.markerHeader: "stdio"])
      #expect(off.status == 403)
      let bridged = await Self.nextRefusal(bridge)
      #expect(bridged?.reason == .stdioBridgeOff)
      #expect(bridged?.clientID == nil)
      #expect(try await context.mcpClients.client(id: minted.client.id)?.lastUsedAt == nil)

      let served = context.mcpClients.refusals()
      let accepted = try await Self.call(port: port, token: minted.token, method: "tools/list")
      #expect(accepted.status == 200)
      #expect(await Self.nextRefusal(served, wait: .milliseconds(200)) == nil)
    }
    await service.stop()
  }

  @Test("The bridge's token comes from the environment, and is checked before anything is sent")
  func stdioToken() throws {
    #expect(throws: MCPCommandLine.StdioFailure.tokenMissing) {
      try MCPCommandLine.accessToken(in: [:])
    }
    #expect(throws: MCPCommandLine.StdioFailure.tokenMissing) {
      try MCPCommandLine.accessToken(in: [MCPCommandLine.tokenVariable: "  "])
    }
    #expect(throws: MCPCommandLine.StdioFailure.tokenMalformed) {
      try MCPCommandLine.accessToken(in: [MCPCommandLine.tokenVariable: "correct-horse"])
    }
    let token = MCPAccessToken.prefix + Base64URL.encode(Data(repeating: 7, count: 32))
    let padded = [MCPCommandLine.tokenVariable: token + "\n"]
    #expect(try MCPCommandLine.accessToken(in: padded) == token)
  }

  @Test("The route answers the gate's 403 until the service starts, and again once it stops")
  func gateFollowsTheService() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let service = MCPService(host: Self.host(context))

    try await Self.serve(context) { port in
      let off = try await Self.call(port: port, token: minted.token, method: "tools/list")
      #expect(off.status == 403)
      #expect(await context.mcpEndpoint() == nil)

      try await service.start()
      let on = try await Self.call(port: port, token: minted.token, method: "tools/list")
      #expect(on.status == 200)

      await service.stop()
      let stopped = try await Self.call(port: port, token: minted.token, method: "tools/list")
      #expect(stopped.status == 403)
    }
  }

  @Test("A change to the reach field is in force on the next request, with no restart")
  func exposureAppliesLive() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let service = MCPService(host: Self.host(context))
    try await service.start()
    let key = MCPService.manifest.storageKey(for: \MCPFields.exposure)
    // A loopback peer whose request a proxy carried is placed as remote, which is how a
    // request through a tunnel arrives.
    let forwarded = ["X-Forwarded-For": "203.0.113.9"]

    try await Self.serve(context) { port in
      func status() async throws -> Int {
        try await Self.call(
          port: port, token: minted.token, method: "tools/list", headers: forwarded
        ).status
      }
      // Unset reads as this Mac only: the path does not exist for a remote caller.
      #expect(try await status() == 404)
      try await context.settings.set(MCPExposure.anywhere.rawValue, forKey: key)
      #expect(try await status() == 200)
      try await context.settings.set(MCPExposure.localNetwork.rawValue, forKey: key)
      #expect(try await status() == 404)
      // And a caller on this Mac is admitted throughout.
      #expect(
        try await Self.call(port: port, token: minted.token, method: "tools/list").status == 200)
    }
    await service.stop()
  }

  @Test("No field of the service restarts it, so a setting does not empty the read budget")
  func noFieldRestarts() async throws {
    let context = try await AppContextFixture.make()
    let service = MCPService(host: Self.host(context))
    let keys = Set(MCPService.manifest.fields.map { MCPService.manifest.storageKey(for: $0.key) })
    #expect(MCPService.watchedSettings == keys)
    #expect(try await service.apply(SettingsChange(changedKeys: keys)) == ReloadAction.none)
  }

  @Test("A token's first use is written at once, and stopping the service writes out the next")
  func stopFlushesLastUse() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let service = MCPService(host: Self.host(context))
    try await service.start()
    try await Self.serve(context) { port in
      _ = try await Self.call(port: port, token: minted.token, method: "tools/list")
    }
    // The first use is not debounced: it is what the token list shows as a connection.
    let first = try #require(try await context.mcpClients.client(id: minted.client.id))
    #expect(first.lastUsedAt != nil)
    // A later use, told apart by where it came from, waits on the registry's debounce, which
    // nothing here advances.
    _ = try await context.mcpClients.verify(token: minted.token, from: "192.0.2.10")
    #expect(try await context.mcpClients.client(id: minted.client.id) == first)
    await service.stop()
    let after = try await context.mcpClients.client(id: minted.client.id)
    #expect(after?.lastUsedFrom == "192.0.2.10")
  }

  // MARK: - Sending

  /// A send target that reaches no Messages: it knows two chats and keeps what it was asked
  /// to send.
  private final class RecordingSendTarget: MCPRefusingTarget {
    static let chat = "iMessage;-;+12025550143"
    static let otherChat = "iMessage;+;chat000000000000000001"
    static let chatName = "Weekend Plans"

    let sent = Locked<[String]>([])

    func chat(_ chatID: String) async throws -> MCPChatReference {
      switch chatID {
      case Self.chat: return MCPChatReference(row: 1, name: Self.chatName)
      case Self.otherChat: return MCPChatReference(row: 2, name: "Another Chat")
      default: throw MCPDataError.unknownChat
      }
    }

    func sendText(
      _ message: MCPOutgoingText, toChat chatID: String
    ) async throws -> MCPSentMessage {
      sent.withLock { $0.append(chatID) }
      return MCPSentMessage(id: "sent-guid", sentAt: Date(timeIntervalSince1970: 1_717_243_200))
    }
  }

  private static let body = "BB test wiring body"

  private static func send(
    port: Int, token: String, chat: String = RecordingSendTarget.chat,
    headers: [String: String] = [:]
  ) async throws -> JSONValue {
    let reply = try await call(
      port: port, token: token, method: "tools/call",
      params: #"{"name":"send_message","arguments":{"chat_id":"\#(chat)","text":"\#(body)"}}"#,
      headers: headers)
    #expect(reply.status == 200)
    return try #require(try reply.json()["result"])
  }

  private static func set<Value>(
    _ value: String, _ field: KeyPath<MCPFields, ManifestField<Value>>, in context: AppContext
  ) async throws {
    try await context.settings.set(value, forKey: MCPService.manifest.storageKey(for: field))
  }

  @Test("Sending ships off: a token with the grant is refused, and the refusal is recorded")
  func sendingIsOffByDefault() async throws {
    let context = try await Self.context()
    try await ServiceSettingsBridge.seedDefaults(MCPService.manifest, store: context.settings)
    let minted = try await context.mcpClients.create(name: "Assistant", grants: [.read, .send])
    let audit = AuditLogService(host: AuditLogServiceHost(context))
    try await audit.start()
    let target = RecordingSendTarget()
    let service = MCPService(host: Self.host(context), sendTarget: target)
    try await service.start()

    let (tools, result) = try await Self.serve(context) { port in
      (
        try Self.toolNames(
          try await Self.call(port: port, token: minted.token, method: "tools/list")),
        try await Self.send(port: port, token: minted.token)
      )
    }
    await service.stop()

    #expect(!tools.contains("send_message"))
    #expect(result["isError"] == .bool(true))
    #expect(target.sent.value.isEmpty)
    #expect(await context.alerts.all().isEmpty)

    await context.auditLog.drain()
    let events = try await context.auditEvents.page(limit: 100, offset: 0).events
    let refused = try #require(events.first { $0.kind == .mcpSendRefused })
    #expect(refused.outcome == .denied)
    #expect(refused.subject == .mcpClient(minted.client.id))
    #expect(
      refused.metadata == [
        "tool": .string("send_message"), "mcp_client_id": .int(Int(minted.client.id)),
        "reason": .string("sending_disabled"),
      ])
    #expect(
      Set(refused.metadata.keys)
        == Set(AuditEventKind.mcpSendRefused.metadataFields.map(\.name)))
    // Never the chat it named or what it would have said.
    let text = "\(refused.metadata) \(refused.summary)"
    #expect(!text.contains("12025550143"))
    #expect(!text.contains(Self.body))
    // Joined to the request, and beside the tool call's own denied record.
    let requestID = try #require(refused.requestID)
    #expect(
      events.contains {
        $0.kind == .mcpToolCalled && $0.requestID == requestID && $0.outcome == .denied
          && $0.metadata["reason"] == .string("sending_disabled")
      })
    await audit.stop()
  }

  @Test("With Allow Sending on, a send through the route reaches the target and is announced")
  func sendEndToEnd() async throws {
    let context = try await Self.context()
    try await ServiceSettingsBridge.seedDefaults(MCPService.manifest, store: context.settings)
    try await Self.set("true", \.allowSending, in: context)
    let minted = try await context.mcpClients.create(
      name: "Desk Assistant", grants: [.read, .send])
    let quiet = try await context.mcpClients.create(name: "Quiet", grants: [.read, .send])
    let target = RecordingSendTarget()
    let service = MCPService(host: Self.host(context), sendTarget: target)
    try await service.start()

    try await Self.serve(context) { port in
      let tools = try Self.toolNames(
        try await Self.call(port: port, token: minted.token, method: "tools/list"))
      #expect(tools.contains("send_message"))
      // The fake target has no helper, so the reaction tool is not offered.
      #expect(!tools.contains("react_to_message"))

      let result = try await Self.send(port: port, token: minted.token)
      #expect(result["isError"] == .bool(false))
      #expect(result["structuredContent"]?["message_id"] == .string("sent-guid"))
      #expect(target.sent.value == [RecordingSendTarget.chat])

      // One notification, naming the token and the chat where it is shown and not where
      // it is logged.
      let alerts = await context.alerts.all()
      #expect(alerts.count == 1)
      let alert = try #require(alerts.first)
      #expect(alert.severity == .info)
      #expect(alert.body.contains("Desk Assistant"))
      #expect(alert.body.contains(RecordingSendTarget.chatName))
      #expect(!alert.title.contains("Desk Assistant"))
      #expect(!alert.title.contains(RecordingSendTarget.chatName))
      #expect(!"\(alert.title) \(alert.body)".contains(Self.body))

      // The budget the status reports is this token's, one send down.
      let status = try await Self.call(
        port: port, token: minted.token, method: "tools/call",
        params: #"{"name":"get_server_status","arguments":{}}"#)
      let budget = try status.json()["result"]?["structuredContent"]?["send_budget"]
      #expect(budget?["sends_per_hour"]?.intValue == MCPSendLimiter.standardLimit)
      #expect(budget?["remaining"]?.intValue == MCPSendLimiter.standardLimit - 1)

      // Switched off, the next send raises nothing. Another token, so the gap between one
      // token's sends does not refuse it.
      try await Self.set("false", \.notifyOnSend, in: context)
      let silent = try await Self.send(port: port, token: quiet.token)
      #expect(silent["isError"] == .bool(false))
      #expect(await context.alerts.all().count == 1)
      #expect(target.sent.value.count == 2)

      // And the switch stops the next send with no restart.
      try await Self.set("false", \.allowSending, in: context)
      let stopped = try await Self.send(port: port, token: quiet.token)
      #expect(stopped["isError"] == .bool(true))
      #expect(target.sent.value.count == 2)
    }
    await service.stop()
  }

  @Test("A request from beyond the local network sends only to its token's allowlist")
  func remoteSendsNeedAnAllowlist() async throws {
    let context = try await Self.context()
    try await ServiceSettingsBridge.seedDefaults(MCPService.manifest, store: context.settings)
    try await Self.set("true", \.allowSending, in: context)
    try await Self.set(MCPExposure.anywhere.rawValue, \.exposure, in: context)
    let open = try await context.mcpClients.create(name: "Open", grants: [.read, .send])
    let confined = try await context.mcpClients.create(
      name: "Confined", grants: [.read, .send], allowedChats: [RecordingSendTarget.chat])
    let target = RecordingSendTarget()
    let service = MCPService(host: Self.host(context), sendTarget: target)
    try await service.start()
    // A loopback peer whose request a proxy carried, which is how a tunnel's arrives.
    let forwarded = ["X-Forwarded-For": "203.0.113.9"]

    try await Self.serve(context) { port in
      // No allowlist: nothing from outside, though the same token sends from this Mac.
      let refused = try await Self.send(port: port, token: open.token, headers: forwarded)
      #expect(refused["isError"] == .bool(true))
      #expect(target.sent.value.isEmpty)
      let local = try await Self.send(port: port, token: open.token)
      #expect(local["isError"] == .bool(false))

      // An allowlist: the chat on it, from outside, and no other from anywhere.
      let allowed = try await Self.send(port: port, token: confined.token, headers: forwarded)
      #expect(allowed["isError"] == .bool(false))
      let other = try await Self.send(
        port: port, token: confined.token, chat: RecordingSendTarget.otherChat)
      #expect(other["isError"] == .bool(true))
      #expect(target.sent.value == [RecordingSendTarget.chat, RecordingSendTarget.chat])
    }
    await service.stop()
  }

  @Test("A token whose row cannot be found allows no chat, and an unset notify field is on")
  func sendControlsFailClosed() async throws {
    let context = try await Self.context()
    #expect(await MCPService.allowlist(of: "404", host: Self.host(context)) == .chats([]))
    #expect(
      await MCPService.allowlist(of: "not-a-row", host: Self.host(context)) == .chats([]))
    let open = try await context.mcpClients.create(name: "Open")
    #expect(
      await MCPService.allowlist(of: String(open.client.id), host: Self.host(context))
        == .unrestricted)
    let none = try await context.mcpClients.create(name: "None", allowedChats: [])
    #expect(
      await MCPService.allowlist(of: String(none.client.id), host: Self.host(context))
        == .chats([]))

    let notify = MCPFields.handle(\.notifyOnSend)
    #expect(notify.decode(""))
    #expect(notify.decode("true"))
    #expect(notify.decode("false") == false)

    let file = MCPService.sendAlert(
      for: MCPSendNotice(tool: "send_attachment", clientID: "7", chatName: "Weekend Plans"),
      tokenName: nil)
    #expect(file.title == "An AI assistant sent a file")

    let reaction = MCPService.sendAlert(
      for: MCPSendNotice(tool: "react_to_message", clientID: "7", chatName: "Weekend Plans"),
      tokenName: nil)
    #expect(reaction.title == "An AI assistant changed a reaction")
    #expect(reaction.body.contains("Weekend Plans"))
    #expect(reaction.dedupeKey == nil)
  }

  @Test("Every tool that changes a chat has its own words in the alert")
  func everyDeedIsNamed() {
    let changing = Set(MCPToolRegistry.standard.tools.filter(\.grant.changesMessages).map(\.name))
    #expect(Set(MCPService.deeds.keys) == changing)
  }

  @Test("Starting a chat and making a link are announced without a chat they do not have")
  func chatAlerts() {
    func body(_ tool: String, _ chat: String?) -> String {
      MCPService.sendAlert(
        for: MCPSendNotice(tool: tool, clientID: "7", chatName: chat), tokenName: nil
      ).body
    }
    #expect(body("start_chat", "Ana").contains("started a chat with \"Ana\""))
    #expect(body("rename_group", "Trip").contains("renamed a group"))
    #expect(body("create_facetime_link", nil).contains("made a FaceTime link"))
  }

  @Test("A scheduled message is announced with its time, under the send's code")
  func scheduleAlert() throws {
    let due = Date(timeIntervalSince1970: 1_700_056_800)
    let utc = try #require(TimeZone(identifier: "UTC"))
    let alert = MCPService.sendAlert(
      for: MCPSendNotice(
        tool: "schedule_message", clientID: "7", chatName: "Weekend Plans", scheduledFor: due),
      tokenName: "Desk Assistant", timeZone: utc)
    var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
    style.timeZone = utc
    #expect(alert.title == "An AI assistant scheduled a message")
    #expect(alert.body.contains("Desk Assistant"))
    #expect(alert.body.contains("Weekend Plans"))
    #expect(alert.body.contains(due.formatted(style)))
    #expect(alert.body.contains("Scheduled Messages"))
    let held = MCPService.sendAlert(
      for: MCPSendNotice(
        tool: "schedule_message", clientID: "7", chatName: "Weekend Plans", scheduledFor: due,
        scheduler: .sendLater), tokenName: nil)
    #expect(held.body.contains("in Messages") && !held.body.contains("Scheduled Messages"))
    #expect(!alert.title.contains("Weekend Plans"))
    #expect(alert.diagnostics?.code == MCPAlertCode.sent)
    #expect(alert.dedupeKey == nil)
  }

  @Test("When an assistant's message is due, it may go only while sending is on and its token may")
  func scheduledSendIsAskedAgain() async throws {
    let context = try await Self.context()
    let host = Self.host(context)
    let now = Date()
    func refusal(_ id: String, at moment: Date = now) async -> AssistantScheduleRefusal? {
      await MCPService.scheduledSendRefusal(of: id, host: host, now: moment)
    }
    let live = try await context.mcpClients.create(name: "Live", grants: [.read, .send])
    let id = String(live.client.id)
    // Unset is off, and off refuses whatever the token holds.
    #expect(await refusal(id) == .sendingDisabled)

    try await Self.set("true", \.allowSending, in: context)
    #expect(await refusal(id) == nil)
    #expect(await refusal("404") == .tokenGone)
    #expect(await refusal("not-a-row") == .tokenGone)
    let reader = try await context.mcpClients.create(name: "Reader", grants: [.read])
    #expect(await refusal(String(reader.client.id)) == .grantRemoved)
    let brief = try await context.mcpClients.create(
      name: "Brief", grants: [.read, .send], lifetime: .days(1))
    #expect(await refusal(String(brief.client.id)) == nil)
    #expect(
      await refusal(String(brief.client.id), at: now.addingTimeInterval(2 * 86_400))
        == .tokenExpired)
    _ = try await context.mcpClients.revoke(id: live.client.id)
    #expect(await refusal(id) == .tokenRevoked)

    // And the container asks the same question, which is how the scheduler reaches it.
    #expect(await context.assistantScheduleRefusal(clientID: id, at: now) == .tokenRevoked)

    // Narrowing a token's chat allowlist blocks a previously scheduled message targeting a
    // chat no longer on the list, while still admitting chats that remain allowed.
    let chatContext = try await Self.context()
    try await Self.set("true", \.allowSending, in: chatContext)
    let chatHost = MCPServiceHost(chatContext)
    let interfaces = try #require(await chatContext.interfaces())
    let chats = try await interfaces.chat.query(ChatInterface.Query(limit: 2))
    let firstGUID = try #require(chats.first?.row.guid)
    let secondGUID = try #require(chats.dropFirst().first?.row.guid)

    let scoped = try await chatContext.mcpClients.create(
      name: "Scoped", grants: [.read, .send], allowedChats: [firstGUID])
    let scopedID = String(scoped.client.id)
    #expect(
      await MCPService.scheduledSendRefusal(
        of: scopedID, chatGUID: firstGUID, host: chatHost, now: now) == nil)
    #expect(
      await MCPService.scheduledSendRefusal(
        of: scopedID, chatGUID: secondGUID, host: chatHost, now: now) == .chatNotAllowed)
  }

  @Test("An assistant's schedule is an ordinary scheduled message, marked as its token's")
  func scheduleThroughTheInterfaces() async throws {
    let context = try await Self.context()
    let audit = AuditLogService(host: AuditLogServiceHost(context))
    try await audit.start()
    let source = InterfaceDataSource(
      interfaces: { nil }, contacts: context.contactInterface,
      status: {
        MCPServerStatus(
          serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: false,
          privateAPIConnected: false)
      }, scheduling: context.schedule)
    let due = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 3_600).rounded())

    let queued = try await source.schedule(
      Self.body, toChat: RecordingSendTarget.chat, at: due, repeating: nil, forClient: "7")

    let rows = try await context.schedule.list(status: .pending)
    #expect(rows.count == 1)
    let row = try #require(rows.first)
    #expect(queued.id == row.id.map { String($0) })
    #expect(queued.scheduledFor == due)
    #expect(queued.scheduler == .server)
    #expect(row.scheduledFor == due)
    #expect(row.schedule == nil)
    let payload = try JSONValue.parse(row.payload)
    #expect(row.mcpClientID == "7")
    #expect(payload["mcpClientId"] == nil)
    #expect(payload["chatGuid"] == .string(RecordingSendTarget.chat))
    #expect(payload["message"] == .string(Self.body))

    await context.auditLog.drain()
    let events = try await context.auditEvents.page(limit: 100, offset: 0).events
    let created = try #require(events.first { $0.kind == .scheduledMessageCreated })
    #expect(created.metadata["mcp_client_id"] == .int(7))
    #expect(
      Set(created.metadata.keys)
        == Set(AuditEventKind.scheduledMessageCreated.metadataFields.map(\.name)))
    #expect(!"\(created.metadata) \(created.summary)".contains(Self.body))
    await audit.stop()
  }

  // MARK: - The adapter

  @Test("The adapter turns a principal's scopes into grants and marks a remote request")
  func adapterMapsTheCaller() {
    func caller(_ scopes: Set<Scope>, reach: MCPReach) -> MCPCaller {
      MCPEndpointAdapter.caller(
        MCPEndpointCaller(
          principal: AuthenticatedPrincipal(
            deviceID: nil, scopes: scopes, schemeID: MCPAccessToken.schemeID),
          clientID: 7, clientAddress: "192.0.2.4", reach: reach,
          audit: AuditContext(actor: .client(address: "192.0.2.4"))))
    }
    let reader = caller([.messagesRead], reach: .thisMac)
    #expect(reader.clientID == "7")
    #expect(reader.grants == [.read])
    #expect(reader.isRemote == false)
    #expect(reader.clientAddress == "192.0.2.4")

    // A scope no MCP grant maps to gains the caller nothing.
    let wide = caller(Scope.all, reach: .remote)
    #expect(wide.grants == Set(MCPGrant.allCases))
    #expect(wide.isRemote)
    #expect(caller([.messagesRead], reach: .localNetwork).isRemote == false)
  }

  // MARK: - Audit

  @Test("A tool call through the route is recorded, joined to its request, without arguments")
  func toolCallIsAudited() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let audit = AuditLogService(host: AuditLogServiceHost(context))
    try await audit.start()
    let service = MCPService(host: Self.host(context))
    try await service.start()

    try await Self.serve(context) { port in
      let found = try await Self.call(
        port: port, token: minted.token, method: "tools/call",
        params: #"{"name":"search_messages","arguments":{"query":"zzzz-not-in-any-message"}}"#)
      #expect(found.status == 200)
      // The token has no contacts grant, so this one is denied.
      _ = try await Self.call(
        port: port, token: minted.token, method: "tools/call",
        params: #"{"name":"find_contact","arguments":{"query":"zzzz"}}"#)
    }
    await service.stop()

    await context.auditLog.drain()
    let events = try await context.auditEvents.page(limit: 100, offset: 0).events
    let calls = events.filter { $0.kind == .mcpToolCalled }
    let search = try #require(calls.first { $0.metadata["tool"] == .string("search_messages") })
    #expect(search.outcome == .success)
    #expect(search.metadata["mcp_client_id"] == .int(Int(minted.client.id)))
    #expect(search.metadata["era"] == .string(MCPEra.legacy.rawValue))
    #expect(search.subject == .mcpClient(minted.client.id))
    guard case .client = search.actor else {
      Issue.record("a tool call is the client's, and was recorded as \(search.actor)")
      return
    }
    // Joined to the transport's own record of the same request.
    let requestID = try #require(search.requestID)
    #expect(events.contains { $0.kind == .apiRequest && $0.requestID == requestID })

    let denied = try #require(calls.first { $0.metadata["tool"] == .string("find_contact") })
    #expect(denied.outcome == .denied)
    #expect(denied.metadata["reason"] == .string("grant_missing"))

    // Only the declared keys, and nothing the assistant sent.
    let declared = Set(AuditEventKind.mcpToolCalled.metadataFields.map(\.name))
    for call in calls {
      #expect(Set(call.metadata.keys).isSubset(of: declared))
      #expect(!"\(call.metadata) \(call.summary)".contains("zzzz"))
    }
    await audit.stop()
  }

  /// The registry is built with its auditor by the composition, not by the fixture, so the
  /// shared services are built the way a server builds them.
  // MARK: - Health

  @Test("Running only while some token could connect, and why not when none could")
  func healthFollowsUsableTokens() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func token(_ id: Int64, expires: Date? = nil, revoked: Date? = nil) -> MCPClientRecord {
      MCPClientRecord(
        id: id, name: "Token \(id)", tokenHint: "abcdefgh", grants: [.read], allowedChats: nil,
        createdAt: now.addingTimeInterval(-86_400), expiresAt: expires, revokedAt: revoked)
    }
    let lapsed = token(1, expires: now)
    let revoked = token(2, revoked: now.addingTimeInterval(-60))
    let open = token(3, expires: now.addingTimeInterval(60))

    #expect(
      MCPService.health(of: [], now: now)
        == .inactive(reason: "no access tokens yet; an assistant needs one to connect"))
    #expect(
      MCPService.health(of: [lapsed, revoked], now: now)
        == .inactive(reason: "every access token is revoked or expired"))
    #expect(MCPService.health(of: [lapsed, revoked, open], now: now) == .running)
    #expect(MCPService.health(of: [token(4)], now: now) == .running, "a token that never expires")
  }

  /// The composed host, with a folder of its own for the files it hands over and deletes.
  private static func host(_ context: AppContext) -> MCPServiceHost {
    var host = MCPServiceHost(context)
    host.outgoing = OutgoingFiles(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("mcp-outgoing-\(UUID().uuidString)"),
      uploads: context.uploads)
    return host
  }

  @Test("Saved attachments go when they are a day old, and all of them when the service stops")
  func savedFilesAreDeleted() async throws {
    let host = Self.host(try await Self.context())
    let source = FileManager.default.temporaryDirectory
      .appendingPathComponent("saved-\(UUID().uuidString)")
    try Data("hello".utf8).write(to: source)
    defer { try? FileManager.default.removeItem(at: source) }
    func save(_ name: String, at date: Date) throws {
      _ = try host.outgoing.save(
        source.path, named: name, attachment: name, for: "one", now: date)
    }
    func isThere(_ name: String) -> Bool { (try? host.outgoing.file(named: name)) != nil }
    try save("old.pdf", at: Date().addingTimeInterval(-OutgoingFiles.savedLifetime - 60))
    try save("new.pdf", at: Date())

    let service = MCPService(host: host)
    try await service.start()
    try await waitUntil("the old copy to be deleted") { !isThere("old.pdf") }
    #expect(isThere("new.pdf"))
    await service.stop()
    #expect(!isThere("new.pdf"))
  }

  /// The registry re-reads a service's health only when told, and a token is minted and
  /// revoked by the app and the command line, which it never hears about.
  @Test("A token minted or revoked while it runs is reported, and moves its health")
  func tokenChangesAreReported() async throws {
    let context = try await Self.context()
    let reports = MCPHealthReports()
    let live = Self.host(context)
    let service = MCPService(
      host: MCPServiceHost(
        scopes: live.scopes, interfaces: live.interfaces, contacts: live.contacts,
        schedule: live.schedule, outgoing: live.outgoing, faceTime: live.faceTime,
        subscription: live.subscription,
        isHelperConnected: live.isHelperConnected, searchIndex: live.searchIndex,
        auditLog: live.auditLog, mcpClients: live.mcpClients, healthReporter: reports,
        events: live.events, publisher: live.publisher, alerts: live.alerts, logger: live.logger))
    try await service.start()
    #expect(
      await service.health
        == .inactive(reason: "no access tokens yet; an assistant needs one to connect"))
    // The table as it is at start, reported once the follow is attached.
    try await waitUntil("the table at start to be reported") { await reports.count >= 1 }

    let minted = try await context.mcpClients.create(name: "Assistant")
    try await waitUntil("the new token to be reported") { await reports.count >= 2 }
    #expect(await service.health == .running)

    try await context.mcpClients.revoke(id: minted.client.id)
    try await waitUntil("the revocation to be reported") { await reports.count >= 3 }
    #expect(await service.health == .inactive(reason: "every access token is revoked or expired"))

    await service.stop()
    #expect(await reports.ids.allSatisfy { $0 == MCPService.id })
  }

  @Test("The composed token registry records a token created and revoked")
  func tokenLifecycleIsAudited() async throws {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let secrets = InMemorySecretStore()
    let storage = ServerComposition.Storage(
      logSink: FileSink(
        url: FileManager.default.temporaryDirectory
          .appendingPathComponent("bb-mcp-audit-\(UUID().uuidString).log")),
      logger: Logger(label: "bluebubbles.test"), appDatabase: database, secrets: secrets,
      settings: try await TestSettings.store(database: database, secrets: secrets))
    let shared = await ServerComposition.makeSharedServices(storage: storage)
    let table = AuditRepository(database: database)
    await shared.auditLog.arm(store: table)

    let minted = try await AuditContext.with(AuditContext(actor: .operator)) {
      let minted = try await shared.mcpClients.create(
        name: "Assistant", grants: [MCPGrant.read, .send], allowedChats: [])
      try await shared.mcpClients.setAllowedChats(
        ["chat000000000000000001", "chat000000000000000002"], forClient: minted.client.id)
      try await shared.mcpClients.setGrants([.contacts], forClient: minted.client.id)
      try await shared.mcpClients.revoke(id: minted.client.id)
      return minted
    }

    await shared.auditLog.drain()
    let events = try await table.page(limit: 100, offset: 0).events
    let created = try #require(events.first { $0.kind == .mcpClientCreated })
    #expect(created.actor == .operator)
    #expect(created.subject == .mcpClient(minted.client.id))
    #expect(created.metadata["grants"] == .array([.string("read"), .string("send")]))
    #expect(created.metadata["has_allowlist"] == .bool(true))
    #expect(created.metadata["expires_at"]?.stringValue != nil)
    let changed = try #require(events.first { $0.kind == .mcpClientAllowlistChanged })
    #expect(changed.actor == .operator)
    #expect(changed.subject == .mcpClient(minted.client.id))
    #expect(changed.metadata["has_allowlist"] == .bool(true))
    #expect(changed.metadata["allowed_chat_count"] == .int(2))
    let regranted = try #require(events.first { $0.kind == .mcpClientGrantsChanged })
    #expect(regranted.actor == .operator)
    #expect(regranted.subject == .mcpClient(minted.client.id))
    #expect(regranted.metadata["grants"] == .array([.string("read"), .string("contacts")]))
    let revoked = try #require(events.first { $0.kind == .mcpClientRevoked })
    #expect(revoked.metadata["mcp_client_id"] == .int(Int(minted.client.id)))
    // Never the token, its hint, its name or a chat.
    for event in [created, changed, regranted, revoked] {
      let text = "\(event.metadata) \(event.summary)"
      #expect(!text.contains(minted.token))
      #expect(!text.contains(minted.client.tokenHint))
      #expect(!text.contains("Assistant"))
      #expect(!text.contains("chat0000"))
    }
  }
}

/// The health reports the service makes, kept for the test to read in place of a registry.
private actor MCPHealthReports: HealthChangeReporting {
  private(set) var ids: [ServiceIdentifier] = []
  var count: Int { ids.count }
  func serviceHealthDidChange(_ id: ServiceIdentifier) async { ids.append(id) }
}
