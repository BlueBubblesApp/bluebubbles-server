//  ChatDatabase
//  Read-only access to chat.db: the handle, the schema profile, the query plan and the caches,
//  and the focused readers built over them.
//
//  Raw SQL behind typed request structs rather than an ORM, because Apple owns this schema
//  and changes it per release: an entity model forces version branching into the type
//  definitions.
//
//  Two rules hold everywhere in this file and in every reader beside it:
//    - Never SELECT *. A column that vanished takes the query with it, and Sequoia removes
//      a table Sonoma has.
//    - Never widen a query to avoid a join. We cannot add indexes, so a query that misses
//      the ones Messages.app ships full-scans `message`, which is the worst case on the old
//      hardware this targets. `QueryPlanTests` plans every statement the readers run, and a
//      reader method without an entry in its catalog fails the build.
//
//  The context holds what every reader shares and nothing a single reader owns. The reads
//  themselves are split by the question they answer: `MessageReads`, `ChatReads`,
//  `HandleReads`, `AttachmentReads`, `CountReads`, `ActivityReads`, `AppBalloonReads`, and the
//  two feeds that run on the watch connection rather than for a request, `ChangeFeed` (the
//  change detector) and `SearchFeed` (the search indexer). A consumer is handed the narrowest
//  of them it can use. Every reader is a value over this one context, so the caches, the
//  profile and the query plan exist once however many readers are made: the caches are
//  `Locked`, shared by every copy.
//
//  See `docs/agents/database.md`.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB
import Logging

package struct ChatDatabase: Sendable {

  /// Internal rather than private, like the state below it that the readers use: each
  /// reader lives in its own file, and Swift's `private` stops at the file.
  let database: ReadOnlyDatabase
  let profile: SchemaProfile

  /// Whether this database's `chat_message_join.message_date` can order a chat's messages.
  /// Probed once, lazily; see `joinDatesCanOrderAChat()`. Two callers racing the probe both
  /// run it and reach the same answer, which is why the race is not worth preventing.
  private let joinDates = Locked<Bool?>(nil)

  /// Counts, held against the commit counter that produced them. See
  /// `CountReads.messageCount(_:)`.
  let countCache = Locked(TokenCache<CountKey>())

  /// Balloon artwork by bundle id, with a TTL. See `AppBalloonReads.balloonIcon(bundleID:)`.
  /// `Data?` because a MISS is the expensive answer and the one worth remembering: a full scan
  /// that finds nothing costs the same as one that finds something.
  let balloonIcons = Locked(
    BoundedCache<String, Data?>(capacity: 16, ttl: .seconds(3600)))

  /// Chat GUID to the ROWIDs it names. See `chatRowIDs(for:)`.
  let chatRowIDCache = Locked(TokenCache<String>())

  /// Whether a set of chats is worth merging, by its ROWIDs: one entry per MCP token's list.
  /// See `mergedChatRowIDs(for:)`.
  let mergeableChats = Locked(BoundedCache<[Int64], Bool>(capacity: 64, ttl: .seconds(3600)))

  /// Renders a query into SQL. Holds no database and no cache; see `MessageQueryPlan`.
  let queryPlan: MessageQueryPlan

  /// The search index, when this install has one.
  ///
  /// Optional because it is opt-in and because most holders of a `ChatDatabase` have nothing
  /// to do with search: a test, the parity replay and the migration all build one and none
  /// of them should have to know this exists. Nil means every `.textLike` filter goes down
  /// the `LIKE` path, which is the behavior without the feature.
  let searchIndex: SearchIndexStore?

  let logger: Logger

  package init(
    database: ReadOnlyDatabase, profile: SchemaProfile, searchIndex: SearchIndexStore? = nil,
    logger: Logger = Logger(label: "bluebubbles.imessage.messages")
  ) {
    self.database = database
    self.profile = profile
    self.searchIndex = searchIndex
    self.logger = logger
    self.queryPlan = MessageQueryPlan(dateUnit: profile.dateUnit)
  }

  /// Whether a search index was supplied at construction.
  ///
  /// Exists for one assertion: that the composition root hands one over. The parameter
  /// defaults to nil, so a database built without it is well-formed and silently never
  /// consults an index — which is exactly the wiring bug that shipped past every unit test
  /// in `MessageSearchIndexServiceTests`, because each of those injects its own.
  package var hasSearchIndex: Bool { searchIndex != nil }

  var dateUnit: AppleTimestamp.Unit { profile.dateUnit }

  /// Whether anything was committed to chat.db, as a comparable token. See
  /// `ReadOnlyDatabase.changeToken()`.
  package func changeToken() async throws -> Int {
    try await database.changeToken()
  }

  // MARK: - The readers

  package var messageReads: MessageReads { MessageReads(self) }
  package var chatReads: ChatReads { ChatReads(self) }
  package var handleReads: HandleReads { HandleReads(self) }
  package var attachmentReads: AttachmentReads { AttachmentReads(self) }
  package var countReads: CountReads { CountReads(self) }
  package var activityReads: ActivityReads { ActivityReads(self) }
  package var appBalloonReads: AppBalloonReads { AppBalloonReads(self) }
  package var changeFeed: ChangeFeed { ChangeFeed(self) }
  package var searchFeed: SearchFeed { SearchFeed(self) }

  // MARK: - Column sets
  //
  // Requested columns, filtered to what this schema actually has. Ordered roughly as the
  // serializer needs them so the mapping below reads top to bottom.

  /// Exactly the columns `IMessageRow` maps, and no others.
  ///
  /// A column selected and never mapped costs every message read its bytes and a slot in
  /// the row's column index, for nothing anybody can see. The serializer reads
  /// `IMessageRow`, never a raw row, so a column it needs becomes a field there first and
  /// then joins this list. `MessageColumnTests` holds both directions.
  static let messageColumns: [String] = [
    "ROWID", "guid", "text", "handle_id", "subject", "country", "attributedBody",
    "error", "date", "date_read", "date_delivered", "is_delivered",
    "is_from_me", "is_delayed", "is_auto_reply",
    "is_system_message", "is_sent", "has_dd_results", "is_service_message",
    "is_forward", "is_archive", "cache_has_attachments",
    "cache_roomnames", "is_audio_message",
    "date_played", "item_type", "other_handle", "group_title",
    "group_action_type", "share_status", "share_direction", "is_expirable",
    "associated_message_guid",
    "associated_message_type", "associated_message_emoji", "schedule_type", "schedule_state",
    "balloon_bundle_id", "payload_data",
    "expressive_send_style_id", "time_expressive_send_played",
    "message_summary_info", "is_corrupt", "is_spam", "thread_originator_guid",
    "thread_originator_part", "date_edited", "date_retracted", "part_count",
    "was_delivered_quietly", "did_notify_recipient", "reply_to_guid",
  ]

  static let chatColumns: [String] = [
    "ROWID", "guid", "style", "state", "chat_identifier", "service_name",
    "account_login", "is_archived", "last_addressed_handle", "display_name", "group_id",
    "is_filtered", "successful_query", "last_read_message_timestamp",
    // A binary-plist blob, decoded on the way out exactly like `attributedBody`. It
    // carries `lastSeenMessageGuid`, `shouldForceToSMS` and the thread-response count;
    // without it `chat.properties` is an empty array on every chat.
    "properties",
  ]

  static let handleColumns: [String] = [
    "ROWID", "id", "country", "service", "uncanonicalized_id",
  ]

  static let attachmentColumns: [String] = [
    // `start_date` is deliberately absent: it was selected here and mapped by no row type,
    // so every attachment read paid for a column nothing could see.
    "ROWID", "guid", "filename", "uti", "mime_type",
    "transfer_state", "is_outgoing", "transfer_name", "total_bytes", "is_sticker",
    "hide_attachment", "original_guid",
    // A small binary plist, NULL on everything but a sticker. Decoded into the row's
    // `stickerPlacement`; nothing else in it is read.
    "sticker_user_info",
  ]

  // MARK: - Shared across the readers
  //
  // Used by more than one reader, so it belongs to none of them.

  /// How many bound values one statement carries: SQLite's default parameter limit is 999
  /// and the read routes accept a 1000-row page, so every `IN (…)` over ROWIDs or GUIDs is
  /// cut into slices of this.
  package static let hydrationChunk = 500

  /// A chat with somebody in it.
  ///
  /// One definition, used by the listing and by both counts, so a total can never disagree
  /// with the rows it claims to count.
  static let hasParticipantsClause =
    "EXISTS (SELECT 1 FROM chat_handle_join chj WHERE chj.chat_id = c.ROWID)"

  /// Whether `chat_message_join.message_date` can be used to order a chat's messages.
  ///
  /// It is a copy of `message.date` that Messages maintains, and nothing Apple publishes promises
  /// the two agree on every release and every migrated history. A row where the copy is zero or
  /// null would sort that message to the wrong end of the transcript — a wrong answer, not a slow
  /// one. So the database is asked rather than assumed: one covering-index seek, cached for the
  /// life of the context, and any disagreement falls back to `m.date` and the temp b-tree.
  ///
  /// A failure to probe answers false for THIS query, because the slow ordering is the
  /// correct one, and is not cached: a probe that failed says nothing about the rows, and
  /// caching its `false` kept every chat on the slow plan for the life of the process with
  /// nothing said. The next query asks again.
  func joinDatesCanOrderAChat() async -> Bool {
    if let known = joinDates.withLock({ $0 }) { return known }
    do {
      let usable = try await database.read { db in
        try Bool.fetchOne(
          db,
          sql: """
            SELECT NOT EXISTS (
              SELECT 1 FROM chat_message_join WHERE message_date = 0 OR message_date IS NULL
            )
            """) ?? false
      }
      joinDates.withLock { $0 = usable }
      return usable
    } catch {
      logger.warning(
        "Could not check whether join dates can order a chat; using the slower ordering",
        metadata: ["error": .string(String(describing: error))])
      return false
    }
  }

  /// The `chat` ROWIDs a GUID names, by `ChatGUID.matchPlan()`.
  ///
  /// Cached against the commit counter, like the counts are: chats are created rarely, and
  /// the lookup is a covering-index seek either way. Nil when the GUID resolves to nothing,
  /// which leaves the caller on the GUID-joined path and therefore on today's behavior --
  /// an empty result rather than a wrong one.
  func chatRowIDs(for guid: String) async -> [Int64]? {
    let key = "chatRowIDs|\(guid)"
    let token = try? await database.changeToken()
    if let token, let cached = chatRowIDCache.withLock({ $0.rowIDs(token: token, key: key) }) {
      return cached
    }

    let sql: SQL = "SELECT c.ROWID FROM chat c WHERE \(MessageQueryPlan.chatCondition(guid))"
    let resolved = try? await database.read { db in
      try Int64.fetchAll(db, SQLRequest<Int64>(literal: sql))
    }
    guard let resolved, !resolved.isEmpty else { return nil }
    if let token { chatRowIDCache.withLock { $0.store(resolved, token: token, key: key) } }
    return resolved
  }

  /// Which connection a statement runs on.
  ///
  /// A request reads through `read`; the change detector and the search indexer's per-tick
  /// seeks through the watch connection, which no request uses, so a slow client read cannot
  /// delay a tick. See `ReadOnlyDatabase.readOnWatchConnection`.
  enum Connection: Sendable {
    case request
    case watch
  }

  func read<T: Sendable>(
    on connection: Connection, _ body: @Sendable (Database) throws -> T
  ) async throws -> T {
    switch connection {
    case .request: try await database.read(body)
    case .watch: try await database.readOnWatchConnection(body)
    }
  }

  /// Full rows for the given ROWIDs, oldest first, on the connection the caller runs on.
  ///
  /// One statement shape for both callers, a page's newest messages and the detector's
  /// changed rows, and two connections, because only the detector's belongs on the watch one.
  /// Chunked so a large set cannot exceed SQLite's bound-parameter limit.
  func hydrate(rowIDs: [Int64], on connection: Connection) async throws -> [IMessageRow] {
    guard !rowIDs.isEmpty else { return [] }
    let columns = profile.select(Self.messageColumns, from: .message, alias: "m")
    let unit = dateUnit
    var collected: [IMessageRow] = []
    for chunk in rowIDs.chunked(into: Self.hydrationChunk) {
      let sql: SQL =
        "SELECT \(sql: columns) FROM message m WHERE m.ROWID IN (\(SQL.list(chunk))) "
        + "ORDER BY m.date ASC"
      collected += try await read(on: connection) { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
          .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
      }
    }
    return collected
  }

  /// The highest ROWID in the table, for detecting a `chat.db` that was replaced.
  ///
  /// `SEARCH message` on the integer primary key — the last entry of the b-tree.
  /// Not a count and not a scan. On the watch connection, because both of its
  /// callers ask it on a schedule rather than for a request.
  func highestMessageRowID() async throws -> Int64? {
    try await database.readOnWatchConnection { db in
      try Int64.fetchOne(db, sql: "SELECT MAX(ROWID) FROM message")
    }
  }

  /// The shared shape of the bulk relation reads: select the message GUID alongside the
  /// relation's columns, then group.
  ///
  /// The key column is aliased `bb_message_guid` because both `chat` and `attachment` have a
  /// `guid` of their own, and a duplicate name would resolve to whichever came first.
  func grouped<T: Sendable>(
    guids: [String],
    columns: String,
    from: String,
    orderBy: String,
    make: @escaping @Sendable (MappedRow) throws -> T
  ) async throws -> [String: [T]] {
    let wanted = Array(Set(guids))
    guard !wanted.isEmpty else { return [:] }
    var result: [String: [T]] = [:]
    for chunk in wanted.chunked(into: Self.hydrationChunk) {
      let sql: SQL = """
        SELECT m.guid AS bb_message_guid, \(sql: columns) \(sql: from)
        WHERE m.guid IN (\(SQL.list(chunk))) ORDER BY m.guid, \(sql: orderBy)
        """
      let pairs = try await database.read { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
          .mapRows(in: .chatDatabase) {
            (($0.optional("bb_message_guid") as String?) ?? "", try make($0))
          }
      }
      for (guid, value) in pairs { result[guid, default: []].append(value) }
    }
    return result
  }
}

/// A reader over one `ChatDatabase`: the shared state, under the names every reader's
/// statements use.
///
/// A protocol rather than a base type so each reader stays a plain value, and internal so the
/// shared state is reachable from this module's readers and from nothing outside it.
protocol ChatDatabaseReader: Sendable {
  var context: ChatDatabase { get }
}

extension ChatDatabaseReader {
  var database: ReadOnlyDatabase { context.database }
  var profile: SchemaProfile { context.profile }
  var dateUnit: AppleTimestamp.Unit { context.profile.dateUnit }
  var queryPlan: MessageQueryPlan { context.queryPlan }
}

/// Counts and ROWID lists held against the commit counter that produced them.
///
/// `ChatDatabase` is a `Sendable` struct built once at composition, so it has nowhere to keep
/// these; a `Locked` of this is that place, shared by every copy. A token change drops
/// everything rather than expiring entries one at a time: any commit can move any count, and
/// there is no cheap way to know which.
struct TokenCache<Key: Hashable & Sendable>: Sendable {
  private var token: Int?
  private var counts: [Key: Int] = [:]
  private var rowIDLists: [Key: [Int64]] = [:]

  /// Bounded because the key includes the query's arguments, which a client chooses. A
  /// client paging with a moving `after` would otherwise add an entry per request.
  private let capacity = 64

  func value(token: Int, key: Key) -> Int? {
    self.token == token ? counts[key] : nil
  }

  func rowIDs(token: Int, key: Key) -> [Int64]? {
    self.token == token ? rowIDLists[key] : nil
  }

  mutating func store(_ value: [Int64], token: Int, key: Key) {
    reset(to: token)
    if rowIDLists.count >= capacity { rowIDLists.removeAll(keepingCapacity: true) }
    rowIDLists[key] = value
  }

  mutating func store(_ value: Int, token: Int, key: Key) {
    reset(to: token)
    if counts.count >= capacity { counts.removeAll(keepingCapacity: true) }
    counts[key] = value
  }

  /// Drops both maps when `token` is not the one they were taken against.
  private mutating func reset(to token: Int) {
    guard self.token != token else { return }
    self.token = token
    counts.removeAll(keepingCapacity: true)
    rowIDLists.removeAll(keepingCapacity: true)
  }
}
