//  MessageReads
//  Reading messages: a page through `MessageQuery`, one message by GUID, the newest message
//  in each chat, the rows Send Later is holding, and a poll's associated messages.
//
//  A page is built from a `ResolvedMessageQuery`, so the chat and search lookups it needs
//  happen in `ChatDatabase.resolve(_:scopingChat:)`, the same function its total resolves
//  through. A search resolved for the page and not for its total answers a page of matches
//  beside a count that disagrees with it.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

package struct MessageReads: ChatDatabaseReader {

  let context: ChatDatabase

  package init(_ context: ChatDatabase) { self.context = context }

  // MARK: - Messages
  //
  // `MessageQuery` and the predicate it renders into are in `MessageQueryPlan.swift`; the
  // lookups in between are `ResolvedMessageQuery.swift`.

  package func messages(_ query: MessageQuery) async throws -> [IMessageRow] {
    try await messages(await context.resolve(query, scopingChat: .byRowID))
  }

  /// A page of a query whose lookups are done.
  ///
  /// Internal so the parity tests can run one query down both scopings
  /// (`ChatScoping.byClause` is also what a GUID that names no chat row takes).
  func messages(_ query: ResolvedMessageQuery) async throws -> [IMessageRow] {
    if let chats = query.mergedChatRowIDs {
      // No chat to read, so no message, without asking the database for one.
      guard !chats.isEmpty else { return [] }
      if await context.joinDatesCanOrderAChat() {
        return try await mergedMessages(query, chats: chats)
      }
    }
    let columns = profile.select(ChatDatabase.messageColumns, from: .message, alias: "m")
    // Asked once and used twice: for the ordering below, and for a date window, which the
    // predicate then also applies to the join's copy (see `MessageQueryPlan.predicate`).
    let joinDatesUsable =
      queryPlan.joinsOneChat(query) ? await context.joinDatesCanOrderAChat() : false
    let predicate = queryPlan.predicate(
      for: query, joinDates: joinDatesUsable ? .alsoOnTheJoin : .messageDateOnly)

    let sql: SQL = "SELECT \(sql: columns) FROM message m" + predicate

    // Ordering by date, not ROWID: iCloud backfills history out of ROWID order, so the
    // two disagree. This is also why the poller needs its reconcile pass.
    //
    // WHICH copy of the date, though, is the difference between sorting the whole conversation
    // and reading one page of it. `m.date` has no index that also covers the chat, so a
    // chat-scoped query plans as USE TEMP B-TREE FOR ORDER BY: a random seek
    // into the message table for every message in the chat and a full sort, to return a
    // hundred rows. Apple already ships `chat_message_join_idx_message_date_id_chat_id`
    // over the join's own copy of the same instant, and ordering by that makes the sort
    // disappear entirely.
    //
    // Only when the copy is trustworthy, which is asked of the database rather than
    // assumed (see `joinDatesCanOrderAChat()`), and only when the plan joined exactly one
    // chat row: a conversation spread over several rows is scoped by a semi-join with no
    // `cmj` to order by. See `MessageQueryPlan.joinsOneChat`.
    let orderColumn = joinDatesUsable ? "cmj.message_date" : "m.date"
    let direction = query.query.ascending ? "ASC" : "DESC"
    // A ROWID-bounded listing has a second form, `+m.date`, that sorts the window instead
    // of walking the date index; see `MessageQueryPlan.sortsRowIDWindow`. Both are built
    // here and the choice is made inside the read, where `MAX(ROWID)` comes from the same
    // snapshot the rows do.
    let window = orderColumn == "m.date" ? queryPlan.rowIDWindow(query) : nil
    let tail: SQL = " LIMIT \(query.query.limit) OFFSET \(query.query.offset)"
    let walking = sql + " ORDER BY \(sql: orderColumn) \(sql: direction)" + tail
    let sorting = sql + " ORDER BY +m.date \(sql: direction)" + tail
    let unit = dateUnit
    let (offset, limit) = (query.query.offset, query.query.limit)
    return try await database.read { db in
      var statement = walking
      if let window,
        let maximum = try Int64.fetchOne(db, sql: "SELECT MAX(ROWID) FROM message"),
        MessageQueryPlan.sortsRowIDWindow(
          after: window.after, atMost: window.atMost, maximumRowID: maximum,
          offset: offset, limit: limit)
      {
        statement = sorting
      }
      return try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
        .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
    }
  }

  /// A page across several chosen chats; see `MessageQueryPlan.mergedListing(_:chats:columns:)`.
  private func mergedMessages(
    _ query: ResolvedMessageQuery, chats: [Int64]
  ) async throws -> [IMessageRow] {
    let columns = profile.select(ChatDatabase.messageColumns, from: .message, alias: "m")
    let statement = queryPlan.mergedListing(query, chats: chats, columns: columns)
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
        .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
    }
  }

  /// The newest message in each of several chats, in two queries rather than two per chat.
  ///
  /// The per-chat form is the right SQL and the wrong number of round trips. Each lookup is a
  /// covering-index seek, but going through `messages()` once per chat costs statement
  /// preparation, row mapping and an actor hop apiece, which is nearly all of the time.
  ///
  /// A window function is far slower: `ROW_NUMBER() OVER (PARTITION BY chat_id ...)` has to
  /// scan every join row, one per message, where the correlated subquery seeks
  /// straight to each chat's newest row. So the shape stays and only the count changes.
  package func lastMessages(forChatRowIDs rowIDs: [Int64]) async throws -> [Int64: IMessageRow] {
    guard !rowIDs.isEmpty else { return [:] }

    var newestByChat: [Int64: Int64] = [:]
    for chunk in rowIDs.chunked(into: ChatDatabase.hydrationChunk) {
      let sql: SQL = """
        SELECT c.ROWID AS chat_rowid, (
          SELECT cmj.message_id FROM chat_message_join cmj
          WHERE cmj.chat_id = c.ROWID ORDER BY cmj.message_date DESC LIMIT 1
        ) AS message_rowid
        FROM chat c WHERE c.ROWID IN (\(SQL.list(chunk)))
        """
      let pairs = try await database.read { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: sql))
          .mapRows(in: .chatDatabase) { row -> (Int64, Int64)? in
            guard let chat = row.optional("chat_rowid") as Int64?,
              let message = row.optional("message_rowid") as Int64?
            else { return nil }
            return (chat, message)
          }
          .compactMap { $0 }
      }
      for (chat, message) in pairs { newestByChat[chat] = message }
    }

    let rows = try await messages(rowIDs: Array(Set(newestByChat.values)))
    let byRowID = Dictionary(rows.map { ($0.rowID, $0) }, uniquingKeysWith: { first, _ in first })
    return newestByChat.compactMapValues { byRowID[$0] }
  }

  /// Full rows for the given ROWIDs, oldest first, read for a request.
  ///
  /// The same statement `ChangeFeed.messages(rowIDs:)` runs, on the request connection: the
  /// watch connection is the detector's, and a request queued on it delays every tick.
  package func messages(rowIDs: [Int64]) async throws -> [IMessageRow] {
    try await context.hydrate(rowIDs: rowIDs, on: .request)
  }

  /// Whether this Mac's `chat.db` has the Send Later columns at all.
  ///
  /// Exposed so the interface layer can refuse BEFORE building a query that cannot run:
  /// `schedule_type` and `schedule_state` are Sequoia additions and the deployment floor is
  /// Sonoma, where `pendingScheduledMessages` failed with SQLite's "no such column", which
  /// reads as a server fault rather than as a feature this OS does not have.
  package var supportsScheduledMessages: Bool { profile.supportsScheduledMessages }

  /// What `schedule_type` holds for a Send Later message.
  ///
  /// Mirrors `ScheduledSend.type` in `BBPrivateAPIContract`, which this module deliberately
  /// does not depend on: the read path over chat.db has to work with the Private API absent.
  package static let sendLaterScheduleType = 2

  /// `schedule_state` while a message is still due to go out: 1 accepted, 2 scheduled.
  package static let pendingScheduleStates = [1, 2]

  /// Messages Send Later is still holding: `schedule_type` set and `schedule_state` 1
  /// (accepted) or 2 (scheduled). Measured on 26.5.2: a fresh scheduled message reads 1 in
  /// the send's own response and 2 seconds later; a canceled one is deleted outright, and
  /// the states a delivered one moves through were not observed, so they are excluded by
  /// listing the two known-pending values rather than by excluding known-done ones.
  /// Soonest delivery first.
  package func pendingScheduledMessages(
    chatGUID: String? = nil, limit: Int = 500
  ) async throws -> [IMessageRow] {
    let columns = profile.select(ChatDatabase.messageColumns, from: .message, alias: "m")
    // CLAMPED, like every other paged read here. The query below binds `limit` to `LIMIT ?`
    // directly, and SQLite reads a negative LIMIT as no limit at all, so the value had to
    // pass through the same clamp the `MessageQuery` applies rather than around it.
    let query = MessageQuery(chatGUID: chatGUID, limit: limit, offset: 0)
    // `= 2`, not `!= 0`. Apple ships `message_idx_is_scheduled_message`, a PARTIAL index
    // over `(schedule_type, rowid) WHERE schedule_type = 2`, and only an equality test on
    // the leading column reaches it: `!=`, `>` and `IN` all fall back to scanning
    // every message.
    //
    // 2 is the only value Send Later writes -- `ScheduledSend.type` in the Private API
    // contract, and the value Apple's own partial index is keyed on, which is the stronger
    // evidence of the two since Apple would not index a single type if others existed.
    // A future type would stop matching here where `!= 0` would have caught it, so
    // `CountAndScheduleQueryTests` pins the value against that contract constant.
    //
    // Written into the text, not bound: the planner matches a partial index's WHERE against
    // the statement as prepared, and a `?` is not known to equal 2 until it runs.
    let states = Self.pendingScheduleStates.map(String.init).joined(separator: ", ")
    let scheduled = SQL(
      sql: "m.schedule_type = \(Self.sendLaterScheduleType) AND m.schedule_state IN (\(states))")
    let resolved = await context.resolve(query, scopingChat: .byClause)
    let statement: SQL =
      "SELECT \(sql: columns) FROM message m"
      + queryPlan.predicate(for: resolved, joinDates: .messageDateOnly, and: [scheduled])
      + " ORDER BY m.date ASC LIMIT \(query.limit)"
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
        .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
    }
  }

  /// Every message associated with one of `guids`: a poll's updates and votes, oldest
  /// first. Chat-independent: a poll's thread is addressed by GUID alone.
  package func messages(
    associatedWith guids: [String], limit: Int = 2000
  ) async throws -> [IMessageRow] {
    let unique = Array(Set(guids))
    guard !unique.isEmpty, limit > 0 else { return [] }
    let columns = profile.select(ChatDatabase.messageColumns, from: .message, alias: "m")
    let unit = dateUnit
    if unique.count <= ChatDatabase.hydrationChunk {
      let statement: SQL =
        "SELECT \(sql: columns) FROM message m "
        + "WHERE m.associated_message_guid IN (\(SQL.list(unique))) "
        + "ORDER BY m.date ASC LIMIT \(limit)"
      return try await database.read { db in
        try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
          .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
      }
    }
    return try await database.read { db in
      var rows: [IMessageRow] = []
      for chunk in unique.chunked(into: ChatDatabase.hydrationChunk) {
        let statement: SQL =
          "SELECT \(sql: columns) FROM message m "
          + "WHERE m.associated_message_guid IN (\(SQL.list(chunk))) "
          + "ORDER BY m.date ASC LIMIT \(limit)"
        rows.append(
          contentsOf: try Row.fetchAll(db, SQLRequest<Row>(literal: statement))
            .mapRows(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) })
      }
      rows.sort {
        let lhs = $0.date?.rawValue ?? Int64.min
        let rhs = $1.date?.rawValue ?? Int64.min
        return lhs != rhs ? lhs < rhs : $0.rowID < $1.rowID
      }
      return Array(rows.prefix(limit))
    }
  }

  package func message(guid: String) async throws -> IMessageRow? {
    let columns = profile.select(ChatDatabase.messageColumns, from: .message, alias: "m")
    let unit = dateUnit
    return try await database.read { db in
      try Row.fetchOne(
        db, sql: "SELECT \(columns) FROM message m WHERE m.guid = ? LIMIT 1",
        arguments: [guid]
      )?.mapped(in: .chatDatabase) { try IMessageRow($0, dateUnit: unit) }
    }
  }
}
