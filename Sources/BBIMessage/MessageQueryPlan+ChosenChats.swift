//  MessageQueryPlan+ChosenChats
//  The listing for a query confined to several chats: read those chats, newest first, instead
//  of reading every message and testing which chat it is in.
//
//  `MessageFilter.inChats` as a filter is an `EXISTS` per row, so SQLite walks
//  `message_idx_date` through every conversation on the Mac until the page fills. A search
//  for a word the chosen chats rarely say never fills it, and reads the whole history to
//  answer for a few quiet chats. Here each chat is one slice of
//  `chat_message_join_idx_message_date_id_chat_id`, already in date order, and SQLite merges
//  the slices as it reads: nothing outside the chosen chats is touched, nothing is sorted,
//  and it still stops when the page is full.
//
//  Two shapes that look equivalent are not:
//
//  - **`chat_id IN (…)` in one SELECT** has no index that is in date order across chats, so
//    it reads and sorts every message in all of them to return one page. In busy chats that
//    is far worse than the walk it replaces.
//  - **The query's conditions inside each slice** make every slice find its first match before
//    the merge can give out any row, so one busy chat with no match is read to its beginning
//    even when another chat fills the page at once. The conditions go on top, once.
//
//  So the rows it tests are always a subset of the ones the walk would have tested. Merging
//  costs more per row than walking, though, so it is used only while the chats hold a small
//  enough share of the history for reading fewer rows to win; see `mergeableMessages(of:)`.

import BBCore
import BBIMessageModel
import Foundation
import GRDB

extension MessageQueryPlan {

  /// The most chats one statement merges; a longer list keeps the filter.
  ///
  /// Every row that comes out is compared against the other slices, so the merge costs more
  /// per row as chats are added while the walk does not. Well inside SQLite's own limit of 500
  /// terms in a compound SELECT.
  static let maximumMergedChats = 32

  /// How many of `total` messages the chats may hold and still be merged: a third.
  ///
  /// A search that matches nothing reads every row its plan can reach, and a merged row costs
  /// about twice a walked one. So the two break even with the chats holding about half of the
  /// history, whatever the number of chats, and past that the merge is the slower one. A third
  /// keeps clear of the line.
  static func mergeableMessages(of total: Int64) -> Int64 { total / 3 }

  /// The chats to look up for a merge: the GUIDs of the query's one `inChats` filter, or nil
  /// when the query should keep it as a filter.
  static func chatsToMerge(_ query: MessageQuery) -> [String]? {
    // A ROWID window has a better plan of its own; see `sortsRowIDWindow`.
    guard query.chatGUID == nil, query.minRowID == nil, query.maxRowID == nil,
      query.filters.allSatisfy(keepsTheDateWalk)
    else { return nil }
    let lists = query.filters.compactMap { filter -> [String]? in
      guard case .inChats(let guids) = filter else { return nil }
      return guids
    }
    guard lists.count == 1, lists[0].count <= maximumMergedChats else { return nil }
    return lists[0]
  }

  /// Whether a listing with this filter walks the date index, which is the only plan a merge
  /// improves on.
  ///
  /// The others name rows Apple has an index for (a sender, unread messages, attachments), and
  /// the planner seeks it. A merge would give that up and read whole chats to find them.
  private static func keepsTheDateWalk(_ filter: MessageFilter) -> Bool {
    switch filter {
    case .isFromMe, .textLike, .textContains, .notAssociated, .chatGUID, .inChats,
      .carries(.link):
      true
    case .rowIDGreaterThan, .rowIDAtMost, .guidIn, .handleAddress, .unreadIncoming, .sentBy,
      .carries:
      false
    }
  }

  /// The page of a query whose chats are merged, through its LIMIT.
  ///
  /// Only when `joinDatesCanOrderAChat` says the join's dates can be trusted: they are what
  /// orders it.
  ///
  /// `UNION` and not `UNION ALL`, so a message in two of the chats is listed once. The ROWID in
  /// the ordering is what lets SQLite drop the repeat as it merges, and it breaks a tie the way
  /// the date walk does.
  ///
  /// `LIMIT -1`, which limits nothing, is load-bearing: SQLite discards the ORDER BY of a
  /// subquery it joins to another table unless the subquery has a LIMIT. `CROSS JOIN` holds the
  /// merge on the outside. The outer SELECT has no ORDER BY because one would sort every row
  /// before the first; `ChosenChatsPlanTests` holds the order and the plan.
  func mergedListing(_ resolved: Query, chats: [Int64], columns: String) -> SQL {
    let query = resolved.query
    let direction = SQL(sql: query.ascending ? "ASC" : "DESC")
    // Not `??`, which GRDB overloads on `SQL` to render an `IFNULL`.
    var window: SQL = ""
    if let bounds = joinDateWindow(resolved) { window = " AND \(bounds)" }
    let slices = chats.map { chat -> SQL in
      """
      SELECT cmj.message_date AS sent, cmj.message_id AS id FROM chat_message_join cmj \
      WHERE cmj.chat_id = \(chat)\(window)
      """
    }
    let rest = resolved.filters.filter { filter in
      if case .inChats = filter { return false }
      return true
    }
    let conditions = conditions(for: resolved, joinDates: .messageDateOnly, filters: rest)
    let condition: SQL =
      conditions.isEmpty ? "" : "\n WHERE " + conditions.joined(separator: " AND ")
    return """
      SELECT \(sql: columns) FROM (
        \(slices.joined(separator: " UNION "))
        ORDER BY sent \(direction), id \(direction) LIMIT -1
      ) chosen
      CROSS JOIN message m ON m.ROWID = chosen.id\(condition)
      LIMIT \(query.limit) OFFSET \(query.offset)
      """
  }
}

extension ChatDatabase {

  /// The chat rows a merge reads, or nil to keep the filter; see
  /// `MessageQueryPlan.chatsToMerge(_:)`. Empty when the GUIDs name no chat.
  ///
  /// Asked with the clause the filter renders, so the two name the same rows. A lookup that
  /// fails keeps the filter, whose own read then reports what is wrong with the database.
  func mergedChatRowIDs(for query: MessageQuery) async -> [Int64]? {
    guard let guids = MessageQueryPlan.chatsToMerge(query) else { return nil }
    guard !guids.isEmpty else { return [] }
    let named = guids.map { MessageQueryPlan.chatCondition($0) }.joined(separator: " OR ")
    let sql: SQL = "SELECT c.ROWID FROM chat c WHERE \(named) ORDER BY c.ROWID"
    let rows = try? await database.read { db in
      try Int64.fetchAll(db, SQLRequest<Int64>(literal: sql))
    }
    // Counted again: on a release that keeps a row per service, one GUID can name several.
    guard let rows, rows.count <= MessageQueryPlan.maximumMergedChats else { return nil }
    guard !rows.isEmpty else { return [] }
    return await holdAMergeableShare(rows) ? rows : nil
  }

  /// Whether the chats hold few enough of the messages to be worth merging; see
  /// `MessageQueryPlan.mergeableMessages(of:)`.
  ///
  /// The count stops one past the answer, so it never reads more of the join index than that.
  /// Remembered for an hour, whatever arrives meanwhile: a share moves slowly, and an
  /// out-of-date one costs time and not rows. A count that fails says no and is not remembered.
  private func holdAMergeableShare(_ chats: [Int64]) async -> Bool {
    if let known = mergeableChats.withLock({ $0[chats] }) { return known }
    let answer = try? await database.read { db -> Bool in
      // The span of the ROWIDs for a count of the messages, which would read an index end to
      // end. From the lowest and not from zero: a Mac that deletes old messages starts high.
      // Two subqueries, because one SELECT of both aggregates reads the whole table.
      let total =
        try Int64.fetchOne(
          db,
          sql: """
            SELECT (SELECT MAX(ROWID) FROM message) - (SELECT MIN(ROWID) FROM message) + 1
            """) ?? 0
      let most = MessageQueryPlan.mergeableMessages(of: total)
      let held: SQL = """
        SELECT COUNT(*) FROM (
          SELECT 1 FROM chat_message_join WHERE chat_id IN (\(SQL.list(chats))) LIMIT \(most + 1)
        )
        """
      return try Int64.fetchOne(db, SQLRequest<Int64>(literal: held)) ?? 0 <= most
    }
    guard let answer else { return false }
    mergeableChats.withLock { $0[chats] = answer }
    return answer
  }
}
