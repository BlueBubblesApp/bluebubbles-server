//  MCPEvents
//  `events/list` and `events/poll`: how an assistant hears about a new message, a
//  reaction or a vote without its model asking.
//
//  The MCP Events extension (`io.modelcontextprotocol/events`), in the poll form. The
//  assistant's app asks every few seconds, spending no model time, and wakes the model when
//  something is there. Poll and not push or webhook: it needs no open stream and no address
//  to call back, so it works over the JSON-only endpoint and the stdio bridge as they are,
//  and nothing outside this Mac has to be reachable.
//
//  What each event is and carries is `MCPEventKind`. Every poll is judged afresh: the token's read
//  grant, the chats it may read, and its read budget, so revoking or narrowing a token takes
//  effect on the next poll. A budget that is spent and a database that cannot be read answer
//  an empty poll at the same cursor, not an error: an error ends the subscription, and both
//  of those pass.
//
//  See `docs/MCP.md`.

import BBCore
import BBLicenseModel
import Foundation

/// One poll's answer, and what the audit log should hear of it.
struct MCPEventAnswer {
  enum Outcome {
    case success([String: JSONValue])
    case failure(JSONRPCError)
  }

  let outcome: Outcome
  /// How many messages the assistant was handed.
  var resultCount = 0
  /// Why the token was refused, when it was.
  var denial: MCPToolFailure.Denial?

  static func refused(
    _ error: JSONRPCError, denial: MCPToolFailure.Denial? = nil
  ) -> MCPEventAnswer {
    MCPEventAnswer(outcome: .failure(error), denial: denial)
  }
}

package enum MCPEvents {

  /// The extension's key in the server's capabilities.
  package static let extensionKey = "io.modelcontextprotocol/events"

  static let pollInterval = 3_000
  /// How soon to ask again when the server cannot answer for a reason that passes.
  static let pausedInterval = 60_000
  static let pageLimit = 1...25

  // MARK: - events/list

  static func list(_ params: JSONValue?) -> MCPEventAnswer.Outcome {
    if let cursor = params?["cursor"], !cursor.isNull {
      return .failure(.invalidParams("`cursor` is not one this server issued"))
    }
    return .success([
      "events": .array(MCPEventKind.allCases.map(\.descriptor))
    ])
  }

  // MARK: - events/poll

  static func poll(
    _ params: JSONValue?, log: MCPEventLog, context: MCPToolContext
  ) async -> MCPEventAnswer {
    guard let name = params?["name"]?.stringValue else {
      return .refused(.invalidParams("`name` is required"))
    }
    guard let kind = MCPEventKind(rawValue: name) else { return .refused(.unknownEvent(name)) }
    guard context.caller.grants.contains(.read) else {
      return .refused(
        .forbidden("this access token may not read messages"), denial: .grantMissing)
    }
    let request: Request
    let scope: Scope
    do {
      try await context.subscription.require(kind.feature)
      request = try Request(params, kind: kind)
      scope = try await self.scope(of: request, context: context)
    } catch let failure as MCPToolFailure {
      return .refused(.invalidParams(failure.message))
    } catch let refused as SubscriptionRequired {
      return .refused(
        .forbidden(MCPSubscription.sentence(for: refused, tool: name)),
        denial: .subscriptionRequired)
    } catch MCPDataError.chatNotReadable {
      return .refused(
        .forbidden(MCPDataError.chatNotReadable.body), denial: .chatNotAllowed)
    } catch MCPDataError.unknownChat {
      return .refused(.invalidParams(MCPDataError.unknownChat.body))
    } catch {
      return paused(at: params?["cursor"]?.stringValue)
    }
    return await answer(request, scope: scope, log: log, context: context)
  }

  struct Request {
    let kind: MCPEventKind
    let chatID: String?
    let prefix: String?
    let includesFromMe: Bool
    let isOwnChatOnly: Bool
    let includesAnyMessage: Bool
    let cursor: String?
    let maximumEvents: Int
    let maximumAge: TimeInterval?

    init(_ params: JSONValue?, kind: MCPEventKind) throws {
      self.kind = kind
      let values: [String: JSONValue]
      switch params?["arguments"] {
      case nil, .null?: values = [:]
      case .object(let fields)?: values = fields
      default: throw MCPToolFailure("`arguments` must be an object")
      }
      let arguments = MCPArguments(values)
      let undeclared = arguments.undeclared(by: kind.inputSchema)
      guard undeclared.isEmpty else {
        throw MCPToolFailure(
          "\(kind.rawValue) does not take "
            + undeclared.map { "`\($0)`" }.joined(separator: ", "))
      }
      chatID = try arguments.string("chat_id", length: 1...256)
      prefix = try arguments.string("starts_with", length: 1...64)
      isOwnChatOnly = try arguments.boolean("own_chat_only", default: false)
      includesFromMe = try arguments.boolean("include_from_me", default: false)
      includesAnyMessage = try arguments.boolean("any_message", default: false)
      var paging: [String: JSONValue] = [:]
      for key in ["cursor", "maxEvents", "maxAgeMs"] { paging[key] = params?[key] }
      let page = MCPArguments(paging)
      cursor = try page.string("cursor", length: 1...256)
      maximumEvents = try page.integer(
        "maxEvents", default: MCPEvents.pageLimit.upperBound, clampedTo: MCPEvents.pageLimit)
      let age = try page.integer("maxAgeMs", default: -1, clampedTo: -1...Int.max)
      maximumAge = age < 0 ? nil : TimeInterval(age) / 1_000
    }

    /// Whether an entry is of the kind asked for and somebody's it wants. Everything in the
    /// owner's chat with themself is theirs, and so is every message that failed.
    func wants(_ entry: MCPEventLog.Entry) -> Bool {
      guard entry.kind == kind else { return false }
      if entry.isWithSelf { return true }
      return !isOwnChatOnly && (!entry.isFromMe || includesFromMe || kind == .messageFailed)
    }

    func admits(_ text: String?) -> Bool {
      guard let prefix else { return true }
      let text = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      return text.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }
  }

  /// The chats a poll covers, or every chat.
  private typealias Scope = Set<Int64>?

  private static func scope(of request: Request, context: MCPToolContext) async throws -> Scope {
    if let chatID = request.chatID { return [try await context.data.chatRow(chatID)] }
    return try await context.data.readableChatRows()
  }

  private static func answer(
    _ request: Request, scope: Scope, log: MCPEventLog, context: MCPToolContext
  ) async -> MCPEventAnswer {
    let slice = await log.slice(after: request.cursor)
    let horizon = request.maximumAge.map { context.clock.now.addingTimeInterval(-$0) }
    let fresh = slice.entries.filter { entry in horizon.map { entry.recordedAt >= $0 } ?? true }
    let isTruncated = slice.isTruncated || fresh.count < slice.entries.count
    let matching = fresh.filter { entry in
      (scope?.contains(entry.chatRow) ?? true) && request.wants(entry)
    }
    guard !matching.isEmpty else {
      return reply([], cursor: log.cursor(at: slice.head), isTruncated: isTruncated, hasMore: false)
    }

    let client = context.caller.clientID
    let granted = await context.readBudget.reserve(
      min(matching.count, request.maximumEvents), for: client)
    guard granted > 0 else { return paused(at: request.cursor) }
    let page = Array(matching.prefix(granted))
    let found: [String: MCPEventKind.Occurrence]
    do {
      found = try await request.kind.occurrences(
        page.map(\.messageID), for: request, from: context.data)
    } catch {
      await context.readBudget.refund(granted, for: client)
      return paused(at: request.cursor)
    }
    let events = page.compactMap { entry in
      found[entry.messageID].map { Self.json($0, of: entry) }
    }
    await context.readBudget.refund(granted - events.count, for: client)
    let hasMore = page.count < matching.count
    return reply(
      events, cursor: log.cursor(at: hasMore ? page[page.count - 1].sequence : slice.head),
      isTruncated: isTruncated, hasMore: hasMore)
  }

  private static func json(
    _ occurrence: MCPEventKind.Occurrence, of entry: MCPEventLog.Entry
  ) -> JSONValue {
    .object([
      "eventId": .string(entry.messageID),
      "name": .string(entry.kind.rawValue),
      "timestamp": .string(
        ISO8601Timestamp.string(from: occurrence.sentAt ?? entry.recordedAt)),
      "data": occurrence.data,
    ])
  }

  private static func reply(
    _ events: [JSONValue], cursor: String?, isTruncated: Bool, hasMore: Bool,
    interval: Int = pollInterval
  ) -> MCPEventAnswer {
    MCPEventAnswer(
      outcome: .success([
        "events": .array(events),
        "cursor": cursor.map { .string($0) } ?? .null,
        "truncated": .bool(isTruncated),
        "hasMore": .bool(hasMore),
        "nextPollMs": .int(interval),
      ]), resultCount: events.count)
  }

  /// Nothing yet, and the cursor unmoved: what arrived meanwhile is still to come.
  private static func paused(at cursor: String?) -> MCPEventAnswer {
    reply([], cursor: cursor, isTruncated: false, hasMore: false, interval: pausedInterval)
  }
}
