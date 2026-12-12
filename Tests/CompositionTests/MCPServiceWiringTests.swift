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
import BBHTTPAPI
import BBHTTPServer
import BBHandlers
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

  @Test("The manifest's fields ship as local reach, sending off and notifications on")
  func fieldDefaults() async throws {
    let context = try await AppContextFixture.make()
    try await ServiceSettingsBridge.seedDefaults(MCPService.manifest, store: context.settings)
    let scoped = context.scopedSettings(for: MCPService.manifest)
    #expect(await scoped.own(\MCPFields.exposure) == MCPExposure.thisMac.rawValue)
    #expect(await scoped.own(\MCPFields.allowSending) == false)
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
    #expect(MCPService.exposure(stored: "") == .thisMac)
    #expect(MCPService.exposure(stored: "everywhere") == .thisMac)
    #expect(MCPService.exposure(stored: "lan") == .localNetwork)
    #expect(MCPService.exposure(stored: "api") == .anywhere)
  }

  // MARK: - The route reaches the published endpoint

  @Test("With the service running, tools/list answers the read tools the token's grants allow")
  func toolsListEndToEnd() async throws {
    let context = try await Self.context()
    let reader = try await context.mcpClients.create(name: "Reader")
    let lookup = try await context.mcpClients.create(name: "Lookup", grants: [.read, .contacts])
    let service = MCPService(host: MCPServiceHost(context))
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
      ])
    #expect(
      try Self.toolNames(withContacts) == [
        "get_server_status", "list_chats", "get_chat_messages", "search_messages",
        "find_contact",
      ])
    // And the tools read the container's own chat.db: rows from the committed fixture.
    #expect(chats.status == 200)
    let listed = try chats.json()["result"]?["structuredContent"]?["chats"]?.arrayValue
    #expect((listed?.count ?? 0) > 0, "list_chats returned no chat from the fixture database")
  }

  @Test("The route answers the gate's 403 until the service starts, and again once it stops")
  func gateFollowsTheService() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let service = MCPService(host: MCPServiceHost(context))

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
    let service = MCPService(host: MCPServiceHost(context))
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
    let service = MCPService(host: MCPServiceHost(context))
    let keys = Set(MCPService.manifest.fields.map { MCPService.manifest.storageKey(for: $0.key) })
    #expect(MCPService.watchedSettings == keys)
    #expect(try await service.apply(SettingsChange(changedKeys: keys)) == ReloadAction.none)
  }

  @Test("Stopping the service writes out a token's last use")
  func stopFlushesLastUse() async throws {
    let context = try await Self.context()
    let minted = try await context.mcpClients.create(name: "Assistant")
    let service = MCPService(host: MCPServiceHost(context))
    try await service.start()
    try await Self.serve(context) { port in
      _ = try await Self.call(port: port, token: minted.token, method: "tools/list")
    }
    // The use waits on the registry's debounce, which nothing here advances.
    #expect(try await context.mcpClients.client(id: minted.client.id)?.lastUsedAt == nil)
    await service.stop()
    #expect(try await context.mcpClients.client(id: minted.client.id)?.lastUsedAt != nil)
  }

  // MARK: - Sending

  /// A send target that reaches no Messages: it knows two chats and keeps what it was asked
  /// to send.
  private final class RecordingSendTarget: MCPSendTarget {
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

    func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool { false }
    func reactionsAvailable() async -> Bool { false }

    func sendText(_ text: String, toChat chatID: String) async throws -> MCPSentMessage {
      sent.withLock { $0.append(chatID) }
      return MCPSentMessage(id: "sent-guid", sentAt: Date(timeIntervalSince1970: 1_717_243_200))
    }

    func react(
      _ reaction: MCPReaction, toMessage messageID: String, inChat chatID: String
    ) async throws -> MCPSentMessage {
      throw MCPDataError.messagesUnavailable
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
    let service = MCPService(host: MCPServiceHost(context), sendTarget: target)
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
    let service = MCPService(host: MCPServiceHost(context), sendTarget: target)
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
    let service = MCPService(host: MCPServiceHost(context), sendTarget: target)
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
    #expect(await MCPService.allowlist(of: "404", host: MCPServiceHost(context)) == .chats([]))
    #expect(
      await MCPService.allowlist(of: "not-a-row", host: MCPServiceHost(context)) == .chats([]))
    let open = try await context.mcpClients.create(name: "Open")
    #expect(
      await MCPService.allowlist(of: String(open.client.id), host: MCPServiceHost(context))
        == .unrestricted)
    let none = try await context.mcpClients.create(name: "None", allowedChats: [])
    #expect(
      await MCPService.allowlist(of: String(none.client.id), host: MCPServiceHost(context))
        == .chats([]))

    let notify = MCPFields.handle(\.notifyOnSend)
    #expect(notify.decode(""))
    #expect(notify.decode("true"))
    #expect(notify.decode("false") == false)

    let reaction = MCPService.sendAlert(
      for: MCPSendNotice(tool: "react_to_message", clientID: "7", chatName: "Weekend Plans"),
      tokenName: nil)
    #expect(reaction.title == "An AI assistant sent a reaction")
    #expect(reaction.body.contains("Weekend Plans"))
    #expect(reaction.dedupeKey == nil)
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
    #expect(wide.grants == [.read, .contacts, .send])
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
    let service = MCPService(host: MCPServiceHost(context))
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
    let revoked = try #require(events.first { $0.kind == .mcpClientRevoked })
    #expect(revoked.metadata["mcp_client_id"] == .int(Int(minted.client.id)))
    // Never the token, its hint or its name.
    for event in [created, revoked] {
      let text = "\(event.metadata) \(event.summary)"
      #expect(!text.contains(minted.token))
      #expect(!text.contains(minted.client.tokenHint))
      #expect(!text.contains("Assistant"))
    }
  }
}
