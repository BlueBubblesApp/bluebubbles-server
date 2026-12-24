//  MCPTool
//  A tool as one value: what it is called, what it takes, which grant it needs, and what
//  it does. The registry is a list of them.
//
//  Everything `tools/list` and `tools/call` need about a tool is on the value, so adding a
//  tool is one entry in `MCPToolRegistry.standard` and nothing else: the listing filters by
//  `grant` and `isListed`, the call checks the same two before `run`, and the audit record
//  is written around it by the endpoint. A tool cannot be listed for a token that may not
//  call it, or callable without being listed, because both read the same fields.
//
//  `admission` is for a refusal that outranks the grant. The sending tools use it for the
//  Allow Sending switch, so a call made while sending is off is told that, whatever the
//  token holds, and not that the token needs a grant it could not use anyway.
//
//  **Arguments are refused, never ignored.** The endpoint refuses a call that carries a key
//  the tool's `inputSchema` does not declare, BEFORE the tool runs. An argument a tool
//  accepted and dropped would tell a model its filter applied when it had not, and a refusal
//  after the run would arrive once a send had already gone.
//
//  **A refusal is a result, not a protocol error.** A model can read "this token cannot do
//  that" or "that chat does not exist" and correct itself, so a tool throws `MCPToolFailure`
//  and the endpoint returns it with `isError`. Protocol errors are kept for a request that
//  is malformed as JSON-RPC.

import BBCore
import BBLicenseModel
import Foundation

/// What a tool run can reach.
package struct MCPToolContext: Sendable {
  package let caller: MCPCaller
  package let data: any MCPDataSource
  package let readBudget: MCPReadBudget
  /// How many images a token may be handed in a rolling hour (`MCPReadTools.getAttachment`).
  package let imageBudget: MCPReadBudget
  /// The one door a send goes through.
  package let sending: MCPSendGate
  /// The endpoint's clock, for a tool whose default is a time relative to now.
  package let clock: any BBClock
  /// The gate the interfaces ask, for the status tool.
  package let subscription: SubscriptionGate
  /// The names of the tools that need a plan.
  package let paidTools: [String]

  package init(
    caller: MCPCaller, data: any MCPDataSource, readBudget: MCPReadBudget,
    imageBudget: MCPReadBudget, sending: MCPSendGate, clock: any BBClock = SystemClock(),
    subscription: SubscriptionGate = .unenforced, paidTools: [String] = []
  ) {
    self.caller = caller
    self.data = data
    self.readBudget = readBudget
    self.imageBudget = imageBudget
    self.sending = sending
    self.clock = clock
    self.subscription = subscription
    self.paidTools = paidTools
  }
}

/// What a tool hands back.
package struct MCPToolOutput: Sendable {
  /// A picture, as an MCP `image` content block carries it. Never in `structured`, which a
  /// client may show as text and which is repeated in the text block.
  package struct Image: Sendable, Equatable {
    package let data: Data
    /// `image/jpeg` or `image/png`.
    package let mimeType: String

    package init(data: Data, mimeType: String) {
      self.data = data
      self.mimeType = mimeType
    }
  }

  /// The result, as the tool's `outputSchema` describes it.
  package let structured: JSONValue
  /// A line that opens the text block, ahead of the same JSON. Set by every tool whose
  /// result carries text other people wrote, and by a send Messages did not deliver.
  package let preamble: String?
  /// Pictures, each its own content block after the text block. Empty for every tool but
  /// `get_attachment`, so the others' results have the one block they always had.
  package let images: [Image]
  /// How many items the result holds, for the audit record. Never the items.
  package let resultCount: Int

  package init(
    structured: JSONValue, preamble: String? = nil, images: [Image] = [], resultCount: Int = 0
  ) {
    self.structured = structured
    self.preamble = preamble
    self.images = images
    self.resultCount = resultCount
  }
}

/// A refusal a model can read and act on.
package struct MCPToolFailure: BBError, Equatable {
  /// Why, as a stable word for the audit record; nil for an ordinary failure.
  package enum Denial: String, Sendable, CaseIterable {
    case grantMissing = "grant_missing"
    case readBudget = "read_budget"
    /// The token has been handed its hourly number of images.
    case imageBudget = "image_budget"
    /// The tool needs a paid plan this server does not hold.
    case subscriptionRequired = "subscription_required"
    // The sending rules, in the order `MCPSendGate` applies them.
    /// The Allow Sending switch is off.
    case sendingDisabled = "sending_disabled"
    /// A caller from beyond the local network whose token has no chat allowlist.
    case allowlistRequired = "allowlist_required"
    /// The chat is not on the token's allowlist.
    case chatNotAllowed = "chat_not_allowed"
    /// The `chat_id` names no chat.
    case unknownChat = "unknown_chat"
    /// What was to be sent is outside what a tool may send.
    case contentRefused = "content_refused"
    case rateLimited = "rate_limited"
  }

  package let message: String
  package let denial: Denial?

  package init(_ message: String, denial: Denial? = nil) {
    self.message = message
    self.denial = denial
  }

  package var code: String { "mcp.tool_refused" }
  package var domain: Subsystem { .interfaces }
  package var title: String { "An assistant's request was refused" }
  package var body: String { message }
}

/// The arguments of one call, read by name.
package struct MCPArguments: Sendable {
  private let values: [String: JSONValue]

  init(_ values: [String: JSONValue]) {
    self.values = values
  }

  /// The keys the call carried that `schema` does not declare, sorted.
  func undeclared(by schema: JSONValue) -> [String] {
    let declared = schema["properties"]?.objectKeys ?? []
    return values.keys.filter { !declared.contains($0) }.sorted()
  }

  /// A value that is the same for the same call to `tool` and differs for another, without
  /// `key`. Held in place of the arguments, in memory only, so it need not be stable across
  /// runs.
  func fingerprint(of tool: String, excluding key: String) -> Int {
    var hasher = Hasher()
    hasher.combine(tool)
    hasher.combine(values.filter { $0.key != key })
    return hasher.finalize()
  }

  private func value(_ key: String) -> JSONValue? {
    guard let value = values[key], !value.isNull else { return nil }
    return value
  }

  /// A string of `length` characters, trimmed. Nil when the argument is absent.
  package func string(_ key: String, length: ClosedRange<Int>) throws -> String? {
    guard let value = value(key) else { return nil }
    guard case .string(let raw) = value else {
      throw MCPToolFailure("`\(key)` must be a string.")
    }
    let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard length.contains(text.count) else {
      throw MCPToolFailure(
        "`\(key)` must be between \(length.lowerBound) and \(length.upperBound) characters.")
    }
    return text
  }

  package func requiredString(_ key: String, length: ClosedRange<Int>) throws -> String {
    guard let text = try string(key, length: length) else {
      throw MCPToolFailure("`\(key)` is required.")
    }
    return text
  }

  /// Whether the call gave `key` a value, for an argument whose absence means something.
  package func has(_ key: String) -> Bool { value(key) != nil }

  /// A boolean. `fallback` when the argument is absent; anything but `true` or `false` is
  /// refused, never read as either.
  package func boolean(_ key: String, default fallback: Bool) throws -> Bool {
    guard let value = value(key) else { return fallback }
    guard let flag = value.boolValue else {
      throw MCPToolFailure("`\(key)` must be true or false.")
    }
    return flag
  }

  /// A list of `count` values. Nil when the argument is absent.
  package func array(_ key: String, count: ClosedRange<Int>) throws -> [JSONValue]? {
    guard let value = value(key) else { return nil }
    guard let items = value.arrayValue else { throw MCPToolFailure("`\(key)` must be a list.") }
    guard count.contains(items.count) else {
      throw MCPToolFailure(
        "`\(key)` must have between \(count.lowerBound) and \(count.upperBound) entries.")
    }
    return items
  }

  /// A required list of strings, each of `length` characters, trimmed.
  package func strings(
    _ key: String, count: ClosedRange<Int>, length: ClosedRange<Int>
  ) throws -> [String] {
    guard let items = try array(key, count: count) else {
      throw MCPToolFailure("`\(key)` is required.")
    }
    return try items.map { item in
      let text = item.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
      guard let text, length.contains(text.count) else {
        throw MCPToolFailure(
          "Each entry of `\(key)` must be a string of \(length.lowerBound) to "
            + "\(length.upperBound) characters.")
      }
      return text
    }
  }

  /// An integer, clamped into `range`. A page size above the ceiling is served at the
  /// ceiling rather than refused: the model gets a full page and a cursor either way.
  package func integer(_ key: String, default fallback: Int, clampedTo range: ClosedRange<Int>)
    throws -> Int
  {
    guard let value = value(key) else { return fallback }
    guard let number = value.intValue else {
      throw MCPToolFailure("`\(key)` must be a whole number.")
    }
    return min(max(number, range.lowerBound), range.upperBound)
  }
}

package struct MCPTool: Sendable {

  /// The behavior hints MCP defines. A client treats them as untrusted, so they are stated
  /// accurately and relied on for nothing.
  package struct Annotations: Sendable, Equatable {
    package let readOnly: Bool
    package let destructive: Bool
    package let idempotent: Bool
    /// Whether the tool reaches anyone outside this server. True for a send, false for a read.
    package let openWorld: Bool

    package init(readOnly: Bool, destructive: Bool, idempotent: Bool, openWorld: Bool) {
      self.readOnly = readOnly
      self.destructive = destructive
      self.idempotent = idempotent
      self.openWorld = openWorld
    }

    package static let read = Annotations(
      readOnly: true, destructive: false, idempotent: true, openWorld: false)
    /// A send: it changes something, removes nothing, is not safe to repeat, and reaches
    /// people outside this server.
    package static let send = Annotations(
      readOnly: false, destructive: false, idempotent: false, openWorld: true)

    /// Replaces something people outside this server can already see.
    package static let change = Annotations(
      readOnly: false, destructive: true, idempotent: false, openWorld: true)
    /// Takes something back. Doing it twice does nothing more.
    package static let removal = Annotations(
      readOnly: false, destructive: true, idempotent: true, openWorld: true)
    /// Changes how a chat is shown to its owner. Easily put back, and doing it twice does
    /// nothing more.
    package static let arrange = Annotations(
      readOnly: false, destructive: false, idempotent: true, openWorld: false)

    var json: JSONValue {
      .object([
        "readOnlyHint": .bool(readOnly), "destructiveHint": .bool(destructive),
        "idempotentHint": .bool(idempotent), "openWorldHint": .bool(openWorld),
      ])
    }
  }

  package let name: String
  package let title: String
  package let description: String
  package let inputSchema: JSONValue
  package let outputSchema: JSONValue
  package let annotations: Annotations
  /// The grant a token needs for the tool to be listed and called.
  package let grant: MCPGrant
  /// The paid feature the tool uses, or nil for a free one. The tool is listed either way; see
  /// `MCPSubscription`.
  package let feature: PaidFeature?
  /// What `docs/MCP.md` says the tool returns, and its limits, for a person deciding what to
  /// grant. Not sent to a client, whose model reads `description`. The page's tools table is
  /// generated from the registry by `swift run bb-docs emit`, which refuses a tool without one.
  /// Markdown; links are relative to `docs/`.
  package let reference: String
  /// A refusal judged before the grant, for every caller. Nil admits the call.
  package let admission: @Sendable (MCPToolContext) async -> MCPToolFailure?
  /// Anything beyond the grant that decides whether the tool is offered right now.
  package let isListed: @Sendable (MCPToolContext) async -> Bool
  package let run: @Sendable (MCPArguments, MCPToolContext) async throws -> MCPToolOutput

  package init(
    name: String, title: String, description: String, inputSchema: JSONValue,
    outputSchema: JSONValue, annotations: Annotations, grant: MCPGrant,
    feature: PaidFeature? = nil, reference: String = "",
    admission: @escaping @Sendable (MCPToolContext) async -> MCPToolFailure? = { _ in nil },
    isListed: @escaping @Sendable (MCPToolContext) async -> Bool = { _ in true },
    run: @escaping @Sendable (MCPArguments, MCPToolContext) async throws -> MCPToolOutput
  ) {
    self.name = name
    self.title = title
    let note = feature.map(MCPSubscription.note)
    self.description = description + (note.map { " \($0)." } ?? "")
    self.inputSchema = inputSchema
    self.outputSchema = outputSchema
    self.annotations = annotations
    self.grant = grant
    self.feature = feature
    self.reference = reference + (note.map { ". \($0)" } ?? "")
    self.admission = admission
    self.isListed = isListed
    self.run = run
  }

  /// The tool as `tools/list` describes it.
  var descriptor: JSONValue {
    .object([
      "name": .string(name), "title": .string(title), "description": .string(description),
      "inputSchema": inputSchema, "outputSchema": outputSchema,
      "annotations": annotations.json,
    ])
  }
}

package struct MCPToolRegistry: Sendable {
  /// In listing order, which is the order a client caches and a model's prompt is built in.
  package let tools: [MCPTool]

  package init(tools: [MCPTool]) {
    self.tools = tools
  }

  /// The tools this server offers. A new tool is one entry here.
  package static let standard = MCPToolRegistry(tools: [
    MCPReadTools.getServerStatus,
    MCPReadTools.listChats,
    MCPReadTools.getChatMessages,
    MCPReadTools.searchMessages,
    MCPReadTools.getRecentMessages,
    MCPReadTools.listUnansweredChats,
    MCPReadTools.getAttachment,
    MCPReadTools.saveAttachment,
    MCPPollTools.getPoll,
    MCPScheduledTools.listScheduledMessages,
    MCPReadTools.findContact,
    MCPSendTools.sendMessage,
    MCPSendTools.sendAttachment,
    MCPSendTools.scheduleMessage,
    MCPScheduledTools.cancelScheduledMessage,
    MCPSendTools.reactToMessage,
    MCPMessageTools.editMessage,
    MCPMessageTools.unsendMessage,
    MCPPollTools.createPoll,
    MCPPollTools.voteInPoll,
    MCPPollTools.addPollOption,
    MCPChatTools.startChat,
    MCPChatTools.addPerson,
    MCPChatTools.removePerson,
    MCPChatTools.renameGroup,
    MCPChatTools.markChatRead,
    MCPChatTools.pinChat,
    MCPChatTools.muteChat,
    MCPChatTools.createFaceTimeLink,
  ])

  func tool(named name: String) -> MCPTool? {
    tools.first { $0.name == name }
  }

  /// The tools `context`'s caller may use right now, in registry order.
  func listed(for context: MCPToolContext) async -> [MCPTool] {
    var listed: [MCPTool] = []
    for tool in tools where context.caller.grants.contains(tool.grant) {
      if await tool.isListed(context) { listed.append(tool) }
    }
    return listed
  }
}

/// JSON Schema fragments, so a tool's schema reads as its shape.
enum MCPSchema {
  static func object(
    _ properties: [String: JSONValue], required: [String] = []
  ) -> JSONValue {
    .object([
      "type": .string("object"), "properties": .object(properties),
      "required": .array(required.map { .string($0) }),
      "additionalProperties": .bool(false),
    ])
  }

  static func string(_ description: String, length: ClosedRange<Int>? = nil) -> JSONValue {
    var fields: [String: JSONValue] = [
      "type": .string("string"), "description": .string(description),
    ]
    if let length {
      fields["minLength"] = .int(length.lowerBound)
      fields["maxLength"] = .int(length.upperBound)
    }
    return .object(fields)
  }

  static func nullableString(_ description: String) -> JSONValue {
    .object([
      "type": .array([.string("string"), .string("null")]), "description": .string(description),
    ])
  }

  static func nullableInteger(_ description: String) -> JSONValue {
    .object([
      "type": .array([.string("integer"), .string("null")]), "description": .string(description),
    ])
  }

  static func integer(_ description: String, range: ClosedRange<Int>, default value: Int)
    -> JSONValue
  {
    .object([
      "type": .string("integer"), "description": .string(description),
      "minimum": .int(range.lowerBound), "maximum": .int(range.upperBound),
      "default": .int(value),
    ])
  }

  static func boolean(_ description: String) -> JSONValue {
    .object(["type": .string("boolean"), "description": .string(description)])
  }

  static func boolean(_ description: String, default value: Bool) -> JSONValue {
    .object([
      "type": .string("boolean"), "description": .string(description), "default": .bool(value),
    ])
  }

  static func array(_ description: String, of items: JSONValue) -> JSONValue {
    .object([
      "type": .string("array"), "description": .string(description), "items": items,
    ])
  }
}
