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
import BBMCP
import Foundation
import Testing

/// A data source that answers from what a test put in it.
final class ScriptedDataSource: MCPDataSource {

  struct Script: Sendable {
    var status = MCPServerStatus(
      serverVersion: "9.9.9", macOSVersion: "14.6.1", searchIndexReady: true,
      reactionsAvailable: false)
    var chats: [MCPChat] = []
    /// Newest first, by chat.
    var messages: [String: [MCPMessage]] = [:]
    var contacts: [MCPContact] = []
    var contactsDisabled = false
    var unavailable = false
    /// The largest `limit` any read was asked for.
    var largestLimit = 0
    var searches: [String] = []
  }

  let script: Locked<Script>

  init(_ script: Script = Script()) {
    self.script = Locked(script)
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
    text: String, inChat chatID: String?, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    try script.withLock { script in
      script.largestLimit = max(script.largestLimit, limit)
      script.searches.append(text)
      if let chatID, script.messages[chatID] == nil { throw MCPDataError.unknownChat }
      let pool = chatID.flatMap { script.messages[$0] } ?? script.messages.values.flatMap { $0 }
      let hits =
        pool
        .filter { ($0.text ?? "").localizedCaseInsensitiveContains(text) }
        .sorted { ($0.sentAt ?? .distantPast) > ($1.sentAt ?? .distantPast) }
      return Self.window(hits, before: before, limit: limit, offset: offset)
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
  }

  struct Script: Sendable {
    /// The row each chat identifier resolves to. Two identifiers with one row are one chat.
    var chats: [String: Int64] = [:]
    /// The messages in each chat row.
    var messages: [Int64: Set<String>] = [:]
    var reactionsAvailable = true
    /// What the next send throws, once.
    var failure: MCPDataError?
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
      return MCPChatReference(row: row, name: "Chat \(row)")
    }
  }

  func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool {
    script.value.messages[chat.row]?.contains(messageID) ?? false
  }

  func reactionsAvailable() async -> Bool { script.value.reactionsAvailable }

  func sendText(_ text: String, toChat chatID: String) async throws -> MCPSentMessage {
    try record(Sent(chatID: chatID, content: text))
  }

  func react(
    _ reaction: MCPReaction, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    try record(Sent(chatID: chatID, content: reaction.rawValue, messageID: messageID))
  }

  private func record(_ send: Sent) throws -> MCPSentMessage {
    let now = clock.now
    return try script.withLock { script in
      if let failure = script.failure {
        script.failure = nil
        throw failure
      }
      script.sent.append(send)
      return MCPSentMessage(id: "sent-\(script.sent.count)", sentAt: now)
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

  /// - Parameter sending: nil builds the endpoint with no send gate at all, which is what a
  ///   caller that passes none gets: sending off.
  init(
    _ script: ScriptedDataSource.Script = .init(), readLimit: Int = 1_000,
    sending settings: SendSettings? = nil,
    target targetScript: ScriptedSendTarget.Script = .init(
      chats: [MCPHarness.chatA: 1, MCPHarness.chatB: 2],
      messages: [1: ["message-a"], 2: ["message-b"]])
  ) {
    let data = ScriptedDataSource(script)
    let clock = ManualClock()
    let records = self.records
    let contexts = self.contexts
    let target = ScriptedSendTarget(targetScript, clock: clock)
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
          sent: { notice in sending.withLock { $0.notices.append(notice) } }),
        clock: clock)
    }
    self.endpoint = MCPEndpoint(
      data: data, clock: clock, readBudget: MCPReadBudget(limit: readLimit, clock: clock),
      sending: gate, identity: .init(version: "9.9.9"),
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
