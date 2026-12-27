//  MessageReader
//  Reading messages: listings, lookups, counts, hydration and the wire form of each.
//
//  The read half of the message family (`MessageInterfaces`), and the one value the other
//  five share: `MessageSender`, `MessageEditor`, `SendLaterInterface`, `PollInterface` and
//  `AppBalloonInterface` each hold this reader rather than building their own, the way
//  `ChatInterface.messageReader` does, because the reader carries the attachment-metadata cache
//  and a fresh one per interface starts it empty.
//
//  Controllers stay thin and delegate here, and the same methods serve the HTTP routes, the
//  legacy socket commands, and the SwiftUI app. Nothing here reaches Messages, so the reader
//  holds no helper at all.

import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation
import Logging

package struct MessageReader: Sendable {

  /// The chat.db readers the family uses, one per question. Module-visible on purpose: each
  /// of the family's other interfaces runs the queries only it needs (Send Later's pending
  /// rows, a poll's thread, an app session's first turn) through the reader held here,
  /// rather than being handed a database of its own.
  let messageReads: MessageReads
  let chatReads: ChatReads
  let handleReads: HandleReads
  let attachmentReads: AttachmentReads
  let countReads: CountReads
  let activityReads: ActivityReads
  let appBalloonReads: AppBalloonReads
  private let serializer: MessageSerializer

  /// Attachment dimensions and durations, cached across requests. See
  /// `AttachmentMetadataReader`: this is why it is a stored property rather than built per
  /// call: the cache is the point. Not private only so a test can assert that the family and
  /// the chat interface share the one instance.
  package let attachmentMetadata = AttachmentMetadataReader()

  package init(chatDatabase: ChatDatabase, serializer: MessageSerializer) {
    self.messageReads = chatDatabase.messageReads
    self.chatReads = chatDatabase.chatReads
    self.handleReads = chatDatabase.handleReads
    self.attachmentReads = chatDatabase.attachmentReads
    self.countReads = chatDatabase.countReads
    self.activityReads = chatDatabase.activityReads
    self.appBalloonReads = chatDatabase.appBalloonReads
    self.serializer = serializer
  }

  // MARK: - Reading

  package struct Query: Sendable {
    package var chatGUID: String?
    package var limit: Int
    package var offset: Int
    package var ascending: Bool
    package var after: Date?
    package var before: Date?
    /// Which date `after` and `before` bracket. `created` unless the request says
    /// otherwise; see `dateField(named:)`.
    package var dateField: MessageQuery.DateField
    /// Which related objects to load. Each costs a query per row, so none are loaded
    /// unless asked for: participants especially, which is where a chat listing spends
    /// most of its time when loaded unconditionally.
    package var withChats: Bool
    package var withAttachments: Bool
    package var withHandle: Bool
    package var withChatParticipants: Bool
    /// The three blob columns, each gated by its own `with` entry.
    ///
    /// Off by default, matching `DEFAULT_MESSAGE_CONFIG`, and the default is the point:
    /// a decoded `attributedBody` is frequently larger than the rest of the message put
    /// together, so serializing one per row unasked turns a 1000-message page into
    /// something several times the size a client has ever received. They are `null` on the
    /// wire until requested.
    package var withAttributedBody: Bool
    package var withMessageSummaryInfo: Bool
    package var withPayloadData: Bool
    /// Whether an iMessage-app balloon carries `appPayload`, its archive decoded. Off unless
    /// asked for, so a default response is byte-for-byte the reference's. See
    /// `MessageReader.withAppPayload(_:row:)`.
    package var withAppPayload: Bool
    /// Whether an attachment carries `height`, `width` and `metadata`.
    ///
    /// Off unless the caller asks for `attachment.metadata`. Reading it means opening
    /// each attachment off disk, so a page of image messages pays a file probe per row:
    /// which is why the reference makes the message routes opt in even though the
    /// serializer's own default is on.
    package var withAttachmentMetadata: Bool

    /// `convertAttachments`: whether an attachment's `mimeType` and `transferName` describe
    /// the file the download will serve rather than the one iMessage stored. See
    /// `AttachmentSerializerConfig.convert`.
    package var convertAttachments: Bool

    /// The `where` clause, understood. See `MessageFilter` in BBIMessageModel.
    ///
    /// Carried on the query rather than passed beside it so the listing and the `total`
    /// that describes it cannot be filtered differently: they were, and a `total` counting
    /// every message in the database against pages of filtered ones is what made the app's
    /// incremental sync ask for 417 pages of a 50-message delta.
    package var filters: [MessageFilter]

    package init(
      chatGUID: String? = nil,
      limit: Int = 100,
      offset: Int = 0,
      ascending: Bool = false,
      after: Date? = nil,
      before: Date? = nil,
      dateField: MessageQuery.DateField = .created,
      withChats: Bool = false,
      withAttachments: Bool = false,
      withHandle: Bool = true,
      withChatParticipants: Bool = false,
      withAttributedBody: Bool = false,
      withMessageSummaryInfo: Bool = false,
      withPayloadData: Bool = false,
      withAppPayload: Bool = false,
      withAttachmentMetadata: Bool = false,
      filters: [MessageFilter] = [],
      convertAttachments: Bool = true
    ) {
      self.chatGUID = chatGUID
      // Clamped, like every paged route here; see `Page` for why. `{"limit": -1}` meant
      // "every message in the database", decoded and serialized.
      let page = Page(limit: limit, offset: offset)
      self.limit = page.limit
      self.offset = page.offset
      self.ascending = ascending
      self.after = after
      self.before = before
      self.dateField = dateField
      self.withChats = withChats
      self.withAttachments = withAttachments
      self.withHandle = withHandle
      self.withChatParticipants = withChatParticipants
      self.withAttributedBody = withAttributedBody
      self.withMessageSummaryInfo = withMessageSummaryInfo
      self.withPayloadData = withPayloadData
      self.withAppPayload = withAppPayload
      self.withAttachmentMetadata = withAttachmentMetadata
      self.filters = filters
      self.convertAttachments = convertAttachments
    }

    /// The window this query serves, for the listing's metadata.
    package var page: Page { Page(limit: limit, offset: offset) }

    /// The attachment config these flags describe.
    package var attachmentConfig: AttachmentSerializerConfig {
      AttachmentSerializerConfig(
        convert: convertAttachments, loadMetadata: withAttachmentMetadata)
    }

    /// The serializer config these flags describe.
    ///
    /// Each `with` flag is honored rather than passing `.full` unconditionally. The
    /// reference gates `attributedBody`, `messageSummaryInfo` and `payloadData` behind `with`
    /// and defaults them to `null`; measured against a live Electron server, that is the
    /// difference between `"attributedBody": null` and a fully expanded run array on every
    /// row of every page.
    package var serializerConfig: MessageSerializerConfig {
      MessageSerializerConfig(
        parseAttributedBody: withAttributedBody,
        parseMessageSummary: withMessageSummaryInfo,
        parsePayloadData: withPayloadData,
        loadChatParticipants: withChatParticipants,
        includeChats: true
      )
    }

    /// Parses the shape clients send.
    ///
    /// `with` is a list of relation names; see `RequestedRelations` for the spellings and
    /// for why matching is by substring rather than the reference's exact membership.
    ///
    /// **Throws on a `where` clause this server does not understand**, rather than dropping
    /// it. A filter that is accepted and not applied answers the wrong question with a 200,
    /// which is how a sync asking for "messages after ROWID n" was handed the newest
    /// thousand messages instead and never noticed. See `MessageFilter`.
    package static func parse(_ body: JSONValue) throws -> Query {
      let values = RequestValues(body)
      let relations = RequestedRelations(try values.read(MessageQueryInput.with))

      var query = Query(
        chatGUID: try values.read(MessageQueryInput.chatGuid),
        // `Number.parseInt`, as the reference reads both, so a `"25"` the validator passed is
        // 25 rather than the default page.
        limit: try values.read(MessageQueryInput.limit) ?? 100,
        offset: try values.read(MessageQueryInput.offset) ?? 0,
        ascending: (try values.read(MessageQueryInput.sort) ?? "DESC").uppercased() == "ASC",
        after: try values.read(MessageQueryInput.after),
        before: try values.read(MessageQueryInput.before),
        dateField: try Self.dateField(named: try values.read(MessageQueryInput.dateField)),
        withAttachmentMetadata: relations.attachmentMetadata,
        filters: try Self.filters(in: values),
        // Absent means true, which is the reference's default.
        convertAttachments: try values.read(MessageQueryInput.convertAttachments) ?? true
      )
      query.load(relations)
      return query
    }

    /// `parse`, as `POST /message/query` reads its body: a `where` statement this server
    /// cannot apply is refused as `InterfaceError.invalidRequest` carrying the statement's own
    /// sentence (`MessageFilter.Unsupported.body`), the 400 the route answers with. A 200 over
    /// a filter nobody ran answers a different question from the one asked.
    package init(v1 values: RequestValues) throws {
      do {
        self = try Self.parse(values.raw)
      } catch let unsupported as MessageFilter.Unsupported {
        throw InterfaceError.invalidRequest(unsupported.body)
      }
    }

    /// A lookup by GUID (`GET /message/:guid`), loading what `relations` names.
    ///
    /// Through `load(_:)`, the reading `parse` gives `/message/query`, so the two routes
    /// cannot disagree about what a `with` entry loads. Two spellings of one rule drift: a
    /// lookup that names three relations and defaults the rest answers a client asking for
    /// `attributedBody` with a message that has no text. `attachment.metadata` is the one
    /// flag `parse` reads that this does not: it is set beside the listing's other options,
    /// and the lookup's answer does not carry it.
    package init(find relations: RequestedRelations) {
      self.init()
      load(relations)
    }

    /// The relation flags both message routes read from `with`, in one place.
    mutating func load(_ relations: RequestedRelations) {
      withChats = relations.chats
      withAttachments = relations.attachments
      // ALWAYS. The reference left-joins `message.handle` unconditionally and has no
      // `withHandle` parameter at all, so a null handle here is a different answer to the
      // same request.
      withHandle = true
      withChatParticipants = relations.chatParticipants
      withAttributedBody = relations.attributedBody
      withMessageSummaryInfo = relations.messageSummaryInfo
      withPayloadData = relations.payloadData
      withAppPayload = relations.appPayload
    }

    /// `dateField` on the wire: which date `after` and `before` bracket.
    ///
    /// Ours, not the reference's: it brackets on `date` alone, and absent (or `created`)
    /// does the same here, so a client that never sends it sees no change. `delivered`,
    /// `read`, `updated` (either), `edited` and `retracted` are what an incremental sync
    /// asks for after being offline: a receipt, an edit or an unsend moves that one column
    /// and nothing else. A value outside the six is REFUSED rather than read as the
    /// default, because a sync that asked for "read since" and was answered with "sent
    /// since" cannot tell.
    package static func dateField(named name: String?) throws
      -> MessageQuery.DateField
    {
      switch name?.lowercased() {
      case nil, "", "created": return .created
      case "delivered": return .delivered
      case "read": return .read
      case "updated": return .updated
      case "edited": return .edited
      case "retracted": return .retracted
      default:
        throw InterfaceError.invalidRequest(
          "`dateField` must be one of `created`, `delivered`, `read`, `updated`, `edited` "
            + "or `retracted`")
      }
    }

    /// The `where` array, as typed filters.
    ///
    /// The JSON-to-`FilterArgument` step lives HERE rather than in BBIMessage, which owns
    /// the filter and the SQL: that target sits below the wire layer and must not learn the
    /// shape of an HTTP body to read a database.
    static func filters(in values: RequestValues) throws -> [MessageFilter] {
      guard let clauses = try values.read(MessageQueryInput.where) else { return [] }
      return try clauses.map { clause in
        // A clause with no `statement` is REFUSED, not skipped. The reference's validator
        // declares `"where.*.statement": "required|string"` and 400s the request, and
        // skipping it here would be the same silent no-op this whole filter exists to end:
        // a client sending a malformed clause would be told nothing and handed unfiltered
        // rows.
        guard let statement = clause["statement"]?.stringValue else {
          throw MessageFilter.Unsupported(statement: "")
        }
        var arguments: [String: FilterArgument] = [:]
        if case .object(let raw)? = clause["args"] {
          for (name, value) in raw {
            switch value {
            case .int(let number): arguments[name] = .number(Int64(number))
            case .int64(let number): arguments[name] = .number(number)
            case .string(let text): arguments[name] = .text(text)
            case .bool(let flag): arguments[name] = .number(flag ? 1 : 0)
            case .array(let values): arguments[name] = .list(values.compactMap(\.stringValue))
            // A double, an object or a null is not something any statement here binds.
            // Left out, so the statement is refused by its own `Unsupported` rather than
            // silently matching with a value it cannot use.
            default: break
            }
          }
        }
        return try MessageFilter.parse(statement: statement, arguments: arguments)
      }
    }
  }

  /// A message together with the relations that were loaded alongside it.
  ///
  /// What this layer returns instead of pre-serialized JSON. The wire form is produced at
  /// the HTTP edge by `serialize`, one serializer call for every path, and the parity
  /// fixtures pin the bytes it produces.
  ///
  /// Absent-vs-null does not depend on the projection, and that is worth stating because it
  /// looks as if it would: whether `dateEdited` appears at all is decided by the row's
  /// `IMessageRow.schemaVariant`, read from the columns the schema has, not by whether a value
  /// here is nil. The projection carries rows, and the rows carry the shape.
  package struct MessageProjection: Sendable {
    package let row: IMessageRow
    package let relations: MessageSerializer.Context
  }

  package func query(_ query: Query) async throws -> [MessageProjection] {
    let rows = try await messageReads.messages(Self.databaseQuery(query))
    return try await project(rows, query: query)
  }

  /// What `POST /message/query` answers: the page and its total, or that the chat it names
  /// does not exist.
  package enum Listing: Sendable {
    /// `query.chatGUID` names no chat. Nothing was queried.
    case unknownChat(guid: String)
    /// The rows, and how many the same query selects across every page.
    case page([MessageProjection], total: Int)
  }

  /// The sentence `Listing.unknownChat` is answered with, naming the GUID the client sent.
  package static func unknownChatSentence(_ guid: String) -> String {
    "No chat found with GUID: \(guid)"
  }

  /// A listing, refused before any query when the chat it names does not exist.
  ///
  /// The reference short-circuits that case with a 200, `data: []` and a message naming the
  /// GUID, and all three are contractual: running the query instead returns the same empty
  /// array under the generic sentence and a full metadata block, so a client cannot tell
  /// "this chat has no messages matching" from "there is no such chat".
  ///
  /// The lookup is `ChatReads.chat(guid:)`, the one `ChatInterface.find(guid:query:)` makes,
  /// never a string comparison: a GUID's service prefix is not part of its identity, and on
  /// macOS 26 every stored prefix is `any`, so comparing the string a client sent would
  /// report every chat missing on a Tahoe host. See AGENTS.md rule 3.
  package func listing(_ query: Query) async throws -> Listing {
    if let chatGUID = query.chatGUID, try await chatReads.chat(guid: chatGUID) == nil {
      return .unknownChat(guid: chatGUID)
    }
    let messages = try await self.query(query)
    // EVERY condition the listing was filtered by, `where` included, because `total` is
    // built from the same query as the rows: a whole-database total against pages of a
    // fifty-message delta sends a client asking for four hundred pages.
    return .page(messages, total: try await total(query))
  }

  /// How many messages `query` selects across every page: the `metadata.total` beside a
  /// listing.
  ///
  /// Built from the same `databaseQuery` the rows are, so every condition the page was
  /// filtered by is one the total is filtered by. Two routes page messages, and a count each
  /// spelled out for itself drifts: one that names the chat and forgets `after` and `before`
  /// tells a client asking for the messages since its last sync the size of the whole
  /// conversation. The reference's total is filtered exactly as its page is.
  package func total(_ query: Query) async throws -> Int {
    try await countReads.messageCount(Self.databaseQuery(query))
  }

  /// `MessageReads`' form of a listing. The window (`limit`, `offset`, order) is carried
  /// but plays no part in a count.
  private static func databaseQuery(_ query: Query) -> MessageQuery {
    MessageQuery(
      chatGUID: query.chatGUID,
      after: query.after,
      before: query.before,
      limit: query.limit,
      offset: query.offset,
      ascending: query.ascending,
      requiresChat: query.withChats,
      filters: query.filters,
      dateField: query.dateField
    )
  }

  package func find(
    guid: String, query: Query = Query()
  ) async throws -> MessageProjection? {
    guard let row = try await messageReads.message(guid: guid) else { return nil }
    return try await project([row], query: query).first
  }

  /// Wire form, for the HTTP layer.
  package func serialize(_ projections: [MessageProjection], query: Query) -> [JSONValue] {
    projections.map { projection in
      let serialized = serializer.serialize(
        projection.row, context: projection.relations,
        config: query.serializerConfig,
        attachmentConfig: query.attachmentConfig
      )
      return query.withAppPayload
        ? Self.withAppPayload(serialized, row: projection.row) : serialized
    }
  }

  /// Wire form under an explicit serializer configuration, for routes whose shape is fixed
  /// by the route rather than by a query: hydration sends `.full` regardless.
  package func serialize(
    _ projections: [MessageProjection], config: MessageSerializerConfig
  ) -> [JSONValue] {
    projections.map { serializer.serialize($0.row, context: $0.relations, config: config) }
  }

  package func serialize(_ projection: MessageProjection, query: Query) -> JSONValue {
    serialize([projection], query: query)[0]
  }

  /// What the three count routes narrow a message count by.
  package struct CountQuery: Sendable {
    package var chatGUID: String?
    package var after: Date?
    package var before: Date?
    /// `.updated` counts by `date_delivered`/`date_read` rather than `date`, which is what
    /// `GET /message/count/updated` asks. A field of the query rather than a separate
    /// method, so that route gets `chatGuid` and the row-id window for free; it had none of
    /// the three.
    package var dateField: MessageQuery.DateField
    /// Only the messages the account sent, which `GET /message/count/me` asks.
    package var onlyFromMe: Bool
    /// `minRowId`, inclusive. Accepted by all three count routes.
    package var minRowID: Int64?
    /// `maxRowId`, inclusive.
    package var maxRowID: Int64?

    package init(
      chatGUID: String? = nil,
      after: Date? = nil,
      before: Date? = nil,
      dateField: MessageQuery.DateField = .created,
      onlyFromMe: Bool = false,
      minRowID: Int64? = nil,
      maxRowID: Int64? = nil
    ) {
      self.chatGUID = chatGUID
      self.after = after
      self.before = before
      self.dateField = dateField
      self.onlyFromMe = onlyFromMe
      self.minRowID = minRowID
      self.maxRowID = maxRowID
    }
  }

  /// How many messages `query` selects. A page's `metadata.total` is `total(_:)`, which is
  /// filtered by the page's own query; this is the bare count the count routes answer.
  package func count(_ query: CountQuery = CountQuery()) async throws -> Int {
    try await countReads.messageCount(
      MessageQuery(
        chatGUID: query.chatGUID, after: query.after, before: query.before,
        onlyFromMe: query.onlyFromMe, minRowID: query.minRowID, maxRowID: query.maxRowID,
        dateField: query.dateField
      )
    )
  }

  /// Loads relations and serializes.
  ///
  /// Relations are fetched for the WHOLE PAGE, in one query each, rather than per message. Per
  /// message they are three statements a row -- a handle lookup, a chats query and an attachments
  /// query -- so a 1000-row page runs 3,000 of them: more than the cost of fetching the rows
  /// themselves, and all of it serialized through the single database queue, so it head-of-line
  /// blocks every other client for the duration. Each plan is fine on its own; the count is the
  /// problem, and at the 1000-row limit the route accepts it is the bottleneck.
  ///
  /// Loads whatever relations the query asked for, leaving the serializer call to the
  /// caller.
  /// Module-visible: `SentMessages` and the family's other interfaces load what they wait
  /// for through it, so every row comes through the one cache.
  func project(
    _ rows: [IMessageRow], query: Query
  ) async throws -> [MessageProjection] {
    var results: [MessageProjection] = []
    // Memoized ACROSS the page, not per message. A conversation's participants are the same
    // for every message in it, and a page is usually a handful of chats: without this a
    // 1000-message page asks the same question a thousand times. `EventHydrator` caches the
    // same lookup for the same reason.
    var participantsByChatGUID: [String: [HandleRow]] = [:]

    // One query each, for the page. Empty when the query did not ask, so nothing is read
    // that would not have been read before.
    let handlesByRowID =
      query.withHandle
      ? try await handleReads.handles(rowIDs: rows.compactMap(\.handleID))
      : [:]
    let chatsByMessageGUID =
      query.withChats
      ? try await chatReads.chats(forMessageGUIDs: rows.map(\.guid))
      : [:]
    let attachmentsByMessageGUID =
      query.withAttachments
      ? try await attachmentReads.attachments(forMessageGUIDs: rows.map(\.guid))
      : [:]

    for row in rows {
      var context = MessageSerializer.Context()

      if query.withHandle, let handleID = row.handleID {
        context.handle = handlesByRowID[handleID]
      }
      if query.withChats {
        context.chats = chatsByMessageGUID[row.guid] ?? []
        // `chats.participants` was ACCEPTED AND NEVER LOADED, so every chat on a message
        // arrived with an empty participant list and `includeParticipants` rendered it as
        // one. The client works around it by fetching each chat again (its incremental sync
        // calls `chat.fetchOne(…, with: participants)` per chat and its comment reasons that
        // the message API omits them "for efficiency"), which is one extra request per chat
        // on every sync of a new conversation.
        if query.withChatParticipants {
          for chat in context.chats {
            if let cached = participantsByChatGUID[chat.guid] {
              context.participantsByChatGUID[chat.guid] = cached
              continue
            }
            let loaded = try await chatReads.participants(chatGUID: chat.guid)
            participantsByChatGUID[chat.guid] = loaded
            context.participantsByChatGUID[chat.guid] = loaded
          }
        }
      }
      if query.withAttachments {
        // Metadata is read off disk only when asked: `withAttachmentMetadata` gates the
        // file probe (see `Query`, whose header says why it is opt-in). The reader caches
        // by GUID so a page that repeats an attachment pays once.
        await context.load(
          attachments: attachmentsByMessageGUID[row.guid] ?? [],
          from: attachmentMetadata,
          withMetadata: query.withAttachmentMetadata)
      }
      results.append(MessageProjection(row: row, relations: context))
    }
    return results
  }

  /// The messages behind a set of GUIDs, with no relations loaded.
  ///
  /// For the hydration route: a client holding notification payloads asks for the full
  /// messages behind them. Deduplicated, because a message in several chats produces several
  /// notifications and the client should not pay for the same lookup twice.
  ///
  /// A GUID that no longer resolves is OMITTED rather than erroring the batch. A message
  /// deleted between the notification and the hydration is normal, and failing the whole
  /// request would lose the eleven that were fine.
  /// - Parameter withAttachments: whether to load each message's attachments. The handle
  ///   and the chats are ALWAYS loaded and are not optional, because this route exists to
  ///   turn a notification into a message a client can display and file.
  package func hydrate(
    guids: [String], withAttachments: Bool
  ) async throws -> [MessageProjection] {
    // Through `project`, like every other read, rather than building empty contexts.
    //
    // An empty `MessageSerializer.Context()` per message would answer `handle: null`,
    // `chats: []` and `attachments: []` unconditionally, and leave the `withAttachments` flag
    // the handler parses read nowhere. That is the worst place in the API for it: hydration
    // IS the notification path, and the codec that turns an event into a notification reads
    // `payload.handle.address`. A client hydrating a burst would receive messages it could
    // not attribute to a sender or place in a conversation, with a 200 and a well-formed
    // body.
    let query = Query(
      withChats: true,
      withAttachments: withAttachments,
      withHandle: true,
      withChatParticipants: true
    )
    // ONE query per batch, through the `guidIn` filter. A lookup per GUID costs 100 statements to
    // hydrate 100 notifications, on precisely the path where that matters: hydration IS the
    // notification path, so it runs during the bursts, and every one of those queries serializes
    // through the single database queue.
    //
    // Chunked because SQLite's default host-parameter limit is 999 and a client may hand
    // over more GUIDs than that.
    var seen = Set<String>()
    let wanted = guids.filter { seen.insert($0).inserted }
    var rows: [IMessageRow] = []
    for chunk in wanted.chunked(into: ChatDatabase.hydrationChunk) {
      var batch = MessageQuery(limit: chunk.count, offset: 0)
      batch.filters = [.guidIn(chunk)]
      rows += try await messageReads.messages(batch)
    }
    // The CALLER's order, which a single query cannot give: SQLite returns rows in the
    // order its plan reaches them, and a client hydrating a burst files them in the order
    // it asked. A GUID that no longer resolves is omitted.
    let byGUID = Dictionary(rows.map { ($0.guid, $0) }, uniquingKeysWith: { first, _ in first })
    return try await project(wanted.compactMap { byGUID[$0] }, query: query)
  }

  // MARK: - What the family's other interfaces read through this one

  /// The row behind a GUID, or the reference's refusal.
  ///
  /// `invalidRequest` (a 400) and not `notFound`. It reads wrong and it is what ships: the
  /// reference's message-action routes all open with
  /// `if (!message) throw new BadRequest({ error: "Selected message does not exist!" })`.
  @discardableResult
  func requireMessage(_ guid: String) async throws -> IMessageRow {
    guard let row = try await messageReads.message(guid: guid) else {
      throw InterfaceError.invalidRequest(ReferenceMessages.selectedMessageMissing)
    }
    return row
  }

  /// The chat a message belongs to, from chat.db.
  ///
  /// The route carries only the message GUID, and the helper cannot fill the gap: an
  /// `IMMessageItem` fetched by GUID reports `chatIdentifier = nil`, so there is nothing on
  /// the message itself to resolve a conversation from. The database has the join, so the
  /// lookup belongs here.
  ///
  /// A message in more than one chat takes the first; that only happens for rows the
  /// database has duplicated, and either answer names the same conversation.
  func owningChat(of messageGUID: String) async throws -> ChatIdentifier {
    let chats = try await chatReads.chats(forMessageGUID: messageGUID)
    guard let guid = chats.first?.guid else {
      // "Associated chat not found!", not "does not exist": the reference reports the two
      // separately, and they mean different things to whoever is reading the error: a GUID
      // that names nothing, versus a message that is real and belongs to no conversation.
      // Callers check the message FIRST so this one only ever means the second.
      throw InterfaceError.invalidRequest(ReferenceMessages.associatedChatMissing)
    }
    return ChatIdentifier(guid)
  }

  /// Whether `chat.db` can record a scheduled message at all. Half of Send Later's gate;
  /// see `SendLaterInterface.checkSendLaterSupported`.
  var recordsSchedules: Bool { messageReads.supportsScheduledMessages }

  /// The event `message` is announced as, serialized by this reader's serializer. What each
  /// kind carries is `MessageAnnouncements`.
  func announcement(
    _ kind: MessageAnnouncements.Kind, of message: MessageProjection,
    echoing echoed: [String: JSONValue]
  ) -> ServerEvent {
    MessageAnnouncements.event(
      kind, row: message.row, context: message.relations, serializer: serializer,
      echoing: echoed)
  }

  /// The wire shape of a send: the serialized message, and `tempGuid` if the client sent one.
  ///
  /// `.full` is the reference's send config exactly: `parseAttributedBody`,
  /// `parseMessageSummary` and `parsePayloadData` on, participants off. A send is the one
  /// read where the blob columns are not opt-in: the client is being handed back the message
  /// it just composed, and the reference has always parsed them here.
  ///
  /// **There is no `backend` key.** `POST /message/text` carried one, naming which send path ran,
  /// from the first commit of this server, and nothing ever read it: no client was told it exists,
  /// the reference has never sent it, and the comment justifying it claimed clients "read this to
  /// confirm it took", which they cannot have. The case it would cover does not arise either: a
  /// request for a subject, effect or reply that only AppleScript can serve is REFUSED rather than
  /// quietly downgraded (see `sendText`), and for a plain message the two backends are
  /// indistinguishable in the result. `MessageSender.SendOutcome.backend` still records which ran,
  /// for the log and for the caller; it is not on the wire.
  ///
  /// The identifier fallback below is what happens when hydration timed out or `chat.db` could
  /// not be read back (`awaitJoined`). It is not the
  /// contract and it is not meant to be reached; it is there because a send that Messages
  /// accepted must answer 200 with SOMETHING a client can correlate, rather than failing and
  /// inviting a duplicate send.
  package func serialize(_ outcome: MessageSender.SendOutcome, tempGUID: String? = nil) -> JSONValue
  {
    guard let message = outcome.message else {
      var object = JSONObjectBuilder()
      object.set("guid", outcome.messageGUID.map(JSONValue.string))
      object.set("chatGuid", outcome.chatGUID.map(JSONValue.string))
      object.set("tempGuid", tempGUID.map(JSONValue.string))
      return object.build()
    }

    // `appPayload` on an app balloon: the reply to `POST message/app` is the only place a
    // client that let the server mint the session can learn it before a reply arrives.
    var serialized = Self.withAppPayload(
      serializer.serialize(message.row, context: message.relations, config: .full),
      row: message.row)
    // Merged after serializing, not passed in: `tempGuid` is the client's own correlation
    // token echoed back, not a column, and it is absent when the client sent none.
    if let tempGUID {
      serialized = serialized.merging(["tempGuid": .string(tempGUID)])
    }
    return serialized
  }

  /// Whether the row Messages wrote records a failure.
  ///
  /// A send can be accepted and then fail, and the reference reports that as a 500 carrying
  /// the message (`IMessageError`, "Message sent with an error. See attached message")
  /// rather than as a 200. It is the most depended-on error response in the API: clients read
  /// `data.error` to show a red exclamation mark against the message they just sent.
  package static func sendFailed(_ outcome: MessageSender.SendOutcome) -> Bool {
    (outcome.message?.row.error ?? 0) != 0
  }
}
