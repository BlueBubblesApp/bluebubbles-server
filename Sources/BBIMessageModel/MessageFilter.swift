//  MessageFilter
//  The `where` clause on `POST /message/query`, as typed predicates rather than SQL.
//
//  **A `where` the route accepts and nobody applies is the failure this prevents.** Applied
//  to neither the listing nor its count, a client filtering on it receives the newest
//  `limit` messages in the database and a `total` counting every message there is. The app's
//  incremental sync is built on exactly that filter (`message.ROWID > :startRowId`), so on a
//  large database it reads page after page of messages it already has, never sees the empty
//  page that ends the loop, and times out: a delta of five messages becomes
//  every message there is.
//
//  **Why typed cases and not the reference's SQL passthrough.** The reference splices the
//  client's own `statement` into its WHERE with bound arguments, which hands an authenticated
//  client arbitrary SQL against `chat.db`: subqueries, `sqlite_master`, whatever the next
//  SQLite release adds to the expression grammar. That is a wire behavior no client can
//  observe (a client sends one of eight statements and reads back rows), so the contract is
//  the FILTERING, not the mechanism, and reproducing the mechanism buys nothing but the risk.
//  → `docs/agents/decisions/compatibility.md`, and the rule about what the contract does not constrain.
//
//  The eight cases below are every statement the BlueBubbles client sends, transcribed from
//  it rather than imagined: the client's search helper (five), its incremental sync (two) and
//  its payload parser (one). A statement outside the set is REFUSED, with the statement quoted
//  back. Silently ignoring it is what this file exists to fix, and answering
//  a filter nobody applied with a 200 is the same bug wearing different syntax.
//
//  Five cases are not statements, and `parse` never returns one: `textContains`, a literal
//  substring, `unreadIncoming`, `inChats`, `sentBy` and `carries`, all for callers inside this
//  server. They are cases here
//  rather than query fields so the listing and its count apply them from one rendering, and
//  the search index handles `textContains` where it handles `textLike`.
//
//  See `docs/agents/api.md`.

import BBCore
import Foundation

/// One `{statement, args}` pair from a client, understood.
package enum MessageFilter: Sendable, Hashable {

  /// `message.ROWID > :x` and `message.ROWID <= :x`, the two the incremental sync sends.
  ///
  /// Both bounds exist because the sync pages a fixed window: it pins the top with `<=` so
  /// messages arriving mid-sync do not shift the pages under it.
  case rowIDGreaterThan(Int64)
  case rowIDAtMost(Int64)

  /// `message.is_from_me = :x`.
  case isFromMe(Bool)

  /// `message.text LIKE :term COLLATE NOCASE`, with the wildcards the client wrote.
  ///
  /// **The column is empty for most recent messages**, because macOS 26 stopped populating
  /// it: the words live in `attributedBody`, where a SQL `LIKE` cannot reach them. That
  /// is nearly every message since, incoming as well as outgoing.
  ///
  /// So this filter alone finds almost nothing sent since that update, and
  /// `ChatDatabase.resolve(_:scopingChat:)` widens it with the search index when the user
  /// has one: `m.ROWID IN (…index matches…) OR m.text LIKE ?`. The `LIKE` half stays, because
  /// the index cannot express a fragment in the middle of a word or a word inside an
  /// unspaced script. See `docs/SEARCH.md`.
  ///
  /// The reference has the same defect and answers it differently, through Spotlight inside
  /// the injected helper (`searchMessagesPrivateApi`), which is a path that disappears with
  /// the Private API. Reproducing the column match is the parity; what is ORed with it is
  /// not something a client can observe.
  case textLike(String)

  /// A literal piece of `message.text`, found anywhere in it, with `LIKE`'s case rule: ASCII
  /// letters folded, every other character itself.
  ///
  /// **Not a `where` statement, and `parse` never produces it.** A v1 client writes its own
  /// pattern and `.textLike` binds it as written, wildcards included. This is for a caller
  /// whose text is what a person means rather than a pattern, the MCP `search_messages`
  /// tool: passed as a pattern, `50%` also finds "500" and `file_name` finds "file name".
  ///
  /// So the SQL escapes `%`, `_` and the escape character (`likePattern(containing:)`), and
  /// the search index widens it as it widens `.textLike`, with its candidates re-checked
  /// for the literal wherever the tokens cannot say it (`MessageSearchTerm.anchoring(ofSubstring:)`).
  /// Both go through `MessageQuery.TextCondition`, which is what keeps it literal on the
  /// listing, the count and the widened union alike.
  case textContains(String)

  /// `message.guid IN (:...guids)`. The client hydrating notification payloads sends this.
  case guidIn([String])

  /// `message.associated_message_guid IS NULL`: exclude reactions and replies from a search.
  case notAssociated

  /// `chat.guid = :guid`, scoping a search to one conversation.
  ///
  /// Resolved through `ChatGUID.matchPlan()`, never compared with `=`: a chat GUID differs
  /// between servers on one iCloud account, macOS 26 rewrote every prefix to `any`, and an
  /// older macOS keeps an address's iMessage and SMS conversations apart by the prefix
  /// alone. See the root `AGENTS.md`, rule 3.
  case chatGUID(String)

  /// `handle.id = :addr`, scoping a search to one correspondent.
  case handleAddress(String)

  /// A message somebody else sent that has not been read: `is_read` 0 and `is_from_me` 0.
  ///
  /// **Not a `where` statement, and `parse` never produces it.** It is for the MCP
  /// `get_recent_messages` tool, which answers "what did I miss?".
  ///
  /// `is_read` rather than `date_read`, because it is the column Messages changes when a
  /// chat is marked unread (the newest incoming message's goes to 0; see
  /// `ChatInterface.markUnread(guid:)`), and Apple's `message_idx_is_read` leads on
  /// `(is_read, is_from_me)`, so the condition can be a seek rather than a test of every row.
  /// `is_from_me` is part of the case, not a second filter beside it, because a message the
  /// account sent has no unread state to speak of and its `is_read` means nothing here.
  case unreadIncoming

  /// A message in any of these chats, by GUID, each resolved as `chatGUID` resolves one. An
  /// empty list matches nothing.
  ///
  /// **Not a `where` statement, and `parse` never produces it.** It confines an MCP access
  /// token to the chats chosen for it.
  case inChats([String])

  /// A message one of these addresses sent. An empty list matches nothing.
  ///
  /// **Not a `where` statement, and `parse` never produces it.** `handleAddress` is the
  /// client's, and also matches what this account sent TO the address, because Messages keeps
  /// the other person's handle on those rows. This is for the MCP `search_messages` tool,
  /// where "from Ana" means Ana wrote it.
  case sentBy([String])

  /// A message carrying this kind of thing.
  ///
  /// **Not a `where` statement, and `parse` never produces it.** For the MCP
  /// `search_messages` tool.
  case carries(MessageContentKind)
}

/// What a message can be searched for by, besides its words.
package enum MessageContentKind: String, Sendable, Hashable, CaseIterable {
  /// A link Messages drew a preview for, or one in the `text` column. macOS 26 and later leave
  /// that column empty, so a link there with no preview is not found.
  case link
  /// An attachment by its MIME type. `file` is any other, and one with no type recorded.
  case image, video, audio, file
}

/// One bound argument from a `where` clause, in the three shapes clients send.
///
/// Not `JSONValue`, although this target could name it: these three cases are all a filter
/// can bind, and the adaptation from a request body is one function in `BBInterfaces`.
/// Keeping it out of here is what stops `chat.db` reading from depending on the shape of an
/// HTTP body.
package enum FilterArgument: Sendable, Equatable {
  case number(Int64)
  case text(String)
  case list([String])
}

extension MessageFilter {

  /// The `LIKE` pattern that matches `text` anywhere and nothing else, under `ESCAPE '\'`.
  ///
  /// The escape character is escaped first, so a backslash the person typed stays a
  /// backslash instead of escaping the character after it.
  package static func likePattern(containing text: String) -> String {
    let escaped =
      text
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "%", with: "\\%")
      .replacingOccurrences(of: "_", with: "\\_")
    return "%\(escaped)%"
  }

  /// A statement this server will not run.
  ///
  /// Carries the statement so the message can quote it: a client author who sends something
  /// new needs to know WHICH of their clauses was refused, and a generic "unsupported filter"
  /// on a request carrying four of them tells them nothing.
  package struct Unsupported: BBError, Equatable {
    package let statement: String
    package init(statement: String) { self.statement = statement }

    package var code: String { "message_filter.unsupported" }
    package var domain: Subsystem { .messaging }
    package var title: String { "That filter cannot be applied" }

    /// The same two sentences the `/message/query` handler answers with, so a caller that is
    /// not that handler says what it says.
    package var body: String {
      statement.isEmpty
        ? "Every entry in `where` needs a `statement`."
        : "This server cannot apply the filter \"\(statement)\"."
    }
  }

  /// Parses one `{statement, args}` pair.
  ///
  /// Matched on the SHAPE (column, operator, and whether a placeholder follows) rather than
  /// on the exact string, so a client that names its placeholder `:since` instead of
  /// `:startRowId`, or writes `message.ROWID>:x` without spaces, still works. The argument is
  /// then read by that placeholder's own name, which is how the reference binds it.
  ///
  /// - Parameters:
  ///   - statement: the raw statement text.
  ///   - arguments: the pair's `args`, by placeholder name. Empty for a statement that
  ///     takes none, which is what the client sends for `IS NULL`.
  package static func parse(
    statement raw: String,
    arguments: [String: FilterArgument]
  ) throws -> MessageFilter {
    let statement = raw.trimmingCharacters(in: .whitespacesAndNewlines)

    // Reduced to shape: every `:placeholder` (and TypeORM's `:...spread`) becomes `?`, the
    // operators are spaced so `ROWID>:x` and `ROWID > :x` normalize alike, and the result is
    // lowercased. Matching the raw text instead would tie this to the placeholder NAMES the
    // current client happens to use, and a client calling its bound value `:since` rather
    // than `:startRowId` means exactly the same query.
    var normalized = ""
    var placeholders: [String] = []
    var rest = Substring(statement)
    while let colon = rest.firstIndex(of: ":") {
      normalized += rest[..<colon]
      let after = rest[rest.index(after: colon)...].drop(while: { $0 == "." })
      let name = after.prefix { $0.isLetter || $0.isNumber || $0 == "_" }
      if name.isEmpty {
        // A stray colon is not a placeholder. Kept, so it cannot match by accident.
        normalized += ":"
        rest = rest[rest.index(after: colon)...]
      } else {
        placeholders.append(String(name))
        normalized += "?"
        rest = after[name.endIndex...]
      }
    }
    normalized += rest

    normalized =
      normalized
      .lowercased()
      .replacingOccurrences(of: "(", with: " ( ")
      .replacingOccurrences(of: ")", with: " ) ")
      .replacingOccurrences(of: "<=", with: " <= ")
      .replacingOccurrences(of: ">=", with: " >= ")
      .replacingOccurrences(of: ">", with: " > ")
      .replacingOccurrences(of: "<", with: " < ")
      .replacingOccurrences(of: "=", with: " = ")
      // The two-character operators are re-split by the single-character passes above.
      .replacingOccurrences(of: "<  = ", with: "<= ")
      .replacingOccurrences(of: ">  = ", with: ">= ")
      .split(whereSeparator: \.isWhitespace)
      .joined(separator: " ")

    func value() throws -> FilterArgument {
      // The LAST placeholder, because the statements that carry trailing words after one
      // (`LIKE ? COLLATE NOCASE`) never carry two, and taking the first would be wrong the
      // day a clause does.
      guard let name = placeholders.last, let value = arguments[name] else {
        throw Unsupported(statement: statement)
      }
      return value
    }

    func integer() throws -> Int64 {
      // A client that sent the number as a string still means a number, and refusing that
      // would be pedantry about a value we can read.
      switch try value() {
      case .number(let number): return number
      case .text(let text):
        guard let number = Int64(text) else { throw Unsupported(statement: statement) }
        return number
      case .list: throw Unsupported(statement: statement)
      }
    }

    func string() throws -> String {
      guard case .text(let text) = try value() else { throw Unsupported(statement: statement) }
      return text
    }

    switch normalized {
    case "message.rowid > ?":
      return .rowIDGreaterThan(try integer())
    case "message.rowid <= ?":
      return .rowIDAtMost(try integer())
    case "message.is_from_me = ?":
      // 0/1 on the wire, because that is what the column holds and what the client sends.
      return .isFromMe(try integer() != 0)
    case "message.text like ? collate nocase", "message.text like ?":
      return .textLike(try string())
    case "message.guid in ( ? )":
      guard case .list(let guids) = try value() else { throw Unsupported(statement: statement) }
      return .guidIn(guids)
    case "message.associated_message_guid is null":
      return .notAssociated
    case "chat.guid = ?":
      return .chatGUID(try string())
    case "handle.id = ?":
      return .handleAddress(try string())
    default:
      throw Unsupported(statement: statement)
    }
  }
}
