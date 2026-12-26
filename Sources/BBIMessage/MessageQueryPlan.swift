//  MessageQueryPlan
//  What a message query is, and the SQL it becomes.
//
//  Apart from the readers because it is the one part of the read path that touches no
//  database handle and no cache: given a `ResolvedMessageQuery` and the schema's date unit
//  it returns a WHERE clause, as an `SQL` literal that carries each binding at its own
//  placeholder (see `SQL+BoundList.swift`), and nothing else. The lookups that must come
//  first are `ChatDatabase.resolve(_:scopingChat:)`'s, and the plan accepts nothing that has
//  not been through it. This is the part that GROWS -- every new `MessageFilter` case lands
//  here, next to the filter it renders.
//
//  `ChatDatabase`'s two rules still govern every clause written here: never SELECT *,
//  and never widen a query to avoid a join. A third one belongs to this file alone: a
//  condition the caller asked for is either rendered or refused, never dropped. A predicate
//  that silently drops one answers a narrow question with the whole database and returns a
//  200 on it, which the client cannot tell from an honest answer.
//
//  See `docs/agents/database.md`.

import BBCore
import BBIMessageModel
import Foundation
import GRDB

package struct MessageQuery: Sendable, Hashable {
  package var chatGUID: String?
  package var after: Date?
  package var before: Date?
  package var limit: Int
  package var offset: Int
  package var ascending: Bool
  /// Restricts to messages the account sent. Backs GET /message/count/me.
  package var onlyFromMe: Bool
  /// Restricts to messages that belong to at least one chat.
  ///
  /// Set when a caller asks for chats. The reference switches to an INNER JOIN in that case
  /// (`else if (withChats)`), so asking for chats also filters out messages that are in none, and
  /// its `metadata.total` can be lower than its own `/message/count`. Reproduced rather than
  /// tidied, because a message in no chat cannot be shown in any conversation.
  package var requiresChat: Bool

  /// The client's `where` clause, understood. See `MessageFilter`.
  ///
  /// Applied by `MessageQueryPlan.predicate(for:)`, so the listing and its `total` are filtered by the
  /// same conditions: a count that ignored the filter is what made the app's incremental
  /// sync page the whole database.
  package var filters: [MessageFilter]

  /// `minRowId` and `maxRowId`, which the three count routes accept.
  ///
  /// Inclusive on both ends, as the reference's are (`message.ROWID >= :minRowId`,
  /// `message.ROWID <= :maxRowId`). Deliberately NOT expressed as `MessageFilter` cases:
  /// those are the client's `where` clause, an allowlisted passthrough, where these are
  /// first-class query parameters the route declares. Folding them together would mean a
  /// `where`-less request carrying a filter, and `>=` is not a case that clause has.
  package var minRowID: Int64?
  package var maxRowID: Int64?

  /// A text filter, as the column match and the search index each need it.
  ///
  /// A text filter reaches SQL in two places (the filter loop, and the column half of a
  /// widened search) and the index in a third. Each asks this rather than switching on
  /// `MessageFilter` itself, and that is what keeps `.textContains` literal on all three:
  /// a widened search that rendered its column half as `.textLike`'s unescaped `LIKE`
  /// would make `50%` a wildcard again the moment the index had an answer.
  enum TextCondition: Sendable, Hashable {
    /// `.textLike`: the client's own pattern.
    case pattern(String)
    /// `.textContains`: a literal.
    case substring(String)

    /// Nil for a filter that is not about text.
    init?(_ filter: MessageFilter) {
      switch filter {
      case .textLike(let term): self = .pattern(term)
      case .textContains(let text): self = .substring(text)
      default: return nil
      }
    }

    /// The condition on `m.text`, with its one bound argument.
    var columnMatch: SQL {
      switch self {
      case .pattern(let term):
        // NOCASE, as the client writes it. The wildcards are the client's own and the
        // whole pattern is bound, so a `%` the user typed is their wildcard here exactly
        // as it is on the reference.
        "m.text LIKE \(term) COLLATE NOCASE"
      case .substring(let text):
        "m.text LIKE \(MessageFilter.likePattern(containing: text)) COLLATE NOCASE ESCAPE '\\'"
      }
    }

    /// What the search index is asked.
    var indexTerm: MessageSearchTerm {
      switch self {
      case .pattern(let term): MessageSearchTerm.from(likeTerm: term)
      case .substring(let text): MessageSearchTerm.from(substring: text)
      }
    }

    /// What the index's candidates must also satisfy, or nil when its answer stands as is.
    var anchoring: MessageSearchTerm.Anchoring? {
      switch self {
      case .pattern(let term): MessageSearchTerm.anchoring(ofLikeTerm: term)
      case .substring(let text): MessageSearchTerm.anchoring(ofSubstring: text)
      }
    }
  }

  /// Whether this query is "every message in one conversation", with no condition that
  /// needs a column of `message`: `countsFromTheJoin` with no window.
  var countsAWholeChat: Bool {
    countsFromTheJoin && after == nil && before == nil
  }

  /// Whether this query can be counted from `chat_message_join` alone: one conversation,
  /// and at most a window on the date it was SENT.
  ///
  /// The join carries its own copy of each message's date (`message_date`), so a window on `date`
  /// is a range on Apple's `chat_message_join_idx_message_date_id_chat_id` rather than a read of
  /// every message row in the chat, which on a long conversation is a hundred times the pages. A
  /// window on the RECEIPT dates is not: the join has no copy of `date_delivered` or `date_read`.
  ///
  /// The copy is only trusted when `joinDatesCanOrderAChat` says so, which the caller
  /// asks; this property is the shape of the query and nothing about the database.
  ///
  /// `requiresChat` is not consulted: it only adds an EXISTS when `chatGUID` is nil.
  /// Written as a list of what must be ABSENT rather than a flag, so a new condition
  /// added to the query plan without a thought here fails the parity test rather than
  /// silently counting wrong.
  ///
  /// Asked of the query as the caller stated it (`ResolvedMessageQuery.query`), where a text
  /// filter the search index widened is still in `filters`. Asked after resolution, which
  /// moves that filter into `ResolvedMessageQuery.searches`, a search for one word in a chat
  /// would read as "no conditions at all" and report the chat's entire message count as its
  /// total.
  var countsFromTheJoin: Bool {
    chatGUID != nil && !onlyFromMe && filters.isEmpty
      && (dateField == .created || (after == nil && before == nil))
      && minRowID == nil && maxRowID == nil
  }

  /// Which dates `after`/`before` compare against.
  ///
  /// `delivered`, `read`, `edited` and `retracted` are this server's additions, reached
  /// through `dateField` on `POST /message/query` and `GET /chat/:guid/message`, so a
  /// client that was offline can ask for what was delivered, read, edited or unsent since
  /// its last sync, which `date` cannot answer. Absent, both routes bracket on `date`,
  /// which is all the reference does.
  package enum DateField: Sendable {
    /// `message.date`: when it was sent. The default, and what every listing uses.
    case created
    /// `date_delivered` alone. Zero means never delivered, and is excluded.
    case delivered
    /// `date_read` alone. Zero means never read, and is excluded.
    case read
    /// `date_edited` alone: messages edited in the window. Zero is excluded.
    case edited
    /// `date_retracted` alone: messages unsent in the window. Zero is excluded.
    case retracted
    /// `date_delivered` OR `date_read`: what `GET /message/count/updated` asks about.
    ///
    /// A mode on the shared query rather than its own SQL, because the route accepts
    /// `chatGuid`, `minRowId` and `maxRowId` too and a second hand-written statement
    /// could not honor them. That is exactly how it came to ignore all three.
    case updated
  }
  package var dateField: DateField

  package init(
    chatGUID: String? = nil,
    after: Date? = nil,
    before: Date? = nil,
    limit: Int = 100,
    offset: Int = 0,
    ascending: Bool = false,
    onlyFromMe: Bool = false,
    requiresChat: Bool = false,
    filters: [MessageFilter] = [],
    minRowID: Int64? = nil,
    maxRowID: Int64? = nil,
    dateField: DateField = .created
  ) {
    self.chatGUID = chatGUID
    self.after = after
    self.before = before
    // Matches the existing cap. A client asking for more gets 1000.
    self.limit = min(max(1, limit), 1000)
    self.offset = max(0, offset)
    self.ascending = ascending
    self.onlyFromMe = onlyFromMe
    self.requiresChat = requiresChat
    self.filters = filters
    self.minRowID = minRowID
    self.maxRowID = maxRowID
    self.dateField = dateField
  }
}

/// Renders a `ResolvedMessageQuery` into the FROM and WHERE that a listing and
/// its count both run.
///
/// One renderer rather than one per caller: a count whose predicate has drifted from the
/// listing it counts produces a total that never agrees with the pages, which is the classic
/// and very confusing pagination bug.
struct MessageQueryPlan: Sendable {

  /// Shorthand for the query this plan renders. Resolved, never a bare `MessageQuery`: see
  /// `ResolvedMessageQuery`.
  typealias Query = ResolvedMessageQuery

  /// Which scale the date columns use.
  ///
  /// The whole of the schema a predicate needs. Taking `SchemaProfile` instead would say
  /// this consults the column sets, and it does not: what exists in the schema decides what
  /// a query SELECTs, which is the readers' job, not this one's.
  let dateUnit: AppleTimestamp.Unit

  /// The FROM and WHERE for one query: the joins it needs, followed by every condition it
  /// asked for, ANDed. Empty for a query that states none.
  ///
  /// One `SQL` value, so each bound value travels with the condition it belongs to and a
  /// caller appends its ORDER BY and LIMIT to it rather than to a parallel argument list.
  ///
  /// - Parameters:
  ///   - joinDates: whether the date window is also put on the join's copy of the date; see
  ///     `JoinDateWindow`.
  ///   - extra: a caller's own conditions, ANDed after the query's: the Send Later listing's
  ///     `schedule_type`, which no `MessageQuery` states.
  func predicate(
    for resolved: Query, joinDates: JoinDateWindow, and extra: [SQL] = []
  ) -> SQL {
    let scope = chatScope(resolved)
    let conditions =
      (scope.condition.map { [$0] } ?? [])
      + conditions(for: resolved, joinDates: joinDates, filters: resolved.filters)
      + extra
    guard !conditions.isEmpty else { return scope.joins }
    return scope.joins + " WHERE " + conditions.joined(separator: " AND ")
  }

  /// Everything the query asks of a message besides the chat it is scoped to: what both
  /// listings (`predicate` and `mergedListing`) and every count test a row for.
  ///
  /// - Parameter filters: the filters to render, the query's own less any its scope answers.
  func conditions(
    for resolved: Query, joinDates: JoinDateWindow, filters: [MessageFilter]
  ) -> [SQL] {
    windowConditions(resolved, joinDates: joinDates)
      + searchConditions(resolved)
      // The client's own filters, less the widened ones, last, so the conditions above still
      // read in the order the reference applies them.
      + filters.map(Self.condition(for:))
  }

  /// Whether a listing's date window is also put on the join's copy of the date.
  enum JoinDateWindow: Sendable {
    /// The window on `m.date` alone.
    case messageDateOnly
    /// The same window again on the join's copy, for a caller that has established that
    /// copy can be trusted (`joinDatesCanOrderAChat`). It only matters for a listing that
    /// joined one chat row; see `windowConditions(_:joinDates:)`.
    case alsoOnTheJoin
  }

  /// The join and the condition that scope a query to its chat, when it names one.
  private func chatScope(_ resolved: Query) -> (joins: SQL, condition: SQL?) {
    // Joined only when scoping to ONE chat row, and that is what keeps every message on
    // the page once. `sqlite_autoindex_chat_message_join_1` makes (chat_id, message_id)
    // unique, so a join to a single chat_id cannot repeat a message; a join to two can: a
    // GUID that names two chat rows (an `any;` request on an older macOS names every
    // spelling; see `chatCondition`) would return each message once per row while
    // `messageCount` answers `COUNT(DISTINCT m.ROWID)`, a page and a `total` that disagree.
    // The reference matches `chat.guid = :guid` exactly, one row, so it never sees a message
    // twice either.
    //
    // Scoped by `cmj.chat_id` rather than the GUID when there is one row, and that is not a
    // tidy-up: `chat_message_join_idx_message_date_id_chat_id` leads on `chat_id`, so ONE
    // chat_id lets SQLite walk the index in date order and stop at the limit, while
    // `c.guid IN (?, ?, ?)` makes it gather rows for several chats and sort them: the
    // whole conversation, to return one page of it.
    //
    // Several rows, or a GUID nothing resolved, is a SEMI-JOIN instead: `m.ROWID IN (…)`
    // asks whether a message belongs to any of them, which no row can answer twice. It
    // leaves no `cmj` in the outer query, so the listing orders by `m.date`; see
    // `joinsOneChat`.
    if let chatRowIDs = resolved.chatRowIDs, chatRowIDs.count == 1 {
      return (
        "\n JOIN chat_message_join cmj ON cmj.message_id = m.ROWID",
        "cmj.chat_id = \(chatRowIDs[0])"
      )
    } else if let chatRowIDs = resolved.chatRowIDs, !chatRowIDs.isEmpty {
      return (
        "",
        """
        m.ROWID IN (
          SELECT cmjS.message_id FROM chat_message_join cmjS
          WHERE cmjS.chat_id IN (\(SQL.list(chatRowIDs)))
        )
        """
      )
    } else if let chatGUID = resolved.chatGUID {
      return (
        "",
        """
        m.ROWID IN (
          SELECT cmjS.message_id FROM chat_message_join cmjS
          JOIN chat c ON c.ROWID = cmjS.chat_id
          WHERE \(Self.chatCondition(chatGUID))
        )
        """
      )
    }
    return ("", nil)

  }

  /// The date and row-id windows, and the conditions on who sent a message and whether it is
  /// in a chat.
  private func windowConditions(_ resolved: Query, joinDates: JoinDateWindow) -> [SQL] {
    let query = resolved.query
    var conditions: [SQL] = []

    // INCLUSIVE, which is what the reference compares with (`message.date >= :after`,
    // `message.date <= :before`) and this did not: it used `>` and `<`, so a message whose
    // timestamp is exactly the boundary was dropped. That is the dangerous direction for
    // the incremental sync, which passes its last sync time as `after`: a message landing
    // on that millisecond was never sent and never asked for again.
    if let window = Self.dateCondition(
      query.dateField, after: stamp(query.after), before: stamp(query.before))
    {
      conditions.append(window)
    }

    // The same window AGAIN, on the join's copy of the date, when the listing joined one
    // chat row and the copy is trusted. In ADDITION to the `m.date` window above, never
    // instead of it: this half is what lets SQLite seek the range on
    // `chat_message_join_idx_message_date_id_chat_id`, and the `m.date` half still decides
    // exactly which rows are in it, so the page can never hold a message the client's
    // window excludes. Without it a narrow window walked the chat's whole history testing
    // `m.date` on each row, to return the few messages inside it.
    if joinDates == .alsoOnTheJoin, joinsOneChat(resolved), let window = joinDateWindow(resolved) {
      conditions.append("(\(window))")
    }

    // The row-id window the count routes accept. Inclusive at both ends, as the reference's.
    if let minRowID = query.minRowID {
      conditions.append("m.ROWID >= \(minRowID)")
    }
    if let maxRowID = query.maxRowID {
      conditions.append("m.ROWID <= \(maxRowID)")
    }
    if query.onlyFromMe {
      conditions.append("m.is_from_me = 1")
    }
    // EXISTS rather than a join: a message in several chats would otherwise be counted
    // once per chat, and the total would exceed the number of messages.
    if query.requiresChat, resolved.chatGUID == nil, resolved.mergedChatRowIDs == nil {
      conditions.append(
        "EXISTS (SELECT 1 FROM chat_message_join cmj2 WHERE cmj2.message_id = m.ROWID)"
      )
    }

    return conditions
  }

  private func searchConditions(_ resolved: Query) -> [SQL] {
    var conditions: [SQL] = []
    // Each search index answer ORed with the `LIKE` the client actually sent, and the
    // several of them ANDed by the same rule as any other pair of filters. See
    // `ResolvedMessageQuery.searches` for why it is a union rather than a replacement.
    //
    // Literal integers rather than bound parameters, and that is safe BY CONSTRUCTION
    // rather than by inspection: every element is an `Int64` this server read out of its
    // own index, never a value a client sent. Binding them instead would put ten thousand
    // parameters on a statement, against a `SQLITE_MAX_VARIABLE_NUMBER` this code does not
    // get to choose. The term beside them is bound, because that one IS a client's value.
    for search in resolved.searches {
      let list = search.rowIDs.map(String.init).joined(separator: ",")
      conditions.append("(m.ROWID IN (\(sql: list)) OR \(search.condition.columnMatch))")
    }

    return conditions
  }

  /// One of the client's own filters, as a condition.
  ///
  /// Each of the two that reach another table is a SUBQUERY rather than a join, for the
  /// reason the chat condition gives: a message in three chats joined to `chat` is three
  /// rows, and the fix for that is either a DISTINCT on every query or not joining.
  private static func condition(for filter: MessageFilter) -> SQL {
    switch filter {
    case .rowIDGreaterThan(let rowID):
      return "m.ROWID > \(rowID)"
    case .rowIDAtMost(let rowID):
      return "m.ROWID <= \(rowID)"
    case .isFromMe(let fromMe):
      return "m.is_from_me = \(fromMe ? 1 : 0)"
    case .textLike(let term):
      return MessageQuery.TextCondition.pattern(term).columnMatch
    case .textContains(let text):
      return MessageQuery.TextCondition.substring(text).columnMatch
    case .guidIn(let guids):
      // An empty list matches NOTHING rather than being dropped. `IN ()` is not valid
      // SQLite, and dropping the condition would turn "hydrate these zero messages"
      // into "send me every message", which is the failure this whole file is about.
      guard !guids.isEmpty else { return "0" }
      if guids.count > ChatDatabase.hydrationChunk {
        // Above the bound-parameter chunk ceiling, pass one JSON array so an arbitrary
        // client-supplied GUID list never hits `SQLITE_MAX_VARIABLE_NUMBER`.
        return "m.guid IN (SELECT value FROM json_each(\(Self.jsonStringArray(guids))))"
      }
      return "m.guid IN (\(SQL.list(guids)))"
    case .notAssociated:
      // The reference's `IS NULL`, plus the empty string. Measured on 26.5.2: a plain
      // message carries `''` in this column, not NULL, so the literal translation
      // would exclude nothing and a search would return every reaction.
      return "(m.associated_message_guid IS NULL OR m.associated_message_guid = '')"
    case .chatGUID(let guid):
      // Prefix-tolerant, never `=`: see `ChatGUID`, and rule 3 in the root AGENTS.md.
      return """
        EXISTS (
          SELECT 1 FROM chat_message_join cmjF
          JOIN chat cF ON cF.ROWID = cmjF.chat_id
          WHERE cmjF.message_id = m.ROWID AND \(Self.chatCondition(guid, alias: "cF"))
        )
        """
    case .inChats(let guids):
      guard !guids.isEmpty else { return "0" }
      let chats = guids.map { Self.chatCondition($0, alias: "cF") }.joined(separator: " OR ")
      return """
        EXISTS (
          SELECT 1 FROM chat_message_join cmjF
          JOIN chat cF ON cF.ROWID = cmjF.chat_id
          WHERE cmjF.message_id = m.ROWID AND (\(chats))
        )
        """
    case .handleAddress(let address):
      return "m.handle_id IN (SELECT hF.ROWID FROM handle hF WHERE hF.id = \(address))"
    case .unreadIncoming:
      // Literals, not bound values: the planner matches `message_idx_is_read` on the
      // statement as prepared, and both columns are its leading pair.
      return "(m.is_read = 0 AND m.is_from_me = 0)"
    case .sentBy(let addresses):
      guard !addresses.isEmpty else { return "0" }
      return """
        (m.is_from_me = 0 AND m.handle_id IN (
          SELECT hF.ROWID FROM handle hF WHERE hF.id COLLATE NOCASE IN (\(SQL.list(addresses)))
        ))
        """
    case .carries(let kind):
      return Self.carries(kind)
    }
  }

  private static func carries(_ kind: MessageContentKind) -> SQL {
    let type: SQL
    switch kind {
    case .link:
      return """
        (m.balloon_bundle_id = 'com.apple.messages.URLBalloonProvider'
         OR m.text LIKE '%http://%' OR m.text LIKE '%https://%')
        """
    case .image: type = "aF.mime_type LIKE 'image/%'"
    case .video: type = "aF.mime_type LIKE 'video/%'"
    case .audio: type = "aF.mime_type LIKE 'audio/%'"
    case .file:
      // A link preview keeps its artwork as an attachment, which nobody sent as a file.
      type = """
        (aF.mime_type IS NULL OR NOT (aF.mime_type LIKE 'image/%'
          OR aF.mime_type LIKE 'video/%' OR aF.mime_type LIKE 'audio/%'))
        AND COALESCE(aF.transfer_name, '') NOT LIKE '%.pluginPayloadAttachment'
        """
    }
    return """
      (m.cache_has_attachments = 1 AND EXISTS (
        SELECT 1 FROM message_attachment_join majF
        JOIN attachment aF ON aF.ROWID = majF.attachment_id
        WHERE majF.message_id = m.ROWID AND \(type)
      ))
      """
  }

  /// A date as the schema stores it, or nil for no date.
  private func stamp(_ date: Date?) -> Int64? {
    date.map { AppleTimestamp.from($0, unit: dateUnit).rawValue }
  }

  /// The query's window on the join's copy of the sent date, `cmj.message_date`, or nil when
  /// it has none there.
  ///
  /// Inclusive at both ends, as the `m.date` window is. Nil for any other `dateField`: the
  /// join copies `date` and nothing else, so a window on a receipt has no half here. One
  /// rendering for the listing, which adds it beside the `m.date` window, and for the count,
  /// which counts from the join alone with it (`CountReads.messageCount(_:)`), so the two
  /// cannot bound a conversation differently.
  func joinDateWindow(_ resolved: Query) -> SQL? {
    let query = resolved.query
    guard query.dateField == .created else { return nil }
    var bounds: [SQL] = []
    if let after = stamp(query.after) { bounds.append("cmj.message_date >= \(after)") }
    if let before = stamp(query.before) { bounds.append("cmj.message_date <= \(before)") }
    return bounds.isEmpty ? nil : bounds.joined(separator: " AND ")
  }

  /// Whether `predicate(for:)` joins `chat_message_join` as `cmj`, so a listing may order by
  /// `cmj.message_date`.
  ///
  /// True for exactly one resolved chat row, the only scoping that joins. Asked of the plan
  /// rather than inferred from `chatGUID` by the caller, because the two decisions have to
  /// agree: ordering by a `cmj` the FROM clause does not have is a syntax error, and joining
  /// when the scope is several rows is the duplication `predicate` avoids.
  func joinsOneChat(_ resolved: Query) -> Bool {
    resolved.chatRowIDs?.count == 1
  }

  /// The ROWID window a query is bounded to, or nil when it has no lower bound.
  ///
  /// `after` is exclusive and `atMost` inclusive, so the window holds at most
  /// `atMost - after` rows. Several bounds narrow each other: the window is their
  /// intersection, because the conditions are ANDed.
  ///
  /// Only the queries `sortsRowIDWindow` may act on answer at all. A query scoped to a chat
  /// orders through the join and never reaches the choice. A date window gives the planner
  /// a second range to pick, which `+m.date` would hand it unguarded. A resolved search
  /// splices a literal ROWID list into the statement, which is another access path again.
  func rowIDWindow(_ resolved: Query) -> (after: Int64, atMost: Int64?)? {
    let query = resolved.query
    guard resolved.chatGUID == nil, query.after == nil, query.before == nil,
      resolved.searches.isEmpty
    else { return nil }

    // `Int64.min - 1` traps; a lower bound of `Int64.min` excludes no row, so treat it as unbounded.
    var after = query.minRowID.flatMap { $0 == Int64.min ? nil : $0 - 1 }
    var atMost = query.maxRowID
    for filter in resolved.filters {
      switch filter {
      case .rowIDGreaterThan(let rowID):
        after = max(after ?? rowID, rowID)
      case .rowIDAtMost(let rowID):
        atMost = min(atMost ?? rowID, rowID)
      default:
        continue
      }
    }
    guard let after else { return nil }
    return (after, atMost)
  }

  /// Whether a ROWID-bounded listing should sort its window instead of walking the date
  /// index.
  ///
  /// THE INCREMENTAL SYNC'S QUERY. A client that has synced asks for `message.ROWID > n`,
  /// newest first, a thousand at a time. SQLite has two ways to answer, and chooses the
  /// wrong one for a small window even with Apple's `sqlite_stat1` in place:
  ///
  ///   - walk `message_idx_date` from the newest entry, test each entry's ROWID, and stop
  ///     after `offset + limit` matches. No sort. This is the plan it picks.
  ///   - seek the ROWID range, read those rows, and sort them. `ORDER BY +m.date` asks for
  ///     it: the unary plus makes the ordering an expression no index can supply.
  ///
  /// A walk that cannot find `offset + limit` matches never stops, and reads the whole date index
  /// to return the twenty messages that arrived since the last sync, where sorting reads only the
  /// pages those twenty are on. On a spinning disk with a cold cache those are random reads, held
  /// on the only connection, and every other client's request waits behind them.
  ///
  /// **The first test is a proof, not a threshold.** The window cannot hold more than
  /// `span` rows, so when `span <= offset + limit` the walk can never collect enough
  /// matches to stop: it reads the entire index, plus every match. The sort reads only the
  /// window. Past that point the walk CAN stop early, and when the new rows are also the
  /// newest it does, and reads fewer pages than the sort. That case keeps today's plan.
  ///
  /// **The second test bounds the sort.** A sort computes every column of every row in the
  /// window before it can discard the offset, while the walk skips the offset's rows and
  /// fetches only the `limit` it returns. So a deep page over a wide window would sort a
  /// hundred thousand rows to beat a walk of two thousand pages. The walk's floor is the
  /// whole index, which grows with the table: an index page holds a couple of hundred
  /// entries and a page of message rows only a few, so a window sorts more cheaply than the
  /// index walks while it is under about 1/70 of the table. `maximumRowID / 64` sits just
  /// inside that, and `limit` is added because the walk fetches those rows too.
  static func sortsRowIDWindow(
    after: Int64, atMost: Int64?, maximumRowID: Int64, offset: Int, limit: Int
  ) -> Bool {
    let upper = min(atMost ?? maximumRowID, maximumRowID)
    let span: Int64
    if upper <= after {
      span = 0
    } else {
      let (diff, overflow) = upper.subtractingReportingOverflow(after)
      span = overflow ? Int64.max : diff
    }
    let clampedOffset = Int64(max(0, offset))
    let clampedLimit = Int64(max(0, limit))
    let (pageEnd, pageOverflow) = clampedOffset.addingReportingOverflow(clampedLimit)
    let (sortCap, capOverflow) = clampedLimit.addingReportingOverflow(max(0, maximumRowID) / 64)
    return (pageOverflow || span <= pageEnd)
      && (capOverflow || span <= sortCap)
  }

  /// How a chat GUID is matched, in one place: `ChatGUID.matchPlan()`, rendered as SQL.
  ///
  /// Prefix tolerant where the database cannot tell services apart, and honoring the
  /// requested service where it can. macOS 26 rewrote every `chat.guid` to `any;` as a
  /// migration, so a client holding `iMessage;-;X` must still find the chat sitting right
  /// there; a Sequoia database holds `iMessage;-;X` and `SMS;-;X` as two conversations, so a
  /// client asking for the SMS one must get the SMS one and nothing else. See ChatGUID.
  ///
  /// The fallback is a `NOT EXISTS` over `chat` rather than a second query, so every caller
  /// (the listing, its count, the `where` filter's correlated subquery, the chat lookup)
  /// gets the same answer from the one clause, and a count cannot disagree with its page
  /// about which rows the GUID named.
  ///
  /// The ONLY producer of a chat-GUID clause in this module. A clause built by hand is where
  /// `c.guid = ?` creeps back in, as the fallback for a GUID `ChatGUID` cannot parse: the
  /// comparison rule 3 forbids, in the place nobody looks. An unparsable GUID is matched here
  /// as a one-element list instead. `ChatGUIDClausePolicyTests` fails the build on a clause
  /// written anywhere else.
  ///
  /// `alias` is the table alias the caller joined `chat` as: `c` everywhere except the
  /// correlated subquery in the `where` filters, which needs a name of its own.
  ///
  /// Returned as one `SQL` value because the clause binds the preferred spellings twice and
  /// the fallback between them: three lists whose order a caller appending arguments by hand
  /// had to reproduce, and whose misordering matched the other service's conversation.
  static func chatCondition(_ guid: String, alias: String = "c") -> SQL {
    let plan = ChatGUID(guid)?.matchPlan() ?? ChatMatchPlan(preferred: [guid], fallback: [])
    // Text, not a value: an alias interpolated as a String would be bound.
    let column = SQL(sql: "\(alias).guid")
    let preferred: SQL = "\(column) IN (\(SQL.list(plan.preferred)))"
    guard !plan.fallback.isEmpty else { return preferred }

    // Its own alias, derived from the caller's so a correlated subquery that already uses
    // `cF` cannot collide with it.
    let probe = SQL(sql: "\(alias)Pref")
    return """
      (\(preferred) OR (\(column) IN (\(SQL.list(plan.fallback))) \
      AND NOT EXISTS (SELECT 1 FROM chat \(probe) WHERE \(probe).guid IN \
      (\(SQL.list(plan.preferred))))))
      """
  }

  /// The SQL for a date window, in the mode the query asked for.
  ///
  /// The `updated` form is the reference's bracketing, which is not the obvious one: it is
  /// `(delivered in window) OR (read in window)`, NOT `(delivered or read after) AND
  /// (delivered or read before)`. The difference is real: the second matches a message
  /// delivered after the window and read before it, where neither column is actually inside.
  ///
  /// Nil for no window. Each column's window binds its own bounds where its placeholders
  /// are, so `updated`, which windows two columns, binds the window twice by construction.
  private static func dateCondition(
    _ field: MessageQuery.DateField, after: Int64?, before: Int64?
  ) -> SQL? {
    guard after != nil || before != nil else { return nil }
    func window(_ column: String) -> SQL {
      var bounds: [SQL] = []
      if let after { bounds.append("\(sql: column) >= \(after)") }
      if let before { bounds.append("\(sql: column) <= \(before)") }
      let both = bounds.joined(separator: " AND ")
      return bounds.count == 2 ? "(\(both))" : both
    }
    // `> 0` on each column, because ZERO MEANS "never", not "at the epoch".
    //
    // An unread message stores `date_read = 0`, and a `before`-only window asks
    // `date_read <= ?`, which zero satisfies: every unread message in the database counted
    // as updated before any instant, whatever its delivery date. A bounded window already
    // excluded it (`0 >= after` is false), and the count route requires `after`, so it was
    // not reachable through that API. It is reachable through `CountReads`, which is
    // public, and now through `dateField=read` with `before` alone, and a guard that
    // depends on a validator two layers up is not a guard.
    let delivered: SQL = "(m.date_delivered > 0 AND \(window("m.date_delivered")))"
    let read: SQL = "(m.date_read > 0 AND \(window("m.date_read")))"
    switch field {
    case .created:
      return window("m.date")
    case .delivered:
      return delivered
    case .read:
      return read
    case .edited:
      return "(m.date_edited > 0 AND \(window("m.date_edited")))"
    case .retracted:
      return "(m.date_retracted > 0 AND \(window("m.date_retracted")))"
    case .updated:
      return "(\(delivered) OR \(read))"
    }
  }

  /// Encodes `values` as a JSON array of strings for `json_each(?)`, without `try?`.
  private static func jsonStringArray(_ values: [String]) -> String {
    var output = "["
    for (index, value) in values.enumerated() {
      if index > 0 { output.append(",") }
      output.append("\"")
      for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22: output.append("\\\"")
        case 0x5C: output.append("\\\\")
        case 0x08: output.append("\\b")
        case 0x0C: output.append("\\f")
        case 0x0A: output.append("\\n")
        case 0x0D: output.append("\\r")
        case 0x09: output.append("\\t")
        case 0x00..<0x20:
          output.append(String(format: "\\u%04x", scalar.value))
        default:
          output.unicodeScalars.append(scalar)
        }
      }
      output.append("\"")
    }
    output.append("]")
    return output
  }
}
