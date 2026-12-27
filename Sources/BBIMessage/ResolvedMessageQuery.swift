//  ResolvedMessageQuery
//  A `MessageQuery` with what it names looked up, and the one function that looks it up.
//
//  Two of a query's conditions change the SHAPE of its SQL rather than its arguments, and
//  each needs a read before the statement can be built: which chat rows its GUID names, and
//  which ROWIDs the search index adds to each text filter. A query rendered before either was
//  filled in still compiles and still answers, with the wrong total: a count that skips the
//  index reports a page of matches beside a total of the column matches alone. So
//  `MessageQueryPlan` takes this type and nothing else, its memberwise initializer is
//  private to this file, and `ChatDatabase.resolve(_:scopingChat:)` is the only way to get
//  one. A reader that forgets a step does not compile.
//
//  See `docs/agents/database.md`.

import BBCore
import BBIMessageModel
import CryptoKit
import Foundation

/// How a query's `chatGUID` reaches the SQL. Stated by every caller of
/// `ChatDatabase.resolve(_:scopingChat:)`, because the two render different statements.
enum ChatScoping: Sendable {
  /// Look up the chat rows the GUID names and scope by them. One row joins
  /// `chat_message_join` and lets the listing order by its date index; see
  /// `MessageQueryPlan.joinsOneChat(_:)`. The listing's choice.
  case byRowID
  /// Match the GUID inside the statement with `MessageQueryPlan.chatCondition(_:alias:)`.
  /// The count's choice: it counts `DISTINCT m.ROWID`, which is right however many rows the
  /// GUID names, and its fast form matches the join with the same clause. Also the Send Later
  /// listing's, whose rows are found through Apple's partial index on `schedule_type` rather
  /// than through the chat.
  case byClause
}

/// A `MessageQuery` whose lookups are done: the only input `MessageQueryPlan` renders.
struct ResolvedMessageQuery: Sendable, Hashable {

  /// What the caller asked, unchanged. Its `filters` still hold every text filter the index
  /// widened, which is what lets `countsFromTheJoin` be asked of it: a widened search is
  /// still a condition, so it never reads as "every message in the chat".
  let query: MessageQuery

  /// The conversation the query is scoped to: `query.chatGUID`, or the GUID of a lone
  /// `MessageFilter.chatGUID` on a query that names none. Nil for no conversation.
  ///
  /// **The filter is lifted into the scope because the two are the same set and only one of them
  /// is fast.** As a filter it renders an `EXISTS` per row, so the listing walks
  /// `message_idx_date` testing every message for membership until the page fills: at once for a
  /// busy chat, the whole index for a quiet one. Scoped, it is the walk the `chatGuid` parameter
  /// takes, down one chat's slice of `chat_message_join_idx_message_date_id_chat_id`, stopped at
  /// the limit.
  ///
  /// Lifted only when it is the one chat condition: beside the parameter, or beside a second
  /// chat filter, it stays a filter, ANDed as the client wrote it.
  ///
  /// **The total does not move.** A count decides whether it may answer from the join alone
  /// by asking `query`, as the caller stated it, where the filter is still a filter, so a
  /// lifted filter is always counted from `message`: the messages that exist and are in the
  /// chat, the same set the `EXISTS` counted. Only the join-only count could differ, on a
  /// join row whose message is gone, and it is never taken here. `ChatFilterScopingTests`
  /// holds the rows and the totals to the filter's own statement.
  let chatGUID: String?

  /// The chat rows `chatGUID` names, or nil to match the GUID by its clause: asked for
  /// with `.byClause`, or a GUID that names no row.
  let chatRowIDs: [Int64]?

  /// The chat rows of a lone `MessageFilter.inChats`, for a listing that reads those chats and
  /// merges them (`MessageQueryPlan.mergedListing(_:chats:columns:)`), or nil to test each
  /// message for the filter. Empty when its GUIDs name no chat.
  ///
  /// The filter stays in `filters` as well: a listing whose join dates cannot be trusted, and
  /// every count, still renders it.
  let mergedChatRowIDs: [Int64]?

  /// The text filters (`.textLike`, `.textContains`) the search index could widen: each
  /// one, with the ROWIDs the index matched for it.
  ///
  /// **Each entry carries its term as well as its row ids because the condition is a
  /// UNION**: `m.ROWID IN (…) OR m.text LIKE ?`. The index and the column are two
  /// different questions and NEITHER answer contains the other —
  ///
  ///   - the index reaches messages whose `text` column is empty, which is the whole
  ///     point of it and is everything sent since macOS 26;
  ///   - `LIKE` reaches a fragment in the middle of a word, and a word inside a Chinese
  ///     or Japanese sentence, neither of which a token index can express.
  ///
  /// Replacing the filter instead of widening it takes results away. `%omorrow%` finds
  /// nothing, and `%morrow%` finds only a message holding a word that starts that way, which
  /// looks like a working answer while every "tomorrow" is missing.
  ///
  /// The union costs the scan `LIKE` always cost and buys back every one of those rows, so the
  /// feature is purely additive: it cannot return less than the server would without an index.
  /// That is the property to keep.
  ///
  /// **An ARRAY, because the union composes under `AND` and needs no set arithmetic.**
  /// Every entry becomes its own bracketed `OR` and the `AND` already between filters
  /// does the combining, so two text conditions are two independent widenings rather
  /// than an intersection anybody has to compute.
  let searches: [Search]

  /// `query.filters` less the ones in `searches` and a chat filter lifted into `chatGUID`, in
  /// the caller's order: the conditions the plan renders as written.
  let filters: [MessageFilter]

  /// See `searches`.
  struct Search: Sendable, Hashable {
    /// The text filter this widens, for the `LIKE` half: exactly what the caller asked,
    /// a client's wildcards included and a literal's escaped.
    let condition: MessageQuery.TextCondition
    /// What the index matched. Never empty: `resolve` leaves a filter alone rather than
    /// widening it, since an empty set adds nothing to the union.
    let rowIDs: [Int64]
  }

  /// Private, so the lookups cannot be skipped: see the file header.
  fileprivate init(
    _ query: MessageQuery, chatGUID: String?, chatRowIDs: [Int64]?, mergedChatRowIDs: [Int64]?,
    searches: [Search], filters: [MessageFilter]
  ) {
    self.query = query
    self.chatGUID = chatGUID
    self.chatRowIDs = chatRowIDs
    self.mergedChatRowIDs = mergedChatRowIDs
    self.searches = searches
    self.filters = filters
  }

  /// How many text conditions in one query the index will answer.
  ///
  /// A bound on the STATEMENT, not on what the route accepts. Each answered term splices up
  /// to `SearchIndexStore.defaultMatchLimit` literal row ids into the SQL — around 70 KB of
  /// text — so an authenticated client sending a hundred `message.text` conditions would
  /// otherwise have this build a seven-megabyte statement and run a hundred index reads for
  /// it. Four keeps the worst case in the hundreds of kilobytes.
  ///
  /// Conditions past the fourth are not refused and not narrowed: they keep the plain
  /// `m.text LIKE ?` they would have had with no index at all, which is the invariant this
  /// whole path is built on. No client is known to send even two; the number is headroom,
  /// not a modeled limit.
  static let maximumIndexedTextTerms = 4
}

extension ChatDatabase {

  /// Looks up what `query` names: the one way to build what `MessageQueryPlan` renders.
  ///
  /// **The listing and every count resolve here, and that is the point.** They share only
  /// `MessageQueryPlan`, so a search widened for one and not the other returned a page of
  /// matches beside a total that disagreed with it, the class of bug that made the
  /// incremental sync page everything.
  ///
  /// The chat lookups run for `.byRowID` alone; see `ChatScoping`. One indexed lookup, cached
  /// for a single chat; see `chatRowIDs(for:)` and `mergedChatRowIDs(for:)`.
  ///
  /// **The search widens, never replaces.** Each result is `index matches OR the column
  /// matches`, so this can only ever ADD rows. A filter is left exactly as it was when there
  /// is no index, when the backfill has not finished, when the read fails, when its term is
  /// one a token index cannot express, and when the index matched nothing for it — five ways
  /// of saying "the index has nothing to add here". Each filter is decided on its own, so one
  /// unanswerable term does not stop another from being widened.
  func resolve(_ query: MessageQuery, scopingChat scoping: ChatScoping) async
    -> ResolvedMessageQuery
  {
    let (chatGUID, unscoped) = Self.liftingChatFilter(query)
    var chatRowIDs: [Int64]?
    if scoping == .byRowID, let chatGUID {
      chatRowIDs = await self.chatRowIDs(for: chatGUID)
    }
    let mergedChatRowIDs = scoping == .byRowID ? await self.mergedChatRowIDs(for: query) : nil
    let (searches, filters) = await widenedSearches(query, filters: unscoped)
    return ResolvedMessageQuery(
      query, chatGUID: chatGUID, chatRowIDs: chatRowIDs, mergedChatRowIDs: mergedChatRowIDs,
      searches: searches, filters: filters)
  }

  /// The conversation `query` is scoped to, and its filters less one lifted into it. See
  /// `ResolvedMessageQuery.chatGUID`.
  static func liftingChatFilter(
    _ query: MessageQuery
  ) -> (chatGUID: String?, filters: [MessageFilter]) {
    guard query.chatGUID == nil else { return (query.chatGUID, query.filters) }
    let chats = query.filters.compactMap { filter -> String? in
      guard case .chatGUID(let guid) = filter else { return nil }
      return guid
    }
    guard chats.count == 1 else { return (nil, query.filters) }
    let rest = query.filters.filter { filter in
      if case .chatGUID = filter { return false }
      return true
    }
    return (chats[0], rest)
  }

  /// The search half of `resolve`: the filters the index widened, and the rest in order.
  private func widenedSearches(
    _ query: MessageQuery, filters: [MessageFilter]
  ) async -> (searches: [ResolvedMessageQuery.Search], filters: [MessageFilter]) {
    guard let searchIndex,
      filters.contains(where: { MessageQuery.TextCondition($0) != nil })
    else { return ([], filters) }

    var remaining: [MessageFilter] = []
    var widened: [ResolvedMessageQuery.Search] = []

    for filter in filters {
      guard let condition = MessageQuery.TextCondition(filter) else {
        remaining.append(filter)
        continue
      }
      // Past the ceiling the index stops answering and the condition goes down the path it
      // always had. Never an error and never a narrowing: see `maximumIndexedTextTerms`.
      guard widened.count < ResolvedMessageQuery.maximumIndexedTextTerms,
        let candidates = await searchIndex.matchingRowIDs(
          for: condition.indexTerm, byDate: query.ascending ? .ascending : .descending)
      else {
        remaining.append(filter)
        continue
      }
      // An anchored term (`hello%`, `hello`) asks where the words sit, which a token index
      // cannot answer, so its matches are re-checked against the text before they join the
      // union. Without this the union was BROADER than `LIKE`: "starts with hello" found
      // every message containing the word. A literal that is more than one token (`50%`,
      // `see you`) is re-checked for the same reason. See `MessageSearchTerm.Anchoring`.
      var rowIDs = candidates
      if let anchoring = condition.anchoring, !rowIDs.isEmpty {
        rowIDs = await admitted(rowIDs, by: anchoring)
      }
      // Nothing to add to the union, so nothing to change. The filter stays where it is
      // and answers on its own, exactly as it would with no index.
      guard !rowIDs.isEmpty else {
        remaining.append(filter)
        continue
      }
      // Removed from the plain filters and rendered by the plan as one half of
      // `m.ROWID IN (…) OR m.text LIKE ?`. Removing one WITHOUT putting it back is the
      // mistake to avoid: the two answers overlap but neither contains the other.
      widened.append(.init(condition: condition, rowIDs: rowIDs))
    }
    return widened.isEmpty ? ([], filters) : (widened, remaining)
  }

  /// The candidates whose text an anchored `LIKE` term really matches, in the index's order.
  ///
  /// Read through `searchableText(rowIDs:)`, which is the rule the index was built with and
  /// the wire `text` uses, so the re-check asks the same text the index answered for. A read
  /// that fails admits nothing: the filter then answers through `LIKE` alone, which is the
  /// behavior without the index, and narrower is the safe direction for a search.
  private func admitted(
    _ candidates: [Int64], by anchoring: MessageSearchTerm.Anchoring
  ) async -> [Int64] {
    do {
      let texts = try await searchFeed.searchableText(rowIDs: candidates)
      let matching = Set(texts.filter { anchoring.admits($0.text) }.map(\.rowID))
      return candidates.filter(matching.contains)
    } catch {
      logger.warning(
        "Search candidates could not be re-read; the term will match through LIKE alone",
        metadata: [
          "candidates": .stringConvertible(candidates.count),
          "error": .string(String(describing: error)),
        ])
      return []
    }
  }
}

/// What a message count is cached under: everything its statement is rendered from.
///
/// The resolved query, so what the lookups found is part of the key as well as what the
/// caller asked: the search index answers from a store of its own, which can move without a
/// commit to chat.db, so two counts of the same query under one change token can render two
/// different statements. A key on the query alone would serve the first total for both.
///
/// The paging fields are cleared because no count reads them: a client paging with a moving
/// `offset` asks for the same total on every page, and keying on it would miss every time.
/// `ascending` only reaches a count through which ROWIDs the index returned, and those are in
/// the key. The form is part of the key because the parity test asks the same query both
/// ways and must get each answer from its own statement.
struct CountKey: Hashable, Sendable {
  private let query: MessageQuery
  private let chatRowIDs: [Int64]?
  private let searches: [SearchDigest]
  private let filters: [MessageFilter]
  private let countsTheJoin: Bool

  /// A widened search, by its condition and a digest of the ROWIDs it added.
  ///
  /// A digest rather than the list: one answer is up to `SearchIndexStore.defaultMatchLimit`
  /// ROWIDs, and the cache holds sixty-four keys. Sorted first, because the count depends on
  /// the set and not on the order the index returned it in.
  private struct SearchDigest: Hashable, Sendable {
    let condition: MessageQuery.TextCondition
    let count: Int
    let digest: Data

    init(_ search: ResolvedMessageQuery.Search) {
      condition = search.condition
      count = search.rowIDs.count
      var hash = SHA256()
      for rowID in search.rowIDs.sorted() {
        withUnsafeBytes(of: rowID.littleEndian) { hash.update(bufferPointer: $0) }
      }
      digest = Data(hash.finalize())
    }
  }

  init(_ resolved: ResolvedMessageQuery, countsTheJoin: Bool) {
    var counted = resolved.query
    counted.limit = 1
    counted.offset = 0
    counted.ascending = false
    self.query = counted
    self.chatRowIDs = resolved.chatRowIDs
    self.searches = resolved.searches.map(SearchDigest.init)
    self.filters = resolved.filters
    self.countsTheJoin = countsTheJoin
  }
}
