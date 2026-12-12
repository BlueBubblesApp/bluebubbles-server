//  MCPService
//  The MCP server: builds the protocol endpoint, and publishes it for the route to reach.
//
//  The route (`POST /api/v2/mcp`) is mounted on every server and is the HTTP service's. What
//  this service decides is whether anything answers it: it publishes its runtime on start and
//  withdraws it on stop, the route's gate asks for the runtime per request, and a server
//  whose MCP service is off answers the gate's 403 without a restart of anything.
//
//  The endpoint is built ONCE per start and kept, because it holds the per-token read budget
//  and send limit: one built per request would hand every request a full budget, and the
//  budget is what turns "page through the whole database" into something that stops.
//
//  **The sending rules are the protocol layer's; what they are asked about is here.** The
//  protocol layer may read no setting and no token row, so `sendControls` hands it closures:
//  whether Allow Sending is on, the hourly limit, a token's chat allowlist, where a refusal
//  is recorded and what a send raises on this Mac. Each is asked per send, so switching
//  sending off stops the next send, with no restart.
//
//  **A send is announced through the alert center**, which is the one path this server has
//  to a person's attention and the one that also reaches a headless server's log. The alert
//  names the token and the chat in its BODY, which is shown and never logged; the title,
//  which is logged, names neither.
//
//  Every field is read through the scope when it is needed, never copied at start, so a
//  change to who may reach the endpoint is in force on the next request and `apply` restarts
//  nothing. A restart would also empty the read budget, which a person changing an unrelated
//  field did not ask for.
//
//  This service never sees a token. The router's MCP stage checks one against the registry
//  and hands the endpoint a caller that is already authenticated; what is held here from the
//  registry is the last-use debounce, which a clean stop writes out.
//
//  See `docs/MCP.md`.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBHandlers
import BBIMessage
import BBInterfaces
import BBMCP
import BBServiceKit
import BBSettings
import Foundation
import Logging

/// What the MCP service publishes while it runs: the endpoint the route hands requests to,
/// and the operator's choice of who may reach it.
///
/// One value, so the two are published and withdrawn together: an exposure setting read
/// from a service that is not running would be a second answer to "is MCP on".
struct MCPRuntime: Sendable {
  let endpoint: any MCPEndpointServing
  /// Asked per request, before the credential is read.
  let exposure: @Sendable () async -> MCPExposure
}

/// The route's seam (`MCPEndpointServing`) over the protocol layer's endpoint.
///
/// The transport's vocabulary on one side and the protocol layer's on the other, and neither
/// module may import the other, so the translation lives here. It is all this type does: the
/// principal's scopes become the caller's grants by their raw strings, a scope no MCP grant
/// maps to is dropped, and a request from beyond the local network is marked remote.
struct MCPEndpointAdapter: MCPEndpointServing {

  let endpoint: MCPEndpoint

  func handle(
    _ request: MCPEndpointRequest, caller: MCPEndpointCaller
  ) async -> MCPEndpointResponse {
    let response = await endpoint.handle(
      MCPHTTPRequest(
        method: request.method, headers: request.headers, body: request.body ?? Data()),
      caller: Self.caller(caller))
    // The content type travels beside the headers on this side of the seam.
    let contentType = response.headers.first { $0.key.lowercased() == "content-type" }?.value
    return MCPEndpointResponse(
      status: response.status,
      headers: response.headers.filter { $0.key.lowercased() != "content-type" },
      body: response.body.isEmpty ? nil : response.body,
      contentType: response.body.isEmpty ? nil : contentType)
  }

  static func caller(_ caller: MCPEndpointCaller) -> MCPCaller {
    MCPCaller(
      clientID: String(caller.clientID),
      scopes: caller.principal.scopes.map(\.rawValue),
      clientAddress: caller.clientAddress,
      isRemote: caller.reach.isRemote,
      auditContext: caller.audit)
  }
}

/// What the MCP service reads, records and publishes through.
///
/// A value rather than a composition of capabilities, so the endpoint can be built in a test
/// from the things it reaches: the interfaces it reads, the token registry it checks a send
/// against, and where its runtime is published.
struct MCPServiceHost: Sendable {
  /// Asked for this service's own scope.
  let scopes: any ScopedSettingsProviding
  /// The interfaces, resolved per tool call: the helper and the read path move while the
  /// endpoint runs.
  let interfaces: @Sendable () async -> ServerInterfaces?
  /// The server's one contact interface, for `find_contact` and the names beside an address.
  /// Not taken from `interfaces`, which is nil without Full Disk Access that contacts do not
  /// need.
  let contacts: ContactInterface
  /// Whether the Messages helper is connected now, for `get_server_status`.
  let isHelperConnected: @Sendable () async -> Bool
  let searchIndex: SearchIndexStore
  let auditLog: AuditRecorder
  /// The access tokens, held for the allowlist and the name a send is checked against, and
  /// for writing a token's last use out on stop.
  let mcpClients: MCPClientRegistry
  let publisher: any RuntimePublishing
  let alerts: AlertCenter
  let logger: Logger
}

extension MCPServiceHost {
  /// The composition root's projection.
  init(_ context: AppContext) {
    self.init(
      scopes: context,
      interfaces: { await context.interfaces() },
      contacts: context.contactInterface,
      isHelperConnected: { await context.isHelperConnected },
      searchIndex: context.searchIndex, auditLog: context.auditLog,
      mcpClients: context.mcpClients, publisher: context, alerts: context.alerts,
      logger: context.logger)
  }
}

actor MCPService: Service, ConfigurableService {
  static let manifest = BuiltInManifests.mcp

  typealias Host = MCPServiceHost

  private let host: Host
  private let scoped: ScopedSettings
  private let logger: Logger
  private let clients: MCPClientRegistry
  /// Where the runtime is handed over, and taken back on stop.
  private let published: PublishedSlot<MCPRuntime>
  /// What the sending tools send through, when it is not the interfaces. A test's, so the
  /// composed route can be driven to a send that reaches no Messages.
  private let sendTarget: (any MCPSendTarget)?

  init(host: Host) {
    self.init(host: host, sendTarget: nil)
  }

  init(host: Host, sendTarget: (any MCPSendTarget)?) {
    self.host = host
    self.sendTarget = sendTarget
    self.scoped = host.scopes.scopedSettings(for: Self.manifest)
    self.logger = host.logger
    self.clients = host.mcpClients
    self.published = PublishedSlot(.mcpRuntime, in: host.publisher)
  }

  func start() async throws {
    let host = self.host
    let scoped = self.scoped
    let audit = AuditMCPToolBridge(recorder: host.auditLog)
    let source = InterfaceDataSource(
      interfaces: host.interfaces, contacts: host.contacts,
      status: { await Self.status(host: host) })
    let endpoint = MCPEndpoint(
      data: source,
      sending: MCPSendGate(
        target: sendTarget ?? source,
        controls: Self.sendControls(host: host, scoped: scoped, audit: audit)),
      logger: logger,
      observer: { audit.toolCalled($0) })
    await published.publish(
      MCPRuntime(
        endpoint: MCPEndpointAdapter(endpoint: endpoint),
        exposure: { Self.exposure(stored: await scoped.own(\MCPFields.exposure)) }))
    logger.info("The MCP server is answering")
  }

  func stop() async {
    // Withdrawn first: a request already inside a tool finishes, and the next one meets the
    // gate's 403.
    await published.withdraw()
    // A token's last use waits on a debounce. Written out here, or a server stopped within
    // that wait forgets the use.
    await clients.flush()
  }

  /// Nothing restarts: see the header.
  func apply(_ change: SettingsChange) async throws -> ReloadAction { .none }

  var health: ServiceHealth { get async { .running } }

  /// The stored exposure, or this Mac only for a value that is unset or is not one of the
  /// three: the narrowest answer, so a value nobody can read admits nobody from outside.
  static func exposure(stored: String) -> MCPExposure {
    MCPExposure(rawValue: stored) ?? .thisMac
  }

  // MARK: - Sending

  /// What the sending rules ask of this server, each read when a send needs it.
  static func sendControls(
    host: MCPServiceHost, scoped: ScopedSettings, audit: AuditMCPToolBridge
  ) -> MCPSendControls {
    MCPSendControls(
      isSendingAllowed: { await scoped.own(\MCPFields.allowSending) },
      sendsPerHour: { MCPSendLimiter.limit(await scoped.own(\MCPFields.sendsPerHour)) },
      allowlist: { await allowlist(of: $0, host: host) },
      refused: { audit.sendRefused($0) },
      sent: { notice in
        // Read per send, so switching the notification off silences the next one.
        guard await scoped.own(\MCPFields.notifyOnSend) else { return }
        await host.alerts.raise(
          sendAlert(for: notice, tokenName: await tokenName(of: notice.clientID, host: host)))
      })
  }

  /// The chats the token with this row id may send to.
  ///
  /// A row that is missing or cannot be read answers an empty list, which allows nothing.
  /// "No allowlist" is the wider answer and is given only by a row that says so.
  static func allowlist(
    of clientID: String, host: MCPServiceHost
  ) async -> MCPChatAllowlist {
    guard let id = Int64(clientID) else { return .chats([]) }
    do {
      guard let client = try await host.mcpClients.client(id: id) else { return .chats([]) }
      return client.allowedChats.map(MCPChatAllowlist.chats) ?? .unrestricted
    } catch {
      host.logger.error(
        "Could not read an MCP access token's chat allowlist; its sends are refused",
        metadata: [
          "mcp_client_id": .string(clientID), "error_type": .string("\(type(of: error))"),
        ])
      return .chats([])
    }
  }

  /// The name the operator gave the token, for the notification. Nil when the row cannot be
  /// read, which costs the notification a name and nothing else, and is logged.
  private static func tokenName(
    of clientID: String, host: MCPServiceHost
  ) async -> String? {
    guard let id = Int64(clientID) else { return nil }
    do {
      return try await host.mcpClients.client(id: id)?.name
    } catch {
      host.logger.warning(
        "Could not read an MCP access token's name for a send notification",
        metadata: [
          "mcp_client_id": .string(clientID), "error_type": .string("\(type(of: error))"),
        ])
      return nil
    }
  }

  /// The notification one send raises.
  ///
  /// Not coalesced: each send is its own row, so the drawer is a list of what was sent where
  /// and a second send to another chat is not hidden behind a count. The title is written to
  /// the log by the alert center, so it names neither the token nor the chat. The body is
  /// shown and never logged, and that is where both are.
  static func sendAlert(for notice: MCPSendNotice, tokenName: String?) -> UserAlert {
    let isReaction = notice.tool == MCPSendTools.reactToMessage.name
    let who = tokenName.map { "The assistant using the access token \"\($0)\"" } ?? "An assistant"
    return UserAlert(
      severity: .info,
      title: isReaction ? "An AI assistant sent a reaction" : "An AI assistant sent a message",
      body: "\(who) \(isReaction ? "reacted to a message" : "sent a message") in "
        + "\(notice.chatName). Sending by assistants is switched on and off, and each "
        + "token revoked, under Integrations, MCP Server.",
      source: .integrations,
      diagnostics: Diagnostics(
        code: MCPAlertCode.sent, context: ["mcp_client_id": .string(notice.clientID)]),
      actions: [.openSettings(.features)]
    )
  }

  /// What `get_server_status` reports. Nothing here says how to reach the server.
  static func status(host: MCPServiceHost) async -> MCPServerStatus {
    MCPServerStatus(
      serverVersion: AppVersion.current,
      macOSVersion: macOSVersion,
      searchIndexReady: await searchIndexReady(host.searchIndex),
      reactionsAvailable: await host.isHelperConnected())
  }

  /// Whether the search index has walked the whole table. An index that is switched off is
  /// not open and throws, which is the same answer to an assistant as one still being built:
  /// a search may miss messages.
  private static func searchIndexReady(_ index: SearchIndexStore) async -> Bool {
    do {
      return try await index.isBackfillComplete()
    } catch {
      return false
    }
  }

  /// `major.minor.patch`, from the structured version rather than the localized string.
  private static var macOSVersion: String {
    let version = ProcessInfo.processInfo.operatingSystemVersion
    return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
  }
}
