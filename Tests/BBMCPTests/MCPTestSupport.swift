//  MCPTestSupport
//  A scripted data source and a harness that speaks both protocol eras to the endpoint.
//
//  The endpoint's own rules (framing, grants, ceilings, cursors, the budget, the sanitizer)
//  are asserted against `ScriptedDataSource`, which holds values and answers from them, so
//  a failure here is about the protocol layer and not about a schema. The adapter over the
//  real interfaces is `InterfaceDataSourceTests`.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBInterfaces
import BBLicenseModel
import BBMCP
import Foundation
import Testing

/// A data source that answers from what a test put in it.
final class ScriptedDataSource: MCPDataSource {

  struct Script: Sendable {
    var status = MCPServerStatus(
      serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: true,
      privateAPIConnected: false)
    var chats: [MCPChat] = []
    /// Newest first, by chat.
    var messages: [String: [MCPMessage]] = [:]
    var contacts: [MCPContact] = []
    var contactsDisabled = false
    var unavailable = false
    /// The largest `limit` any read was asked for.
    var largestLimit = 0
    var searches: [MCPMessageSearch] = []
    /// The end of the window each search was given.
    var searchedUntil: [Date?] = []
    var unanswered: [MCPRecentMessage] = []
    var unansweredQueries: [MCPUnansweredQuery] = []
    /// The messages, by id, that a read across chats treats as unread.
    var unread: Set<String> = []
    /// What each read across chats was asked for.
    var recentReads: [(since: Date, unreadOnly: Bool)] = []
    /// The pictures `get_attachment` can return, by attachment id.
    var images: [String: MCPAttachmentImage] = [:]
    /// What an attachment id is refused with instead. An id in neither is unknown.
    var imageRefusals: [String: MCPDataError] = [:]
    /// What `save_attachment` answers, by attachment id. An id in neither is unknown.
    var saved: [String: MCPSavedAttachment] = [:]
    /// The token each file was saved for.
    var savedFor: [String] = []
    /// The bounds each picture was asked for under.
    var imageBounds: [MCPImageBounds] = []
    /// The row of each chat, for what is judged by row.
    var rows: [String: Int64] = [:]
    /// The polls `get_poll` can return, by message id, and the chat each is in.
    var polls: [String: (chat: String, poll: MCPPoll)] = [:]
    var scheduled: [MCPScheduledMessage] = []
    var usesSendLater = true
    /// What `reaction.added` and `poll.voted` can read.
    var reactions: [MCPReactionEvent] = []
    var votes: [MCPVoteEvent] = []
    /// The chats the owner has with themself.
    var ownChats: [String] = []
  }

  /// The chats this source shows; see `MCPDataSource.limited(to:)`.
  private let readable: MCPChatAllowlist

  let script: Locked<Script>

  init(_ script: Script = Script()) {
    self.script = Locked(script)
    self.readable = .unrestricted
  }

  private init(sharing script: Locked<Script>, readable: MCPChatAllowlist) {
    self.script = script
    self.readable = readable
  }

  func limited(to chats: MCPChatAllowlist) -> any MCPDataSource {
    ScriptedDataSource(sharing: script, readable: chats)
  }

  func readableChatRows() async throws -> Set<Int64>? {
    guard case .chats(let chats) = readable else { return nil }
    return Set(chats.compactMap { script.value.rows[$0] })
  }

  func ownChatIDs() async throws -> [String] {
    try script.withLock { script in
      if script.unavailable { throw MCPDataError.messagesUnavailable }
      return script.ownChats
    }
  }

  func chatRow(_ chatID: String) async throws -> Int64 {
    let row = script.value.rows[chatID]
    if let allowed = try await readableChatRows() {
      guard let row, allowed.contains(row) else { throw MCPDataError.chatNotReadable }
    }
    guard let row else { throw MCPDataError.unknownChat }
    return row
  }

  func poll(_ messageID: String, inChat chatID: String) async throws -> MCPPoll {
    _ = try await chatRow(chatID)
    guard let found = script.value.polls[messageID], found.chat == chatID else {
      throw MCPToolFailure("no such poll")
    }
    return found.poll
  }

  func scheduledMessages() async throws -> MCPScheduledMessages {
    MCPScheduledMessages(script.value.scheduled, includesSendLater: script.value.usesSendLater)
  }

  func arrival(_ messageID: String) async throws -> MCPArrival? { nil }

  func messages(withIDs ids: [String]) async throws -> [MCPRecentMessage] {
    try script.withLock { script in
      if script.unavailable { throw MCPDataError.messagesUnavailable }
      return script.messages.values.flatMap { $0 }.filter { ids.contains($0.id) }.map {
        MCPRecentMessage(message: $0, chat: MCPChat(id: $0.chatID ?? ""))
      }
    }
  }

  func reactions(withIDs ids: [String]) async throws -> [MCPReactionEvent] {
    script.value.reactions.filter { ids.contains($0.event.message.id) }
  }

  func votes(withIDs ids: [String]) async throws -> [MCPVoteEvent] {
    script.value.votes.filter { ids.contains($0.event.message.id) }
  }

  func status() async -> MCPServerStatus { script.value.status }

  func chats(limit: Int, offset: Int) async throws -> [MCPChat] {
    try script.withLock { script in
      if script.unavailable { throw MCPDataError.messagesUnavailable }
      script.largestLimit = max(script.largestLimit, limit)
      return Array(script.chats.dropFirst(offset).prefix(limit))
    }
  }

  func messages(
    inChat chatID: String, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    try script.withLock { script in
      script.largestLimit = max(script.largestLimit, limit)
      guard let all = script.messages[chatID] else { throw MCPDataError.unknownChat }
      return Self.window(all, before: before, limit: limit, offset: offset)
    }
  }

  func search(
    _ search: MCPMessageSearch, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    try script.withLock { script in
      script.largestLimit = max(script.largestLimit, limit)
      script.searches.append(search)
      script.searchedUntil.append(before)
      if let chatID = search.chatID, script.messages[chatID] == nil {
        throw MCPDataError.unknownChat
      }
      let pool =
        search.chatID.flatMap { script.messages[$0] } ?? script.messages.values.flatMap { $0 }
      let hits =
        pool
        .filter { message in
          search.text.map { (message.text ?? "").localizedCaseInsensitiveContains($0) } ?? true
        }
        .sorted { ($0.sentAt ?? .distantPast) > ($1.sentAt ?? .distantPast) }
      return Self.window(hits, before: before, limit: limit, offset: offset)
    }
  }

  func sentAt(_ messageID: String, inChat chatID: String) async throws -> Date? {
    script.value.messages[chatID]?.first { $0.id == messageID }?.sentAt
  }

  func messages(inChat chatID: String, after: Date, limit: Int) async throws -> [MCPMessage] {
    let all = script.value.messages[chatID] ?? []
    return Array(all.reversed().filter { ($0.sentAt ?? .distantPast) >= after }.prefix(limit))
  }

  func unanswered(
    _ query: MCPUnansweredQuery, limit: Int, offset: Int
  ) async throws -> [MCPRecentMessage] {
    script.withLock { script in
      script.unansweredQueries.append(query)
      return Array(script.unanswered.dropFirst(offset).prefix(limit))
    }
  }

  func recentMessages(
    since: Date, unreadOnly: Bool, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPRecentMessage] {
    try script.withLock { script in
      if script.unavailable { throw MCPDataError.messagesUnavailable }
      script.largestLimit = max(script.largestLimit, limit)
      script.recentReads.append((since, unreadOnly))
      let unread = script.unread
      let pool = script.messages.values.flatMap { $0 }
        .filter { ($0.sentAt ?? .distantPast) >= since }
        .filter { !unreadOnly || (!$0.isFromMe && unread.contains($0.id)) }
        .sorted { ($0.sentAt ?? .distantPast) > ($1.sentAt ?? .distantPast) }
      let chats = Dictionary(script.chats.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
      return Self.window(pool, before: before, limit: limit, offset: offset).map { message in
        let chatID = message.chatID ?? ""
        return MCPRecentMessage(message: message, chat: chats[chatID] ?? MCPChat(id: chatID))
      }
    }
  }

  func contacts(matching query: String, limit: Int) async throws -> [MCPContact] {
    try script.withLock { script in
      if script.contactsDisabled { throw MCPDataError.contactsDisabled }
      return Array(
        script.contacts.filter { $0.name?.localizedCaseInsensitiveContains(query) == true }
          .prefix(limit))
    }
  }

  func attachmentImage(id: String, bounds: MCPImageBounds) async throws -> MCPAttachmentImage {
    try script.withLock { script in
      if script.unavailable { throw MCPDataError.messagesUnavailable }
      script.imageBounds.append(bounds)
      if let refusal = script.imageRefusals[id] { throw refusal }
      guard let image = script.images[id] else { throw MCPDataError.unknownAttachment }
      return image
    }
  }

  func saveAttachment(id: String, for client: String) async throws -> MCPSavedAttachment {
    try script.withLock { script in
      if let refusal = script.imageRefusals[id] { throw refusal }
      guard let saved = script.saved[id] else { throw MCPDataError.unknownAttachment }
      script.savedFor.append(client)
      return saved
    }
  }

  private static func window(
    _ rows: [MCPMessage], before: Date?, limit: Int, offset: Int
  ) -> [MCPMessage] {
    let eligible = rows.filter { row in
      guard let before, let sent = row.sentAt else { return true }
      return sent <= before
    }
    return Array(eligible.dropFirst(offset).prefix(limit))
  }
}

/// A send target that sends nothing: it resolves the chats a test gave it, keeps what it
/// was asked to send, and answers each send with a numbered message.
final class ScriptedSendTarget: MCPSendTarget {

  /// One send, as the target was asked to make it.
  struct Sent: Equatable, Sendable {
    let chatID: String
    /// The text, or the reaction's name.
    let content: String
    /// The message reacted to. Nil for a text send.
    var messageID: String?
    /// When a scheduled message is due, and the token it was queued for. Nil for a send now.
    var scheduledFor: Date?
    var repeats: ScheduleInterface.Repeats?
    var clientID: String?
    /// Everything a text send carried besides its words. Nil for a plain one.
    var extras: MCPOutgoingText?
  }

  struct Script: Sendable {
    /// The row each chat identifier resolves to. Two identifiers with one row are one chat.
    var chats: [String: Int64] = [:]
    /// The messages in each chat row.
    var messages: [Int64: Set<String>] = [:]
    /// What a message is beyond being there. One left out is someone else's.
    var details: [String: MCPTargetMessage] = [:]
    /// The chat rows that are groups, and who is in each.
    var groups: [Int64: [String]] = [:]
    var started: [MCPNewChat] = []
    var changes: [MCPChatChange] = []
    var links = 0
    var faceTimeAvailable = true
    var privateAPIConnected = true
    var pollsAvailable = true
    /// The chat row each waiting scheduled message is for.
    var scheduled: [String: Int64] = [:]
    /// The files in the folder one is sent from.
    var files: [String: OutgoingFiles.File] = [:]
    var folder: String? = "~/outgoing"
    /// What takes a scheduled message.
    var scheduler = MCPScheduler.server
    /// What the next send throws, once.
    var failure: (any Error)?
    /// The error code Messages wrote on the next send's row, as a message it could not
    /// deliver carries one.
    var errorCode: Int?
    var sent: [Sent] = []
    /// Every chat identifier `chat(_:)` was asked for, in order.
    var lookups: [String] = []
  }

  let script: Locked<Script>
  private let clock: any BBClock

  init(_ script: Script, clock: any BBClock) {
    self.script = Locked(script)
    self.clock = clock
  }

  var sent: [Sent] { script.value.sent }

  func chat(_ chatID: String) async throws -> MCPChatReference {
    try script.withLock { script in
      script.lookups.append(chatID)
      guard let row = script.chats[chatID] else { throw MCPDataError.unknownChat }
      return MCPChatReference(
        row: row, name: "Chat \(row)", isGroup: script.groups[row] != nil,
        participants: script.groups[row] ?? [])
    }
  }

  func startChat(_ chat: MCPNewChat) async throws -> MCPSentMessage {
    script.withLock { script in
      script.started.append(chat)
      script.chats["any;-;new"] = 99
      return MCPSentMessage(id: "first", sentAt: clock.now, chatID: "any;-;new")
    }
  }

  func change(_ change: MCPChatChange, inChat chatID: String) async throws {
    script.withLock { $0.changes.append(change) }
  }

  func faceTimeLinksAvailable() async -> Bool { script.value.faceTimeAvailable }

  func makeFaceTimeLink() async throws -> String {
    script.withLock { $0.links += 1 }
    return "https://facetime.example.com/join"
  }

  func message(
    _ messageID: String, in chat: MCPChatReference
  ) async throws -> MCPTargetMessage? {
    let script = script.value
    guard script.messages[chat.row]?.contains(messageID) == true else { return nil }
    return script.details[messageID] ?? MCPTargetMessage(isFromMe: false)
  }

  func pollsAvailable() async -> Bool { script.value.pollsAvailable }

  func privateAPIConnected() async -> Bool { script.value.privateAPIConnected }

  func sendText(
    _ message: MCPOutgoingText, toChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(
      Sent(
        chatID: chatID, content: message.text,
        extras: message.needsPrivateAPI ? message : nil))
  }

  func outgoingFolder() async -> String? { script.value.folder }

  func outgoingFile(named name: String) async throws -> OutgoingFiles.File {
    guard let file = script.value.files[name] else { throw OutgoingFiles.Refusal.missing }
    return file
  }

  func sendFile(named name: String, toChat chatID: String) async throws -> MCPSentMessage {
    try record(Sent(chatID: chatID, content: name))
  }

  func react(
    _ reaction: MCPReactionRequest, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(
      Sent(chatID: chatID, content: reaction.name + (reaction.emoji ?? ""), messageID: messageID))
  }

  func edit(
    _ messageID: String, to text: String, formatting: [PhraseFormatting]
  ) async throws -> MCPSentMessage {
    var extras: MCPOutgoingText?
    if !formatting.isEmpty {
      extras = MCPOutgoingText(text: text)
      extras?.formatting = formatting
    }
    return try record(Sent(chatID: "edit", content: text, messageID: messageID, extras: extras))
  }

  func unsend(_ messageID: String) async throws -> MCPSentMessage {
    try record(Sent(chatID: "unsend", content: "", messageID: messageID))
  }

  func createPoll(
    title: String, options: [String], inChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(Sent(chatID: chatID, content: ([title] + options).joined(separator: "|")))
  }

  func vote(
    for optionIDs: [String], inPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(
      Sent(chatID: chatID, content: optionIDs.joined(separator: "|"), messageID: messageID))
  }

  func addOption(
    _ text: String, toPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(Sent(chatID: chatID, content: text, messageID: messageID))
  }

  func isScheduled(_ id: String, in chat: MCPChatReference) async throws -> Bool {
    script.value.scheduled[id] == chat.row
  }

  func cancelScheduled(_ id: String, inChat chatID: String) async throws -> MCPSentMessage {
    try record(Sent(chatID: "cancel \(chatID)", content: id))
  }

  func schedule(
    _ text: String, toChat chatID: String, at date: Date,
    repeating repeats: ScheduleInterface.Repeats?, forClient clientID: String
  ) async throws -> MCPSentMessage {
    try record(
      Sent(
        chatID: chatID, content: text, scheduledFor: date, repeats: repeats, clientID: clientID))
  }

  private func record(_ send: Sent) throws -> MCPSentMessage {
    let now = clock.now
    return try script.withLock { script in
      if let failure = script.failure {
        script.failure = nil
        throw failure
      }
      script.sent.append(send)
      guard let due = send.scheduledFor else {
        defer { script.errorCode = nil }
        return MCPSentMessage(
          id: "sent-\(script.sent.count)", sentAt: now, errorCode: script.errorCode)
      }
      return MCPSentMessage(
        id: "\(script.sent.count)", sentAt: nil, scheduledFor: due,
        scheduler: script.scheduler,
        repeats: send.repeats)
    }
  }
}

/// What the operator chose about sending, as a test sets it, and what the gate reported.
struct SendSettings: Sendable {
  var allowSending = true
  var sendsPerHour = MCPSendLimiter.standardLimit
  /// Each token's allowlist by its row id. A token with no entry carries none.
  var allowlists: [String: [String]] = [:]
  var refusals: [MCPSendRefusal] = []
  var notices: [MCPSendNotice] = []
  /// The audit context each refusal was reported in.
  var refusalContexts: [AuditContext?] = []
}

/// What the endpoint answered, with its body parsed.
struct MCPReply {
  let response: MCPHTTPResponse

  var status: Int { response.status }
  var json: JSONValue? {
    response.body.isEmpty ? nil : try? JSONValue.parse(response.body)
  }
  var result: JSONValue? { json?["result"] }
  var error: JSONValue? { json?["error"] }
  var errorCode: Int? { error?["code"]?.intValue }
  /// A tool result's structured content.
  var structured: JSONValue? { result?["structuredContent"] }
  var isToolError: Bool { result?["isError"]?.boolValue ?? false }
  /// The text of a tool result's first content block.
  var text: String? { result?["content"]?[0]?["text"]?.stringValue }
}

struct MCPHarness {
  static let chatA = "iMessage;-;someone@example.com"
  static let chatB = "iMessage;+;chat000000000000000001"
  static let modernVersion = "2026-07-28"

  let data: ScriptedDataSource
  let clock: ManualClock
  let endpoint: MCPEndpoint
  let records = Locked<[MCPToolCallRecord]>([])
  /// The audit context each observed tool call ran in.
  let contexts = Locked<[AuditContext?]>([])
  /// What the sending tools send through. Chat A and chat B exist; nothing else does.
  let target: ScriptedSendTarget
  let sending: Locked<SendSettings>
  /// What `events/poll` answers from. A test records into it as the server's sink does.
  let events: MCPEventLog
  /// The chats each token may read, by its row id. A token with no entry may read every chat.
  let readable = Locked<[String: [String]]>([:])

  /// - Parameter sending: nil builds the endpoint with no send gate at all, which is what a
  ///   caller that passes none gets: sending off.
  init(
    _ script: ScriptedDataSource.Script = .init(), readLimit: Int = 1_000,
    imageLimit: Int = MCPReadTools.imagesPerHour, sending settings: SendSettings? = nil,
    eventCapacity: Int = MCPEventLog.standardCapacity,
    target targetScript: ScriptedSendTarget.Script = .init(
      chats: [MCPHarness.chatA: 1, MCPHarness.chatB: 2],
      messages: [1: ["message-a"], 2: ["message-b"]]),
    subscription: SubscriptionGate = .unenforced
  ) {
    let data = ScriptedDataSource(script)
    let clock = ManualClock()
    let records = self.records
    let contexts = self.contexts
    let target = ScriptedSendTarget(targetScript, clock: clock)
    let readable = self.readable
    let events = MCPEventLog(capacity: eventCapacity, clock: clock)
    self.events = events
    let sending = Locked(settings ?? SendSettings(allowSending: false))
    self.data = data
    self.clock = clock
    self.target = target
    self.sending = sending
    let gate = settings.map { _ in
      MCPSendGate(
        target: target,
        controls: MCPSendControls(
          isSendingAllowed: { sending.value.allowSending },
          sendsPerHour: { sending.value.sendsPerHour },
          allowlist: { sending.value.allowlists[$0].map(MCPChatAllowlist.chats) ?? .unrestricted },
          refused: { refusal in
            sending.withLock {
              $0.refusals.append(refusal)
              $0.refusalContexts.append(AuditContext.current)
            }
          },
          sending: { try await events.following($0, $1) },
          sent: { notice in sending.withLock { $0.notices.append(notice) } }),
        clock: clock)
    }
    self.endpoint = MCPEndpoint(
      data: data, clock: clock, readBudget: MCPReadBudget(limit: readLimit, clock: clock),
      imageBudget: MCPReadBudget(limit: imageLimit, clock: clock), sending: gate,
      readableChats: { readable.value[$0].map(MCPChatAllowlist.chats) ?? .unrestricted },
      events: events, subscription: subscription, identity: .init(version: "9.9.9"),
      observer: { record in
        records.withLock { $0.append(record) }
        contexts.withLock { $0.append(AuditContext.current) }
      })
  }

  static func caller(
    _ grants: Set<MCPGrant> = [.read, .contacts], id: String = "client-1",
    isRemote: Bool = false
  ) -> MCPCaller {
    MCPCaller(
      clientID: id, grants: grants, clientAddress: "127.0.0.1", isRemote: isRemote,
      auditContext: AuditContext(
        actor: .client(address: "127.0.0.1"), source: .http, requestID: "request-1",
        route: "POST /api/v2/mcp"))
  }

  static func body(_ value: JSONValue) -> Data {
    (try? value.serialize()) ?? Data()
  }

  func send(
    _ body: Data, method: String = "POST", headers: [String: String] = [:],
    caller: MCPCaller = MCPHarness.caller()
  ) async -> MCPReply {
    var all = ["Content-Type": "application/json", "Accept": "application/json, text/event-stream"]
    for (name, value) in headers { all[name] = value }
    return MCPReply(
      response: await endpoint.handle(
        MCPHTTPRequest(method: method, headers: all, body: body), caller: caller))
  }

  /// A request as a handshake-era client sends one after `initialize`.
  func legacy(
    _ method: String, params: JSONValue? = nil, id: JSONValue = .int(1),
    headers: [String: String] = [:], caller: MCPCaller = MCPHarness.caller()
  ) async -> MCPReply {
    var message: [String: JSONValue] = [
      "jsonrpc": .string("2.0"), "id": id, "method": .string(method),
    ]
    if let params { message["params"] = params }
    return await send(Self.body(.object(message)), headers: headers, caller: caller)
  }

  /// A request as a 2026-07-28 client sends one: version and capabilities in `_meta`,
  /// mirrored in the headers. `headers` overrides or, with an empty value, removes one.
  func modern(
    _ method: String, params: [String: JSONValue] = [:], id: JSONValue = .int(1),
    version: String = MCPHarness.modernVersion, headers: [String: String] = [:],
    caller: MCPCaller = MCPHarness.caller()
  ) async -> MCPReply {
    var params = params
    params["_meta"] = .object([
      "io.modelcontextprotocol/protocolVersion": .string(version),
      "io.modelcontextprotocol/clientCapabilities": .object([:]),
      "io.modelcontextprotocol/clientInfo": .object([
        "name": .string("test-client"), "version": .string("1.0.0"),
      ]),
    ])
    var all = ["MCP-Protocol-Version": version, "Mcp-Method": method]
    if let name = params["name"]?.stringValue { all["Mcp-Name"] = name }
    for (name, value) in headers {
      if value.isEmpty { all[name] = nil } else { all[name] = value }
    }
    let message: JSONValue = .object([
      "jsonrpc": .string("2.0"), "id": id, "method": .string(method), "params": .object(params),
    ])
    return await send(Self.body(message), headers: all, caller: caller)
  }

  /// A tool call in the legacy framing.
  func call(
    _ tool: String, _ arguments: [String: JSONValue] = [:],
    caller: MCPCaller = MCPHarness.caller()
  ) async -> MCPReply {
    await legacy(
      "tools/call",
      params: .object(["name": .string(tool), "arguments": .object(arguments)]), caller: caller)
  }

  /// `count` messages in `chat`, newest first, a minute apart, numbered from the newest.
  static func messages(_ count: Int, in chat: String, text: String = "message") -> [MCPMessage] {
    let newest = Date(timeIntervalSince1970: 1_717_243_200)
    return (0..<count).map { index in
      MCPMessage(
        id: "\(chat)#\(index)", chatID: chat, isFromMe: index.isMultiple(of: 2),
        sender: index.isMultiple(of: 2)
          ? nil : MCPParticipant(address: "someone@example.com", name: "Sam Example"),
        sentAt: newest.addingTimeInterval(TimeInterval(-60 * index)), text: "\(text) \(index)")
    }
  }
}

/// Whether a value is what a tool's `outputSchema` says it returns, for the keywords these
/// schemas use: `type`, `properties`, `required`, a closed object, `items`, `anyOf`, `enum`.
enum MCPSchemaCheck {

  static func problems(_ value: JSONValue?, against tool: MCPTool) -> [String] {
    guard let value else { return ["\(tool.name): no structured content"] }
    return problems(value, schema: tool.outputSchema, at: tool.name)
  }

  static func problems(_ value: JSONValue, schema: JSONValue, at path: String) -> [String] {
    if let options = schema["anyOf"]?.arrayValue {
      let fits = options.contains { problems(value, schema: $0, at: path).isEmpty }
      return fits ? [] : ["\(path): matches no alternative"]
    }
    let allowed: [String]
    switch schema["type"] {
    case .string(let type)?: allowed = [type]
    case .array(let types)?: allowed = types.compactMap(\.stringValue)
    default: return ["\(path): schema has no type"]
    }
    guard
      allowed.contains(kind(of: value))
        || (kind(of: value) == "integer" && allowed.contains("number"))
    else { return ["\(path): is \(kind(of: value)), expected \(allowed)"] }
    if let choices = schema["enum"]?.arrayValue, !choices.contains(value) {
      return ["\(path): not one of the enumerated values"]
    }
    var found: [String] = []
    switch value {
    case .object(let fields):
      let properties: [String: JSONValue]
      if case .object(let declared)? = schema["properties"] {
        properties = declared
      } else {
        properties = [:]
      }
      for name in schema["required"]?.arrayValue?.compactMap(\.stringValue) ?? []
      where fields[name] == nil {
        found.append("\(path): missing `\(name)`")
      }
      for (name, field) in fields {
        guard let property = properties[name] else {
          found.append("\(path): undeclared `\(name)`")
          continue
        }
        found += problems(field, schema: property, at: "\(path).\(name)")
      }
    case .array(let items):
      guard let itemSchema = schema["items"] else { return ["\(path): schema has no items"] }
      for (index, item) in items.enumerated() {
        found += problems(item, schema: itemSchema, at: "\(path)[\(index)]")
      }
    default:
      break
    }
    return found
  }

  private static func kind(of value: JSONValue) -> String {
    switch value {
    case .null: "null"
    case .bool: "boolean"
    case .int, .int64: "integer"
    case .double: "number"
    case .string: "string"
    case .array: "array"
    case .object: "object"
    }
  }
}
