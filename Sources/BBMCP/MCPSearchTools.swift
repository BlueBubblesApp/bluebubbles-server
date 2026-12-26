//  MCPSearchTools
//  Finding messages without paging through them: search_messages, list_unanswered_chats, and
//  the part of get_chat_messages that reads around one message.
//
//  Everything here answers in the shape `MCPReadTools` gives a message, draws on the same read
//  budget, and pages with the same cursor.

import BBCore
import BBIMessageModel
import Foundation

extension MCPReadTools {

  // MARK: - search_messages

  package static let searchMessages = MCPTool(
    name: "search_messages",
    title: "Search Messages",
    description: "Finds messages by any mix of words, who sent them, when, and what they "
      + "carry, newest first, in every chat or in one. Give at least one of query, from, "
      + "is_from_me and contains. For \"the link Ana sent in March\", pass her addresses as "
      + "from, contains link, and since and until, with no query. Returns at most 25 per "
      + "call. To see the conversation around a result, pass its chat_id to "
      + "get_chat_messages, with its message_id as around. Check search_is_complete: when "
      + "it is false, note says what the search may have missed. "
      + "Counts toward this token's hourly read budget.",
    inputSchema: MCPSchema.object([
      "query": MCPSchema.string("Words the message contains, exactly as written.", length: 3...200),
      "from": .object([
        "type": .string("array"), "minItems": .int(1), "maxItems": .int(senderLimit),
        "items": MCPSchema.string("A phone number or an email address.", length: 3...256),
        "description": .string(
          "Only messages one of these addresses sent. Give every address the person has. An "
            + "address, not a name: list_chats shows the addresses of the people in a chat."),
      ]),
      "is_from_me": .object([
        "type": .string("boolean"),
        "description": .string(
          "True for only what the person you are working for sent, false for only what other "
            + "people sent."),
      ]),
      "contains": .object([
        "type": .string("string"),
        "enum": .array(MessageContentKind.allCases.map { .string($0.rawValue) }),
        "description": .string(
          "Only messages carrying a link, or this kind of attachment. A link sent without a "
            + "preview can be missed: search for part of its address as query instead."),
      ]),
      "since": MCPSchema.string(
        "An ISO 8601 timestamp. Only messages sent at or after it.", length: 1...64),
      "until": MCPSchema.string(
        "An ISO 8601 timestamp. Only messages sent at or before it.", length: 1...64),
      "chat_id": MCPSchema.string("Search only this chat.", length: 1...512),
      "limit": MCPSchema.integer(
        "How many messages to return.", range: searchLimit, default: 10),
      "cursor": MCPSchema.string(
        "The next_cursor of a previous call, with the same conditions, for older results."),
    ]),
    outputSchema: MCPSchema.object(
      [
        "messages": MCPSchema.array("Newest first.", of: message),
        "next_cursor": MCPSchema.nullableString("Present when there are older results."),
        "search_is_complete": MCPSchema.boolean(
          "False when matching messages may be missing from the results."),
        "note": MCPSchema.nullableString("What to tell the person when the search is partial."),
      ], required: ["messages", "next_cursor", "search_is_complete", "note"]),
    annotations: .read,
    grant: .read,
    reference: "Messages matching every condition given, newest first, reactions left out: "
      + "the words in `query`, a sender's addresses in `from`, `is_from_me`, a link or a kind "
      + "of attachment in `contains`, and the times between `since` and `until`. One of the "
      + "first four is required. The "
      + "query is literal: a `%` or `_` in it is that character, not a wildcard. Counts "
      + "toward the read budget. Says in the result when the search index is off or "
      + "still building, because a search for words then misses most messages sent on macOS 26 "
      + "and later ([`SEARCH.md`](SEARCH.md))"
  ) { arguments, context in
    let (search, until) = try messageSearch(arguments, now: context.clock.now)
    let limit = try arguments.integer("limit", default: 10, clampedTo: searchLimit)
    let cursor = try cursor(arguments)
    let page = try await messagePage(limit: limit, cursor: cursor, context: context) {
      try await context.data.search(search, before: $0 ?? until, limit: $1, offset: $2)
    }
    let indexed = await context.data.status().searchIndexReady
    // Only words are looked for in the index; the other conditions are columns.
    let complete = search.text == nil || indexed
    return MCPToolOutput(
      structured: .object([
        "messages": .array(page.messages.map(json)),
        "next_cursor": page.next.map { .string($0) } ?? .null,
        "search_is_complete": .bool(complete),
        "note": complete ? .null : .string(partialSearchNote),
      ]),
      preamble: framing, resultCount: page.messages.count)
  }

  /// Addresses `from` takes: what one contact card holds.
  static let senderLimit = 10

  static let partialSearchNote =
    "The message search index is off or still building on this server, so this search "
    + "could not see most messages sent on macOS 26 or later. It can be turned on in the "
    + "server app. Reading a chat with get_chat_messages is not affected."

  private static func messageSearch(
    _ arguments: MCPArguments, now: Date
  ) throws -> (search: MCPMessageSearch, until: Date?) {
    var search = MCPMessageSearch()
    search.text = try arguments.string("query", length: 3...200)
    search.chatID = try arguments.string("chat_id", length: 1...512)
    if try arguments.array("from", count: 1...senderLimit) != nil {
      search.from = try arguments.strings("from", count: 1...senderLimit, length: 3...256)
    }
    if arguments.has("is_from_me") {
      search.isFromMe = try arguments.boolean("is_from_me", default: false)
    }
    if let raw = try arguments.string("contains", length: 1...16) {
      guard let kind = MessageContentKind(rawValue: raw) else {
        let kinds = MessageContentKind.allCases.map(\.rawValue).joined(separator: ", ")
        throw MCPToolFailure("`contains` must be one of: \(kinds).")
      }
      search.contains = kind
    }
    guard
      search.text != nil || !search.from.isEmpty || search.isFromMe != nil
        || search.contains != nil
    else {
      throw MCPToolFailure(
        "Give at least one of `query`, `from`, `is_from_me` and `contains`. To read a chat "
          + "or a stretch of time, use get_chat_messages or get_recent_messages.")
    }
    guard search.from.isEmpty || search.isFromMe != true else {
      throw MCPToolFailure(
        "`from` is for other people. For the owner's own messages leave it out and set "
          + "`is_from_me`; for those in one conversation, add its `chat_id`.")
    }
    if let named = search.from.first(where: { !$0.contains("@") && !$0.contains(where: \.isNumber) }
    ) {
      throw MCPToolFailure(
        "`from` takes phone numbers and email addresses, and \"\(name(named))\" is neither. "
          + "list_chats shows the address beside each person's name.")
    }
    search.since = try pastTimestamp("since", arguments, now: now)
    let until = try timestamp("until", arguments)
    if let since = search.since, let until, until < since {
      throw MCPToolFailure("`until` is earlier than `since`.")
    }
    return (search, until)
  }

  // MARK: - list_unanswered_chats

  /// The conversations with nobody's answer yet.
  ///
  /// Whose turn it is comes from one query over every chat. Left to the other tools a model
  /// reads a page of each chat to learn it, spends its read budget on that, and stops at the
  /// first dozen.
  package static let listUnansweredChats = MCPTool(
    name: "list_unanswered_chats",
    title: "Unanswered Chats",
    description: "Lists the conversations whose last message has had no answer, newest first, "
      + "each as that last message with its chat_id and the chat's name. Use it for \"who "
      + "haven't I replied to?\" (waiting_on owner) and \"who never got back to me?\" "
      + "(waiting_on other_person) instead of reading chats one by one. A reaction counts as "
      + "an answer. A last message may not need one, such as a thank-you: judge from the text, "
      + "and read the chat when unsure. Group chats, short codes and businesses are left out. "
      + "Returns at most 25 per call. Counts toward this token's hourly read budget.",
    inputSchema: MCPSchema.object(
      [
        "waiting_on": .object([
          "type": .string("string"), "enum": .array([.string("owner"), .string("other_person")]),
          "description": .string(
            "Who has not answered: owner, the person you are working for, or other_person."),
        ]),
        "since": MCPSchema.string(
          "An ISO 8601 timestamp. Only chats whose last message was sent at or after it. "
            + "Defaults to 14 days ago.", length: 1...64),
        "include_groups": MCPSchema.boolean(
          "Whether to list group chats too, where a last message often waits on nobody.",
          default: false),
        "limit": MCPSchema.integer(
          "How many chats to return.", range: searchLimit, default: 10),
        "cursor": MCPSchema.string(
          "The next_cursor of a previous call, with the same arguments, for older ones."),
      ], required: ["waiting_on"]),
    outputSchema: MCPSchema.object(
      [
        "since": MCPSchema.string(
          "The earliest last message this result covers, as an ISO 8601 timestamp."),
        "messages": MCPSchema.array(
          "The last message of each unanswered chat, newest first.", of: recentMessage),
        "next_cursor": MCPSchema.nullableString("Present when there are older ones."),
      ], required: ["since", "messages", "next_cursor"]),
    annotations: .read,
    grant: .read,
    reference: "The last message of each chat nobody has answered since, sent at or after "
      + "`since` (14 days ago unless given), newest first. `waiting_on` says whose turn it is. "
      + "A reaction or a poll vote from the other side is an answer, and a message of the "
      + "owner's that failed is not. Archived chats, chats with oneself, short codes and "
      + "businesses are left out, and groups unless `include_groups`. Each counts as one "
      + "message toward the read budget"
  ) { arguments, context in
    let now = context.clock.now
    let side = try arguments.requiredString("waiting_on", length: 1...16)
    guard ["owner", "other_person"].contains(side) else {
      throw MCPToolFailure("`waiting_on` must be owner or other_person.")
    }
    let since =
      try pastTimestamp("since", arguments, now: now)
      ?? now.addingTimeInterval(-unansweredWindow)
    let includeGroups = try arguments.boolean("include_groups", default: false)
    let limit = try arguments.integer("limit", default: 10, clampedTo: searchLimit)
    let cursor = try cursor(arguments)
    let page = try await messagePage(
      limit: limit, cursor: cursor, context: context, sentAt: \.message.sentAt
    ) {
      try await context.data.unanswered(
        MCPUnansweredQuery(
          waitingOnOwner: side == "owner", since: since, before: $0 ?? now,
          includeGroups: includeGroups), limit: $1, offset: $2)
    }
    return MCPToolOutput(
      structured: .object([
        "since": .string(ISO8601Timestamp.string(from: since)),
        "messages": .array(page.messages.map(json)),
        "next_cursor": page.next.map { .string($0) } ?? .null,
      ]),
      preamble: framing, resultCount: page.messages.count)
  }

  static let unansweredWindow: TimeInterval = 14 * 24 * 3_600

  // MARK: - Around a message

  /// The message, up to half a page before it and up to half after, newest first, and a
  /// cursor for what is older still.
  static func messages(
    around id: String, inChat chatID: String, limit: Int, context: MCPToolContext
  ) async throws -> (messages: [MCPMessage], next: String?) {
    guard let sent = try await context.data.sentAt(id, inChat: chatID) else {
      throw MCPToolFailure("There is no message with that message_id in this chat.")
    }
    // The page that ends at the message is an ordinary one, so its cursor is too.
    let anchor = MCPCursor(anchorMilliseconds: sent.epochMilliseconds(rounded: .up), offset: 0)
    let older = try await messagePage(
      limit: limit - limit / 2, cursor: anchor, context: context
    ) {
      try await context.data.messages(inChat: chatID, before: $0, limit: $1, offset: $2)
    }
    guard limit > 1 else { return older }
    let seen = Set(older.messages.map(\.id))
    let newer: (messages: [MCPMessage], next: String?)
    do {
      newer = try await messagePage(limit: limit / 2, cursor: anchor, context: context) {
        at, count, _ in
        // Both pages include the instant they meet at, so what the first holds is asked for
        // again and dropped.
        try await context.data.messages(
          inChat: chatID, after: at ?? sent, limit: count + seen.count
        )
        .filter { !seen.contains($0.id) }.prefix(count).map { $0 }
      }
    } catch {
      // Refund the older half too: the call threw and returned zero messages to the caller.
      await context.readBudget.refund(older.messages.count, for: context.caller.clientID)
      throw error
    }
    return (newer.messages.reversed() + older.messages, older.next)
  }
}
