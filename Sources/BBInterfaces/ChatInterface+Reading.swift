//  ChatInterface+Reading
//  Reading chats: querying them, counting them, and projecting rows into what a client sees.
//
//  Split from `ChatInterface` because the type had grown to 43 methods across four unrelated
//  concerns in one 718-line file. The type, its stored dependencies and its query vocabulary
//  are in `ChatInterface.swift`; this is everything that only reads.

import BBAppleScript
import BBCore
import BBIMessage
import BBIMessageModel
import BBPrivateAPI
import BBPrivateAPIContract
import BBSerialization
import BBShortcuts
import Foundation
import Logging

extension ChatInterface {

  package func summaries(
    limit: Int = 500, order: ChatOrder = .byLastMessage
  ) async throws -> [ChatSummary] {
    let rows = try await chatReads.chats(
      archived: .included, limit: limit, offset: 0, order: order
    )
    // One query for every chat's participants, not one per chat. `limit` defaults to 500 and
    // the app's schedule composer calls this on open, so the per-row form froze the single
    // database queue for the whole page.
    let participants = try await chatReads.participants(forChatRowIDs: rows.map(\.rowID))
    let withSelf = try await chatReads.chatRowIDsWithSelf()
    var summaries: [ChatSummary] = []
    summaries.reserveCapacity(rows.count)
    for row in rows {
      summaries.append(
        ChatSummary(
          guid: row.guid,
          displayName: row.displayName,
          participants: (participants[row.rowID] ?? []).map(\.id),
          isWithSelf: withSelf.contains(row.rowID)
        )
      )
    }
    return summaries
  }

  /// The rows of the chats this account has with itself.
  package func chatRowIDsWithSelf() async throws -> Set<Int64> {
    try await chatReads.chatRowIDsWithSelf()
  }

  /// The GUID of the last message of each conversation nobody has answered, newest first. This
  /// account's chats with itself are left out: nobody is waiting there.
  package func unanswered(_ query: UnansweredQuery) async throws -> [String] {
    var query = query
    query.excluding.formUnion(try await chatReads.chatRowIDsWithSelf())
    return try await chatReads.unanswered(query)
  }

  /// The people in each of several chats, keyed by `chat.ROWID`, in one query for all of
  /// them.
  ///
  /// For a caller that already holds the chat rows, such as the chats a page of messages was
  /// loaded with: keyed by the row it was handed, so no chat identifier is compared or
  /// resolved, and a page that spans twenty conversations costs one statement rather than
  /// twenty.
  package func participants(forChatRowIDs rowIDs: [Int64]) async throws -> [Int64: [HandleRow]] {
    try await chatReads.participants(forChatRowIDs: rowIDs)
  }

  /// A chat together with what was loaded alongside it. See
  /// `MessageReader.MessageProjection` for why this layer returns rows rather than JSON.
  package struct ChatProjection: Sendable {
    package let row: ChatRow
    /// Empty when the caller did not ask to LOAD them. The key is emitted on a top-level
    /// chat either way (see `serialize`) which is the reference's behavior.
    package let participants: [HandleRow]
    /// The chat's most recent message, when it was asked for.
    package let lastMessage: MessageReader.MessageProjection?
    /// Whether the caller ASKED for the last message, which is a different question from
    /// whether there was one.
    ///
    /// Both keys the reference emits for `with=lastMessage` depend on the request rather
    /// than on the row: `lastMessage` is set to `null` for a chat that has no messages, and
    /// `messages` is set to `[]` because the reference passes `includeMessages:
    /// withLastMessage` to its chat serializer. Deriving either from `lastMessage != nil`
    /// would drop the key from exactly the chats a client is most likely to mishandle: the
    /// empty ones.
    package let wantsLastMessage: Bool
  }

  package func query(_ query: Query) async throws -> [ChatProjection] {
    let rows = try await chatReads.chats(
      guid: query.guid,
      archived: query.archived,
      limit: query.limit,
      offset: query.offset,
      order: query.order
    )
    return try await project(rows, query: query)
  }

  /// A page of chats and the total a client pages against.
  package struct Listing: Sendable {
    package let chats: [ChatProjection]
    package let total: Int
  }

  /// `query`, with its total counted over the same set the rows came from.
  ///
  /// Unfiltered that is the whole table; filtered to one GUID it is what the filter matched.
  /// The table's size there would tell a client asking for one chat that there are nine
  /// hundred more pages of it.
  package func listing(_ query: Query) async throws -> Listing {
    let chats = try await self.query(query)
    let total =
      query.guid == nil
      ? try await count(archived: query.archived)
      : chats.count
    return Listing(chats: chats, total: total)
  }

  package func find(guid: String, query: Query = Query()) async throws -> ChatProjection? {
    guard let row = try await chatReads.chat(guid: guid) else { return nil }
    return try await project([row], query: query).first
  }

  /// The chats these GUIDs name, each once and in no particular order. A GUID that names none
  /// is left out.
  package func find(guids: [String], query: Query = Query()) async throws -> [ChatProjection] {
    let rows = Set(try await rowIDs(ofChats: guids).values)
    return try await project(try await chatReads.chats(rowIDs: rows.sorted()), query: query)
  }

  /// The row of the chat each GUID names, keyed by the GUID as given: the row `find(guid:)`
  /// answers for it, in one read for the whole list.
  package func rowIDs(ofChats guids: [String]) async throws -> [String: Int64] {
    try await chatReads.rowIDs(ofChats: guids)
  }

  /// Wire form, for the HTTP layer.
  package func serialize(_ projections: [ChatProjection]) -> [JSONValue] {
    projections.map { projection in
      var object = ChatSerializer.serialize(
        projection.row,
        // Always emitted on a top-level chat, empty when nobody asked to LOAD them:
        // the reference serializes these with `DEFAULT_CHAT_CONFIG`, whose
        // `includeParticipants` is true regardless of the query. Only a chat nested
        // inside a message omits the key.
        participants: .listed(projection.participants),
        // `[]`, always, and only when the last message was asked for. The reference
        // passes `config: { includeMessages: withLastMessage }` and then serializes a
        // chat it deliberately loaded WITHOUT messages, so the key is present and empty.
        // It reads like an oversight there and is one clients have parsed for years.
        // `nil` (the key absent) is the other case, and `serialize(_ created:tempGUID:)`
        // is the third: a chat that really does carry a message.
        messages: projection.wantsLastMessage ? [] : nil
      )
      if projection.wantsLastMessage {
        object = object.merging([
          "lastMessage": projection.lastMessage.map {
            serializer.serialize($0.row, context: $0.relations, config: .full)
          } ?? .null
        ])
      }
      return object
    }
  }

  package func serialize(_ projection: ChatProjection) -> JSONValue {
    serialize([projection])[0]
  }

  /// The wire form of a create: the chat, the message it sent, and the client's `tempGuid`
  /// echoed onto that message.
  ///
  /// `messages` is emitted whether or not there is one, because the reference serializes
  /// this route with `includeMessages: true` and a client reads `data.messages`. It holds at
  /// most one element: the reference assigns `chat.messages = [sentMessage]`, never more.
  package func serialize(_ created: CreatedChat, tempGUID: String? = nil) -> JSONValue {
    var messages: [JSONValue] = []
    if let sent = created.firstMessage {
      var message = serializer.serialize(
        sent.row, context: sent.relations,
        // NOT `.full`. The reference's `ChatSerializer` overrides `includeChats: false` on
        // the message config and leaves everything else at `DEFAULT_MESSAGE_CONFIG`, so the
        // three blob columns are not parsed for a nested message. Measured against the
        // recorded fixture: its `messages[0]` carries `attributedBody: null` and
        // `messageSummaryInfo: null` where the same send on `POST /message/text` — which
        // does use `.full` — has both decoded.
        config: MessageSerializerConfig(includeChats: false)
      )
      if let tempGUID {
        // Merged after serializing, not passed in: `tempGuid` is the client's own
        // correlation token echoed back, not a column. Same shape as the send routes, and
        // `POST /chat/new` carries it on each element of `data.messages` for the same
        // reason — it is how a client matches the bubble it drew optimistically to the row
        // Messages wrote.
        message = message.merging(["tempGuid": .string(tempGUID)])
      }
      messages.append(message)
    }
    return ChatSerializer.serialize(
      created.projection.row,
      participants: .listed(created.projection.participants),
      messages: messages
    )
  }

  package func count(archived: ArchivedChats = .included) async throws -> Int {
    try await countReads.chatCount(archived: archived)
  }

  /// Chat totals per service (`iMessage`, `SMS`, `RCS`) and the sum.
  package struct ChatCounts: Sendable, Equatable {
    package let total: Int
    package let breakdown: [String: Int]

    package init(breakdown: [String: Int]) {
      self.breakdown = breakdown
      self.total = breakdown.values.reduce(0, +)
    }
  }

  /// Chats grouped by service, which is what `GET /api/v1/chat/count` reports.
  ///
  /// Chats with no participants are excluded, matching the reference, whose `getChats`
  /// inner-joins participants. Not a quirk being reproduced for parity's sake: there is
  /// nobody to send to in such a chat, so it is not something a client can act on. The
  /// listing and both counts share one definition of it so they cannot disagree.
  package func countByService(archived: ArchivedChats = .included) async throws -> ChatCounts {
    ChatCounts(
      breakdown: try await countReads.chatCountsByService(archived: archived)
    )
  }

  /// `{total, breakdown: {<service>: n}}`: keyed by service NAME, not by chat style. A
  /// client reads `data.breakdown.iMessage`.
  package static func serialize(_ counts: ChatCounts) -> JSONValue {
    .object([
      "total": .int(counts.total),
      "breakdown": .object(counts.breakdown.mapValues(JSONValue.int)),
    ])
  }

  /// Messages in a chat. Delegates to the message reader rather than duplicating the
  /// query, so the two agree about what "in a chat" means, including the `any;-;` GUID
  /// tolerance, which is easy to get right in one place and easy to forget in two.
  ///
  /// An unknown chat is the reference's 404 on `GET /chat/:guid/message`, not an empty page:
  /// `[]` with a total of zero says "this conversation has no messages", which is a
  /// different thing to tell a client than "there is no such conversation".
  package func messages(
    chatGUID: String,
    query: MessageReader.Query
  ) async throws -> [MessageReader.MessageProjection] {
    _ = try await row(guid: chatGUID)
    var scoped = query
    scoped.chatGUID = chatGUID
    return try await messageReader.query(scoped)
  }

  /// Loads whatever the query asked for, leaving the serializer calls to the caller.
  func project(_ rows: [ChatRow], query: Query) async throws -> [ChatProjection] {
    // The last message is one query per chat and stays that way: "the newest row in each
    // group" is not something one statement answers cheaply, and with the transcript's
    // ordering fixed each of these is an index seek rather than a sort of the conversation.
    //
    // Its SENDER is a different matter. Asking for it per chat is a second query for each, and one
    // `IN (...)` answers them all. TWO queries for the whole list, not two per chat. The per-chat
    // SQL is right -- each lookup is a covering-index seek -- but going through `messages()` once
    // per chat costs statement preparation, row mapping and an actor hop apiece, which dwarf the
    // seeks.
    var lastByChatGUID: [String: IMessageRow] = [:]
    if query.withLastMessage {
      let byChatRowID = try await messageReads.lastMessages(forChatRowIDs: rows.map(\.rowID))
      for row in rows {
        if let last = byChatRowID[row.rowID] { lastByChatGUID[row.guid] = last }
      }
    }
    let handlesByRowID = try await handleReads.handles(
      rowIDs: lastByChatGUID.values.compactMap(\.handleID))

    // Batched, like `lastMessages(forChatRowIDs:)` and `handles(rowIDs:)` three lines above.
    // A query per row here would cost the most of anywhere, because this is the route every
    // client hits when it connects: `Query.parse` sets `withParticipants` unconditionally and the
    // limit defaults to 1000.
    let participantsByChat =
      query.withParticipants
      ? try await chatReads.participants(forChatRowIDs: rows.map(\.rowID))
      : [:]

    var results: [ChatProjection] = []
    for row in rows {
      let participants = participantsByChat[row.rowID] ?? []

      var lastMessage: MessageReader.MessageProjection?
      if let last = lastByChatGUID[row.guid] {
        // Only the handle: a nested last message carries neither its own
        // chats nor its attachments.
        var context = MessageSerializer.Context()
        if let handleID = last.handleID {
          context.handle = handlesByRowID[handleID]
        }
        lastMessage = MessageReader.MessageProjection(row: last, relations: context)
      }

      results.append(
        ChatProjection(
          row: row, participants: participants, lastMessage: lastMessage,
          wantsLastMessage: query.withLastMessage))
    }
    return results
  }
}
