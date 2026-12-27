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
//  which is logged, names neither. A scheduled message is announced the same way when it is
//  queued, with the time it is due.
//
//  **A message an assistant scheduled is asked about again when it is due.** The scheduler
//  is another service and cannot read this one's fields, so it asks the composition root,
//  which asks `scheduledSendRefusal(of:host:now:)` here: Allow Sending, then the token's row.
//  It reads the fields and the row directly rather than through the running endpoint, so a
//  message that came due while the server was down is judged on its first sweep at launch,
//  whichever service starts first. Its send is then made through `followScheduledSend`, so the
//  assistant does not hear its own message.
//
//  **New messages reach an assistant through the event bus.** While this service runs, an
//  `MCPEventSink` of its own notes each one in the endpoint's `MCPEventLog`, and `events/poll`
//  answers from that. It shares the bus with webhooks and push and depends on neither.
//
//  Every field is read through the scope when it is needed, never copied at start, so a
//  change to who may reach the endpoint is in force on the next request and `apply` restarts
//  nothing. A restart would also empty the read budget, which a person changing an unrelated
//  field did not ask for.
//
//  This service never sees a token. The router's MCP stage checks one against the registry
//  and hands the endpoint a caller that is already authenticated; what is held here from the
//  registry is the last-use debounce, which a clean stop writes out, and where the endpoint's
//  refusal of the stdio bridge is reported (`MCPRefusal`).
//
//  **Its health says whether an assistant could connect.** An endpoint with no token that
//  still works answers every request with a 401, and a row reading as running hid that, so
//  with none it reports inactive and says why (`health(of:now:)`). A token is minted and
//  revoked by paths the registry does not perform (the app, the command line), so the table
//  is followed and each change reported; a token that lapses on the clock writes nothing,
//  and the registry's periodic sweep is what notices it. When a token was last used is the
//  token list's to show, not the health's: a running service's row says nothing at all.
//
//  See `docs/MCP.md`.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCore
import BBDiagnostics
import BBEvents
import BBHandlers
import BBIMessage
import BBInterfaces
import BBLicenseModel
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
  /// Whether a request marked as the stdio bridge's is answered. Asked per request, before
  /// the credential is read, so a refused bridge is never counted as a token's use.
  let allowsStdioBridge: @Sendable () async -> Bool
  /// Makes a send an assistant scheduled, now that it is due, so the event log follows it
  /// like any other of the assistant's.
  let followScheduledSend:
    @Sendable (
      MessageSender.SendTextRequest, @Sendable () async throws -> MessageSender.SendOutcome
    ) async throws -> Void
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
      contentType: response.body.isEmpty ? nil : contentType, isRoutine: response.isRoutine)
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
  /// Where `schedule_message` queues a message: the scheduled messages every other caller
  /// lists, in `app.db`.
  let schedule: ScheduleInterface
  /// The folder `send_attachment` takes a file from and `save_attachment` puts one in. A test
  /// gives its own: stopping the service deletes what was saved there.
  var outgoing: OutgoingFiles
  /// Makes a FaceTime link, for `create_facetime_link`.
  let faceTime: @Sendable () async -> FaceTimeInterface
  /// The gate the interfaces ask, for refusing a paid tool before its send is counted.
  let subscription: SubscriptionGate
  /// Whether the Messages helper is connected now, for `get_server_status`.
  let isHelperConnected: @Sendable () async -> Bool
  let searchIndex: SearchIndexStore
  let auditLog: AuditRecorder
  /// The access tokens, held for the allowlist and the name a send is checked against, for
  /// writing a token's last use out on stop, and for the health.
  let mcpClients: MCPClientRegistry
  /// Told when the token table changes, which moves the health without the registry knowing.
  let healthReporter: any HealthChangeReporting
  /// Where new messages are heard of.
  let events: EventBus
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
      schedule: context.schedule,
      outgoing: OutgoingFiles(uploads: context.uploads),
      faceTime: { await context.faceTimeInterface() },
      subscription: context.license.gate(),
      isHelperConnected: { await context.isHelperConnected },
      searchIndex: context.searchIndex, auditLog: context.auditLog,
      mcpClients: context.mcpClients, healthReporter: context,
      events: context.events, publisher: context,
      alerts: context.alerts, logger: context.logger)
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
  /// Follows the token table, so a token minted or revoked moves the health at once.
  private let tableFollow = OwnedTask()
  private let savedFileSweep = OwnedTask()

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
      status: { await Self.status(host: host) }, scheduling: host.schedule,
      outgoing: host.outgoing, faceTime: host.faceTime)
    do {
      try host.outgoing.prepare()
    } catch {
      // Everything but sending a file still works, and that says the folder is missing.
      logger.warning(
        "The folder assistants send files from could not be made",
        metadata: ["error": .string(DiagnosticText.sentence(for: error))])
    }
    let log = MCPEventLog()
    let endpoint = MCPEndpoint(
      data: source,
      sending: MCPSendGate(
        target: sendTarget ?? source,
        controls: Self.sendControls(host: host, scoped: scoped, audit: audit, log: log)),
      readableChats: { await Self.readableChats(of: $0, host: host) },
      events: log,
      subscription: host.subscription,
      logger: logger,
      observer: { audit.toolCalled($0) })
    // Before the endpoint is published, so no message falls between an assistant's first
    // poll and the sink.
    await host.events.register(MCPEventSink(source: source, log: log, logger: logger))
    await published.publish(
      MCPRuntime(
        endpoint: MCPEndpointAdapter(endpoint: endpoint),
        exposure: { MCPExposure(stored: await scoped.own(\MCPFields.exposure)) },
        // Read per request, so switching it off cuts off a bridge that is already running.
        allowsStdioBridge: { await scoped.own(\MCPFields.allowStdioBridge) },
        followScheduledSend: { [logger] in
          try await Self.follow($0, in: log, source: source, logger: logger, $1)
        }))
    logger.info("The MCP server is answering")
    followTokens()
    savedFileSweep.runPeriodically(every: .seconds(3_600)) { [outgoing = host.outgoing, logger] in
      Self.discardSaved(
        in: outgoing, before: Date().addingTimeInterval(-OutgoingFiles.savedLifetime),
        logger: logger)
    }
  }

  private static func discardSaved(in outgoing: OutgoingFiles, before cutoff: Date, logger: Logger)
  {
    do {
      let count = try outgoing.discardSaved(before: cutoff)
      if count > 0 {
        logger.debug(
          "Deleted attachments saved for assistants", metadata: ["count": .stringConvertible(count)]
        )
      }
    } catch {
      logger.warning(
        "Attachments saved for assistants could not be cleaned up",
        metadata: ["error": .string(DiagnosticText.sentence(for: error))])
    }
  }

  /// Reports the token table, now and after every change to it.
  ///
  /// The first element is reported too, though it is usually the table the registry has
  /// just read: a token minted between `start()` and the observation's first read is folded
  /// into that element, and skipping it would lose the change. A report that moves nothing
  /// costs one read, and the registry publishes nothing unchanged.
  private func followTokens() {
    let clients = self.clients
    let reporter = host.healthReporter
    let logger = self.logger
    tableFollow.run {
      do {
        for try await _ in clients.changes() {
          await reporter.serviceHealthDidChange(Self.id)
        }
      } catch {
        // The table could not be followed. The health getter reads it again and reports
        // what it finds, and the registry's periodic sweep calls it.
        logger.debug(
          "Stopped following the MCP access tokens",
          metadata: ["error_type": .string("\(type(of: error))")])
      }
    }
  }

  func stop() async {
    // Withdrawn first: a request already inside a tool finishes, and the next one meets the
    // gate's 403.
    await published.withdraw()
    await host.events.unregister(.mcp)
    await tableFollow.stop()
    await savedFileSweep.stop()
    // All of them: with the service off nothing would delete them, and a copy of somebody's
    // attachment would stay. An assistant can save one again.
    Self.discardSaved(in: host.outgoing, before: .distantFuture, logger: logger)
    // A token's last use waits on a debounce. Written out here, or a server stopped within
    // that wait forgets the use.
    await clients.flush()
  }

  /// Nothing restarts: see the header.
  func apply(_ change: SettingsChange) async throws -> ReloadAction { .none }

  var health: ServiceHealth {
    get async {
      do {
        return Self.health(of: try await clients.clients(), now: Date())
      } catch {
        // Not logged: the sweep asks every few minutes, and the token page says the same
        // read failed. Verifying a token reads the same table, so nothing could connect.
        return .degraded(reason: "its access tokens could not be read")
      }
    }
  }

  /// Inactive while no token could connect, and running otherwise. Inactive rather than
  /// degraded: nothing is wrong with the server, and the endpoint has nothing to do, as the
  /// webhook sink has with no webhooks.
  static func health(of clients: [MCPClientRecord], now: Date) -> ServiceHealth {
    if clients.contains(where: { !$0.isRevoked && !$0.isExpired(at: now) }) { return .running }
    return clients.isEmpty
      ? .inactive(reason: "no access tokens yet; an assistant needs one to connect")
      : .inactive(reason: "every access token is revoked or expired")
  }

  // MARK: - Sending

  /// What the sending rules ask of this server, each read when a send needs it.
  static func sendControls(
    host: MCPServiceHost, scoped: ScopedSettings, audit: AuditMCPToolBridge,
    log: MCPEventLog
  ) -> MCPSendControls {
    MCPSendControls(
      isSendingAllowed: { await scoped.own(\MCPFields.allowSending) },
      sendsPerHour: { MCPSendLimiter.limit(await scoped.own(\MCPFields.sendsPerHour)) },
      allowlist: { await allowlist(of: $0, host: host) },
      refused: { audit.sendRefused($0) },
      sending: { try await log.following($0, $1) },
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
    await chats(of: clientID, host: host) { $0.allowedChats }
  }

  /// The chats the token with this row id may read, by the same rule.
  static func readableChats(
    of clientID: String, host: MCPServiceHost
  ) async -> MCPChatAllowlist {
    await chats(of: clientID, host: host) { $0.readableChats }
  }

  private static func chats(
    of clientID: String, host: MCPServiceHost, _ list: (MCPClientRecord) -> [String]?
  ) async -> MCPChatAllowlist {
    guard let id = Int64(clientID) else { return .chats([]) }
    do {
      guard let client = try await host.mcpClients.client(id: id) else { return .chats([]) }
      return list(client).map(MCPChatAllowlist.chats) ?? .unrestricted
    } catch {
      host.logger.error(
        "Could not read an MCP access token's chat list; it is allowed no chat",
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

  /// The notification one send raises, or one scheduled message.
  ///
  /// Not coalesced: each send is its own row, so the drawer is a list of what was sent where
  /// and a second send to another chat is not hidden behind a count. The title is written to
  /// the log by the alert center, so it names neither the token nor the chat. The body is
  /// shown and never logged, and that is where both are, with the time a scheduled message
  /// is due in `timeZone`, this Mac's unless a test says otherwise.
  static func sendAlert(
    for notice: MCPSendNotice, tokenName: String?, timeZone: TimeZone = .current
  ) -> UserAlert {
    let who = tokenName.map { "The assistant using the token \"\($0)\"" } ?? "An assistant"
    let title: String
    let action: String
    if let due = notice.scheduledFor {
      var style = Date.FormatStyle(date: .abbreviated, time: .shortened)
      style.timeZone = timeZone
      let ends = notice.repeats?.endsAt.map {
        ", repeating until \($0.formatted(date: .abbreviated, time: .omitted))"
      }
      title = "An AI assistant scheduled a \(ends == nil ? "" : "repeating ")message"
      action =
        "scheduled a message in the chat \"\(notice.chatName ?? "")\" for \(due.formatted(style))\(ends ?? ""). "
        + (notice.scheduler == .sendLater
          ? "It is waiting in the chat in Messages, where it can be canceled before then"
          : "It is listed under Scheduled Messages, where it can be deleted before then")
    } else {
      let deed = deeds[notice.tool] ?? Deed("sent a message")
      title = "An AI assistant \(deed.words)"
      action = notice.chatName.map { "\(deed.words) \(deed.chat) \"\($0)\"" } ?? deed.words
    }
    return UserAlert(
      severity: .info,
      title: title,
      body: "\(who) \(action). You can turn off Allow Sending or revoke the token at any time.",
      source: .integrations,
      diagnostics: Diagnostics(
        code: MCPAlertCode.sent, context: ["mcp_client_id": .string(notice.clientID)]),
      actions: [.openSettings(.mcpServer)]
    )
  }

  /// What a tool did, as a sentence about it says so, and what joins that to the chat's name.
  struct Deed: ExpressibleByStringLiteral {
    let words: String
    let chat: String

    init(_ words: String, chat: String = "in the chat") {
      self.words = words
      self.chat = chat
    }

    init(stringLiteral words: String) { self.init(words) }
  }

  static let deeds: [String: Deed] = [
    MCPSendTools.sendMessage.name: "sent a message",
    MCPSendTools.scheduleMessage.name: "scheduled a message",
    MCPSendTools.sendAttachment.name: "sent a file",
    MCPSendTools.reactToMessage.name: "changed a reaction",
    MCPMessageTools.editMessage.name: "edited a message",
    MCPMessageTools.unsendMessage.name: "unsent a message",
    MCPPollTools.createPoll.name: "sent a poll",
    MCPPollTools.voteInPoll.name: "voted in a poll",
    MCPPollTools.addPollOption.name: "added a choice to a poll",
    MCPScheduledTools.cancelScheduledMessage.name: "canceled a scheduled message",
    MCPChatTools.startChat.name: Deed("started a chat", chat: "with"),
    MCPChatTools.addPerson.name: "added a person to a group",
    MCPChatTools.removePerson.name: "removed a person from a group",
    MCPChatTools.renameGroup.name: Deed("renamed a group", chat: "that was called"),
    MCPChatTools.markChatRead.name: "changed what is marked read",
    MCPChatTools.pinChat.name: "changed what is pinned",
    MCPChatTools.muteChat.name: "changed what is muted",
    MCPChatTools.createFaceTimeLink.name: "made a FaceTime link",
  ]

  // MARK: - A scheduled message, when it is due

  /// Why a message the token `clientID`'s assistant scheduled may not be sent at `now`, or
  /// nil when it may.
  ///
  /// The rules that can change after a message is queued and that a person changes to stop
  /// an assistant: the switch, the token's row, and its chat allowlist (narrowing an
  /// allowlist stops messages already queued for a removed chat, including repeating
  /// schedules). Reach and the rate limit were judged when it was queued and are not asked
  /// again. A row or chat list that cannot be read refuses: the unreadable case must not be
  /// the one that sends.
  static func scheduledSendRefusal(
    of clientID: String, chatGUID: String? = nil, host: MCPServiceHost, now: Date
  ) async -> AssistantScheduleRefusal? {
    let scoped = host.scopes.scopedSettings(for: Self.manifest)
    guard await scoped.own(\MCPFields.allowSending) else { return .sendingDisabled }
    guard let id = Int64(clientID) else { return .tokenGone }
    let client: MCPClientRecord?
    do {
      client = try await host.mcpClients.client(id: id)
    } catch {
      host.logger.error(
        "Could not read the MCP access token that scheduled a message; it is not sent",
        metadata: [
          "mcp_client_id": .string(clientID), "error_type": .string("\(type(of: error))"),
        ])
      return .tokenUnreadable
    }
    guard let client else { return .tokenGone }
    if client.isRevoked { return .tokenRevoked }
    if client.isExpired(at: now) { return .tokenExpired }
    guard client.grants.contains(.send) else { return .grantRemoved }
    if let allowedChats = client.allowedChats, let chatGUID {
      guard await isChatAllowed(chatGUID, in: allowedChats, host: host) else {
        return .chatNotAllowed
      }
    }
    return nil
  }

  /// Whether `chatGUID` resolves to the same `chat.db` row as any entry in `allowedChats`.
  /// Resolved through `ChatInterface.find(guid:)` rather than comparing GUID strings directly,
  /// failing closed if `chat.db` cannot be queried.
  private static func isChatAllowed(
    _ chatGUID: String, in allowedChats: [String], host: MCPServiceHost
  ) async -> Bool {
    guard !allowedChats.isEmpty, let interfaces = await host.interfaces() else { return false }
    do {
      guard let target = try await interfaces.chat.find(guid: chatGUID) else { return false }
      for entry in allowedChats {
        if let allowed = try await interfaces.chat.find(guid: entry),
          allowed.row.rowID == target.row.rowID
        {
          return true
        }
      }
      return false
    } catch {
      host.logger.error(
        "Could not verify an MCP access token's chat allowlist for a scheduled message",
        metadata: ["error_type": .string("\(type(of: error))")])
      return false
    }
  }

  /// Makes a scheduled message's send as one of the assistant's own.
  private static func follow(
    _ request: MessageSender.SendTextRequest, in log: MCPEventLog, source: InterfaceDataSource,
    logger: Logger, _ send: @Sendable () async throws -> MessageSender.SendOutcome
  ) async throws {
    var chatRow: Int64?
    do {
      chatRow = try await source.chat(request.chatGUID).row
    } catch {
      // Sent all the same: the message is then recognized in any chat, and whether this one
      // can be sent to is the send's to say.
      logger.debug(
        "Could not look up a scheduled message's chat for the event log",
        metadata: ["error_type": .string("\(type(of: error))")])
    }
    _ = try await log.following(MCPExpectedSend(text: request.text, chatRow: chatRow)) {
      InterfaceDataSource.sent(try await send())
    }
  }

  /// What `get_server_status` reports. Nothing here says how to reach the server.
  static func status(host: MCPServiceHost) async -> MCPServerStatus {
    MCPServerStatus(
      serverVersion: AppVersion.current,
      macOSVersion: macOSVersion,
      searchIndexReady: await searchIndexReady(host.searchIndex),
      privateAPIConnected: await host.isHelperConnected())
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
