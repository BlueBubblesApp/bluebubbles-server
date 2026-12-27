//  ChatReads
//  Chats and who is in them: the conversation listing, participants singly and in bulk, the
//  chats of a handle or of a page of messages, a chat found by its participant set, and the
//  addresses this Mac sends from.
//
//  Every chat-GUID match goes through `MessageQueryPlan.chatCondition`, never `c.guid = ?`.
//  macOS 26 rewrote every prefix to `any`, so a literal match on a GUID a client cached
//  finds nothing for a chat that is right there; and an older macOS keeps an address's
//  iMessage and SMS conversations as two rows, so a match that ignored the prefix answered
//  for both. `ChatGUID.matchPlan()` is the rule.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct ChatReads: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  // MARK: - Chats

  package func chats(
    guid: String? = nil,
    archived: ArchivedChats = .included,
    limit: Int = 1000,
    offset: Int = 0,
    order: ChatOrder = .byRowID
  ) async throws -> [ChatRow] {
    let columns = profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c")
    var useJoinDates = false
    if order == .byLastMessage { useJoinDates = await context.joinDatesCanOrderAChat() }
    var sql: SQL = "SELECT \(sql: columns) FROM chat c"
    // A chat with no participants is not a conversation anyone can act on: there is
    // nobody to send to, so it is excluded, matching the reference, whose `getChats`
    // inner-joins participants with the comment "a chat must have participants".
    //
    // EXISTS rather than a join: joining would multiply a group chat's row by its
    // participant count and force a DISTINCT, which is what the reference pays for it.
    var conditions: [SQL] = [SQL(sql: ChatDatabase.hasParticipantsClause)]

    if let guid {
      // Not on the literal string: through `ChatGUID.matchPlan()`.
      //
      // macOS 26 rewrote every `chat.guid` from `iMessage;-;X` / `SMS;-;X` to
      // `any;-;X`, as a migration, so historical rows changed too. A client that
      // cached `iMessage;-;X` would otherwise get an empty result for a chat sitting
      // right there. Before 26 the two spellings are two conversations, and the plan
      // answers only for the one the client named. See ChatGUID.
      conditions.append(MessageQueryPlan.chatCondition(guid))
    }
    if archived == .excluded {
      conditions.append("c.is_archived = 0")
    }
    if !conditions.isEmpty {
      sql += " WHERE " + conditions.joined(separator: " AND ")
    }
    switch order {
    case .byRowID:
      sql += " ORDER BY c.ROWID DESC"
    case .byLastMessage:
      sql += " ORDER BY \(sql: Self.lastMessageDate(fromTheJoin: useJoinDates)) DESC, c.ROWID ASC"
    }
    sql += " LIMIT \(limit) OFFSET \(offset)"

    let statement = sql
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
        .mapRows(in: .chatDatabase) { try ChatRow($0, dateUnit: unit) }
    }
  }

  /// When each chat last moved, as a scalar subquery the chat list orders by: the order a
  /// client wants for a conversation list, and one it cannot produce itself without fetching
  /// every chat and every chat's last message.
  ///
  /// Asked once PER CHAT rather than grouped over the whole join. A grouped subquery walks
  /// every entry of `chat_message_join_idx_message_date_id_chat_id`, one per message, to answer
  /// for every chat at once. Correlated on `chat_id`, which that index leads on, each chat is
  /// one seek to the end of its own slice. `QueryPlanTests` holds the plan to the seek.
  ///
  /// The JOIN's copy of the date rather than the message's: `MAX(m.date)` reaches into
  /// `message` once per message in the chat, where the join already has the date. Guarded by
  /// the same probe as the transcript ordering: a database whose copy is zero or null gets
  /// the message table back. See `joinDatesCanOrderAChat()`.
  ///
  /// A chat with no messages answers NULL and sorts last under DESC, which is where an empty
  /// chat belongs. Ties, those empty chats above all, are broken by `c.ROWID ASC`, which is
  /// the order the grouped form produced, so `offset` pages through them the same way.
  static func lastMessageDate(fromTheJoin: Bool) -> String {
    fromTheJoin
      ? "(SELECT MAX(cmj.message_date) FROM chat_message_join cmj WHERE cmj.chat_id = c.ROWID)"
      : """
      (SELECT MAX(m.date) FROM chat_message_join cmj
       JOIN message m ON m.ROWID = cmj.message_id WHERE cmj.chat_id = c.ROWID)
      """
  }

  package func participants(chatGUID: String) async throws -> [HandleRow] {
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    // Same service-prefix tolerance as `chats(guid:)`; see the note there.
    let sql: SQL = """
      SELECT \(sql: columns) FROM handle h
      JOIN chat_handle_join chj ON chj.handle_id = h.ROWID
      JOIN chat c ON c.ROWID = chj.chat_id
      WHERE \(MessageQueryPlan.chatCondition(chatGUID))
      """
    return try await database.read { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: sql)).mapRows(in: .chatDatabase) {
        try HandleRow($0)
      }
    }
  }

  /// Participants for many chats at once, keyed by `chat.ROWID`.
  ///
  /// The bulk form of `participants(chatGUID:)`, and the difference is not only the round
  /// trips. Keying on **ROWID** rather than GUID skips the three-candidate prefix matching the
  /// per-chat form has to do, because a row the caller already holds carries its own ROWID and
  /// there is nothing to disambiguate: rule 3 is about comparing GUIDs, and this compares none.
  ///
  /// Why it exists: `ChatInterface.project` batched the last-message sender lookup through
  /// `handles(rowIDs:)` and then, three lines below, called `participants(chatGUID:)` once per
  /// row. `POST /chat/query` defaults to a limit of 1000 and sets `withParticipants` true
  /// unconditionally, so one request issued a query for every chat on the page. Every one
  /// serializes through the single `DatabaseQueue` that requests share, so every other
  /// in-flight request queued behind the whole thing. `ChatPageCostTests` counts them.
  package func participants(forChatRowIDs rowIDs: [Int64]) async throws -> [Int64: [HandleRow]] {
    let wanted = Array(Set(rowIDs))
    guard !wanted.isEmpty else { return [:] }
    let columns = profile.select(ChatDatabase.handleColumns, from: .handle, alias: "h")
    var result: [Int64: [HandleRow]] = [:]
    for chunk in wanted.chunked(into: ChatDatabase.hydrationChunk) {
      // `chj.chat_id` is selected alongside the handle columns because one handle can belong
      // to several chats, so the join row is what says which bucket a handle lands in.
      let sql: SQL = """
        SELECT chj.chat_id AS bb_chat_id, \(sql: columns) FROM handle h
        JOIN chat_handle_join chj ON chj.handle_id = h.ROWID
        WHERE chj.chat_id IN (\(SQL.list(chunk)))
        ORDER BY chj.chat_id, h.ROWID
        """
      let pairs = try await database.read { db in
        // `mapRows` rather than `map`: it builds the column index once for the result set
        // instead of resolving every column by name on every row.
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql)).mapRows(in: .chatDatabase) {
          (try $0.required("bb_chat_id") as Int64, try HandleRow($0))
        }
      }
      for (chatID, handle) in pairs { result[chatID, default: []].append(handle) }
    }
    return result
  }

  /// This Mac's own iMessage address, as far as `chat.db` records it.
  ///
  /// Read from `chat.last_addressed_handle`: the handle the user last sent FROM in each
  /// conversation, and reduced to the most common value. That beats the alternatives:
  /// AppleScript's `account` objects expose a `description` that is prefixed and often
  /// `missing value`, and there is no supported API for "who am I" without the helper.
  ///
  /// The mode rather than the newest, because a single message sent from a secondary alias
  /// would otherwise become the answer.
  ///
  /// Nil when the database is empty or the column is unpopulated. Callers must have a path
  /// that asks the user instead: this is a convenience, not a guarantee.
  package func ownAddress() async throws -> String? {
    try await database.read { db in
      try String.fetchOne(
        db,
        sql: """
          SELECT last_addressed_handle FROM chat
          WHERE last_addressed_handle IS NOT NULL AND last_addressed_handle != ''
          GROUP BY last_addressed_handle
          ORDER BY COUNT(*) DESC
          LIMIT 1
          """
      )
    }
  }

  /// The rows of the chats this account has with itself: a one-to-one chat whose address is
  /// one the account sends from.
  ///
  /// Every address the account has sent from is read, not the most common one, because a
  /// person can text themselves at any of them. `account_login` spells one with an `E:` or
  /// `P:` in front. The table holds one row per conversation, so a scan of it is cheap.
  package func chatRowIDsWithSelf() async throws -> Set<Int64> {
    try await database.read { db in
      try Set(
        Int64.fetchAll(
          db,
          sql: """
            WITH own(address) AS (
              SELECT lower(last_addressed_handle) FROM chat
              WHERE last_addressed_handle IS NOT NULL AND last_addressed_handle != ''
              UNION
              SELECT lower(substr(account_login, 3)) FROM chat
              WHERE (account_login LIKE 'E:%' OR account_login LIKE 'P:%')
                AND length(account_login) > 2
            )
            SELECT ROWID FROM chat
            WHERE style = \(ChatRow.directStyle)
              AND lower(chat_identifier) IN (SELECT address FROM own)
            """))
    }
  }

  /// Every chat whose participant set is exactly `addresses`.
  ///
  /// Serves both creation paths, which is why it is not called `groupChats`: a one-to-one
  /// chat is the single-address case, and the direct path needs the same lookup.
  ///
  /// This is how the Shortcuts group-creation path learns the GUID of the chat it just
  /// caused: the Shortcuts send action returns NOTHING, so the conversation has to be found
  /// afterwards by the only thing the caller knows about it: who is in it.
  ///
  /// Matching is on the SET, not on an ordered list and not on a subset. Both matter:
  /// Messages does not preserve the order addresses were given in, and a subset match would
  /// happily return a four-person chat when a three-person one was asked for.
  ///
  /// `normalize` is supplied by the caller rather than done here, because the authority on
  /// what makes two addresses the same is `AddressFormatter`, which lives above this layer
  /// and knows about phone-number regions. Handles are stored in whatever form Messages
  /// wrote them, so comparing raw strings misses `+15551234567` against `(555) 123-4567`.
  ///
  /// The SQL narrows by participant COUNT rather than by address. That is deliberate: an
  /// address filter would have to match the stored spelling to be useful, which is the
  /// exact thing `normalize` exists because we cannot do. A count is exact, needs no
  /// formatting agreement, and cuts the candidate set to a handful.
  ///
  /// A handful of GROUPS; for one address it is every one-to-one chat on the Mac. So the
  /// candidates' participants come back in ONE bulk read keyed by ROWID, never one read per
  /// candidate: the caller polls this every 500 ms for up to 30 seconds, every read
  /// serializes through the single `DatabaseQueue` requests share, and a read per chat held
  /// every other request behind it for the whole wait. Keying on ROWID also
  /// keeps each candidate's members its own: a per-GUID lookup matches prefix twins
  /// (rule 3), so two rows of one conversation would each report the other's members too.
  ///
  /// Newest first, so a caller that finds several takes the one most recently created.
  package func chats(
    matchingParticipants addresses: [String],
    normalize: (String) -> String
  ) async throws -> [ChatRow] {
    let wanted = Set(addresses.map(normalize))
    guard !wanted.isEmpty else { return [] }

    let columns = profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c")
    let sql = """
      SELECT \(columns) FROM chat c
      JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
      GROUP BY c.ROWID
      HAVING COUNT(DISTINCT chj.handle_id) = ?
      ORDER BY c.ROWID DESC
      """
    let unit = dateUnit
    let candidates = try await database.read { db in
      try Row.fetchAll(db, sql: sql, arguments: [wanted.count]).mapRows(in: .chatDatabase) {
        try ChatRow($0, dateUnit: unit)
      }
    }

    let members = try await participants(forChatRowIDs: candidates.map(\.rowID))
    return candidates.filter { chat in
      Set((members[chat.rowID] ?? []).map { normalize($0.id) }) == wanted
    }
  }

  /// Every chat a handle participates in.
  package func chats(forHandleRowID rowID: Int64) async throws -> [ChatRow] {
    try await chats(forHandleRowIDs: [rowID])[rowID] ?? []
  }

  /// Every chat each handle in `rowIDs` participates in, keyed by handle ROWID.
  ///
  /// Batched in chunks under SQLite's variable limit so `HandleInterface.query(with: chats)`
  /// runs a handful of queries instead of one per handle.
  package func chats(forHandleRowIDs rowIDs: [Int64]) async throws -> [Int64: [ChatRow]] {
    let unique = Array(Set(rowIDs))
    guard !unique.isEmpty else { return [:] }
    let columns = profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c")
    let unit = dateUnit
    let chunkSize = 500
    return try await database.read { db in
      var grouped: [Int64: [ChatRow]] = [:]
      for start in stride(from: 0, to: unique.count, by: chunkSize) {
        let batch = Array(unique[start..<min(start + chunkSize, unique.count)])
        let statement: SQL = """
          SELECT chj.handle_id AS bb_handle_id, \(sql: columns) FROM chat c
          JOIN chat_handle_join chj ON chj.chat_id = c.ROWID
          WHERE chj.handle_id IN (\(SQL.list(batch)))
          ORDER BY c.ROWID DESC
          """
        let pairs: [(handleID: Int64, chat: ChatRow)] = try Row.fetchAll(
          db, SQLRequest<Row>(literal: statement)
        ).mapRows(in: .chatDatabase) { row in
          (try row.required("bb_handle_id"), try ChatRow(row, dateUnit: unit))
        }
        for pair in pairs {
          grouped[pair.handleID, default: []].append(pair.chat)
        }
      }
      return grouped
    }
  }

  /// Chats a message belongs to. Many-to-many: a message can be in several.
  package func chats(forMessageGUID guid: String) async throws -> [ChatRow] {
    let columns = profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c")
    let sql = """
      SELECT \(columns) FROM chat c
      JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
      JOIN message m ON m.ROWID = cmj.message_id
      WHERE m.guid = ?
      """
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchAll(db, sql: sql, arguments: [guid]).mapRows(in: .chatDatabase) {
        try ChatRow($0, dateUnit: unit)
      }
    }
  }

  /// The chats with these ROWIDs.
  ///
  /// For a message whose row is gone, and its `chat_message_join` rows with it: whoever saw it
  /// before kept the ROWIDs, and the chats are read here as they stand now.
  package func chats(rowIDs: [Int64]) async throws -> [ChatRow] {
    let unique = Array(Set(rowIDs)).sorted()
    guard !unique.isEmpty else { return [] }
    let columns = profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c")
    let unit = dateUnit
    return try await database.read { db in
      var rows: [ChatRow] = []
      for chunk in unique.chunked(into: ChatDatabase.hydrationChunk) {
        let sql: SQL =
          "SELECT \(sql: columns) FROM chat c WHERE c.ROWID IN (\(SQL.list(chunk))) ORDER BY c.ROWID"
        rows.append(
          contentsOf: try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
            .mapRows(in: .chatDatabase) {
              try ChatRow($0, dateUnit: unit)
            })
      }
      return rows
    }
  }

  /// One chat by GUID, matched by `ChatGUID.matchPlan()`.
  package func chat(guid: String) async throws -> ChatRow? {
    try await chats(guid: guid, limit: 1).first
  }

  /// The ROWID of the chat each GUID names, keyed by the GUID as given: the row `chat(guid:)`
  /// answers for it. A GUID that names no chat has no entry.
  ///
  /// One statement for a whole list, because a caller holding a list of chats asks this on
  /// every request, and a query per chat queues that many behind the one reader.
  package func rowIDs(ofChats guids: [String]) async throws -> [String: Int64] {
    let unique = Array(Set(guids))
    var found: [String: Int64] = [:]
    // In parts, because SQLite takes at most 500 terms in a compound SELECT.
    for start in stride(from: 0, to: unique.count, by: Self.chatsPerStatement) {
      let part = unique[start..<min(start + Self.chatsPerStatement, unique.count)]
      let terms = part.map { guid -> SQL in
        """
        SELECT \(guid) AS named, max(c.ROWID) AS row_id FROM chat c \
        WHERE \(sql: ChatDatabase.hasParticipantsClause) AND \(MessageQueryPlan.chatCondition(guid))
        """
      }
      let statement: SQL = terms.joined(separator: " UNION ALL ")
      let rows: [(guid: String, rowID: Int64?)] = try await database.read { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: statement)).mapRows(in: .chatDatabase) {
          (try $0.required("named"), $0.optional("row_id"))
        }
      }
      for row in rows { found[row.guid] = row.rowID }
    }
    return found
  }

  private static let chatsPerStatement = 200

  /// The Apple ID this Mac sends iMessages from, or nil.
  ///
  /// Read from the newest iMessage chat's `account_login` rather than from any account API,
  /// because it is the only place the value is available without private frameworks. (The
  /// reference reads it the same way, for the same lack of an alternative: the agreement is
  /// a consequence, not the argument.) `account_login` is stored as `E:user@example.com` or
  /// `P:+12025550143`, so the part after the last colon is the address.
  ///
  /// Nil on a database with no iMessage chats: a brand-new Mac, or one that only uses SMS,
  /// which is a normal state and not a failure to report.
  package func iMessageAccount() async throws -> String? {
    try await database.read { db in
      let sql =
        "SELECT account_login FROM chat "
        + "WHERE service_name = \'iMessage\' AND account_login IS NOT NULL "
        + "ORDER BY ROWID DESC LIMIT 1"
      guard let login = try String.fetchOne(db, sql: sql),
        let address = login.split(separator: ":").last,
        !address.isEmpty
      else { return nil }
      return String(address)
    }
  }

  /// Chats by message GUID. Many-to-many: a message can be in several.
  ///
  /// Ordered by `c.ROWID` so a message's chats come back in a defined order. The per-message
  /// query it replaces declared none and got this one from its plan, which was checked
  /// against the real database rather than assumed.
  package func chats(forMessageGUIDs guids: [String]) async throws -> [String: [ChatRow]] {
    let unit = dateUnit
    return try await context.grouped(
      guids: guids,
      columns: profile.select(ChatDatabase.chatColumns, from: .chat, alias: "c"),
      from: """
        FROM chat c
        JOIN chat_message_join cmj ON cmj.chat_id = c.ROWID
        JOIN message m ON m.ROWID = cmj.message_id
        """,
      orderBy: "c.ROWID"
    ) { try ChatRow($0, dateUnit: unit) }
  }

  // MARK: - Unanswered

  /// The GUID of the last message of each unanswered conversation, newest first.
  ///
  /// - **The last message is one somebody wrote**: not a reaction, a poll vote or a change to
  ///   the group, and not one of this account's that failed, which answered nobody.
  /// - **A reaction or a vote from the other side is an answer.** A thumbs-up is how many
  ///   conversations end.
  /// - **A sender nobody can reply to is left out**: a short code, a business, and a name in
  ///   place of a number. Their codes and offers would otherwise be the whole list.
  ///
  /// One seek per chat into `chat_message_join`, as `lastMessageDate(fromTheJoin:)` does.
  package func unanswered(_ query: UnansweredQuery) async throws -> [String] {
    if let chats = query.chats, chats.isEmpty { return [] }
    let joined = await context.joinDatesCanOrderAChat()
    let since = AppleTimestamp.from(query.since, unit: dateUnit).rawValue
    let before = AppleTimestamp.from(query.before, unit: dateUnit).rawValue
    func date(_ join: String, _ message: String) -> SQL {
      SQL(sql: joined ? "\(join).message_date" : "\(message).date")
    }

    var conditions: [SQL] = [
      SQL(sql: ChatDatabase.hasParticipantsClause),
      "last.date >= \(since)",
      "last.is_from_me = \(query.waitingOn == .me ? 0 : 1)",
      """
      NOT EXISTS (
        SELECT 1 FROM chat_message_join cmjA JOIN message a ON a.ROWID = cmjA.message_id
        WHERE cmjA.chat_id = c.ROWID AND \(date("cmjA", "a")) >= last.date
          AND \(date("cmjA", "a")) <= \(before) AND a.is_from_me <> last.is_from_me
          AND (a.associated_message_type BETWEEN 2000 AND 2999
            OR a.associated_message_type = 4000)
      )
      """,
    ]
    if let chats = query.chats {
      let named = chats.map { MessageQueryPlan.chatCondition($0) }.joined(separator: " OR ")
      conditions.append("(\(named))")
    } else {
      conditions.append("c.is_archived = 0")
    }
    if !query.excluding.isEmpty {
      conditions.append("c.ROWID NOT IN (\(SQL.list(query.excluding.sorted())))")
    }
    let answerable: SQL = """
      (c.style = \(ChatRow.directStyle) AND c.chat_identifier NOT LIKE 'urn:%'
       AND (c.chat_identifier LIKE '+%' OR c.chat_identifier LIKE '%@%'
         OR (LENGTH(c.chat_identifier) > 6 AND c.chat_identifier NOT GLOB '*[^0-9]*')))
      """
    conditions.append(
      query.includeGroups ? "(c.style <> \(ChatRow.directStyle) OR \(answerable))" : answerable)

    let sql: SQL = """
      SELECT last.guid FROM chat c
      JOIN message last ON last.ROWID = (
        SELECT m.ROWID FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
        WHERE cmj.chat_id = c.ROWID AND \(date("cmj", "m")) <= \(before)
          AND m.item_type = 0
          AND (m.associated_message_guid IS NULL OR m.associated_message_guid = '')
          AND NOT (m.is_from_me = 1 AND m.error <> 0)
        ORDER BY \(date("cmj", "m")) DESC, cmj.message_id DESC LIMIT 1
      )
      WHERE \(conditions.joined(separator: " AND "))
      ORDER BY last.date DESC, last.ROWID DESC LIMIT \(query.limit) OFFSET \(query.offset)
      """
    return try await database.read { db in
      try String.fetchAll(db, SQLRequest<String>(literal: sql))
    }
  }
}
