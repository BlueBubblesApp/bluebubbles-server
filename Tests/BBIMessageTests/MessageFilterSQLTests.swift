//  MessageFilterSQLTests
//  That a parsed filter reaches SQLite, and that the count is filtered with the listing.
//
//  `MessageFilterTests` proves a statement is understood. This proves it is APPLIED, against
//  a real SQLite file rather than a mock, which is the half that was missing: `where` was
//  parsed by nobody and reached neither the rows nor their `total`, and a unit test of a
//  parser would have passed throughout.
//
//  **The count matters as much as the rows.** `metadata.total` describes the pages
//  `/message/query` returns, and a client divides it by its page size to decide how many more
//  to ask for. Counting without the filter reported the size of the whole database against
//  pages of a fifty-message delta, which is how the app's incremental sync came to request
//  four hundred pages and time out. Every case here asserts both.

import BBIMessage
import BBIMessageModel
import Foundation
import Testing

@Suite("Message filters reach SQL")
struct MessageFilterSQLTests {

  private func withFixture(
    _ body: (ChatDatabaseFixture) async throws -> Void
  ) async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    try await body(fixture)
  }

  /// Rows and total, under one set of filters. Returned together because the bug was that
  /// they disagreed.
  private func page(
    _ fixture: ChatDatabaseFixture, _ filters: [MessageFilter], requiresChat: Bool = false
  ) async throws -> (guids: [String], total: Int) {
    let query = MessageQuery(
      limit: 100, requiresChat: requiresChat, filters: filters)
    let rows = try await fixture.repository.messageReads.messages(query)
    let total = try await fixture.repository.countReads.messageCount(query)
    return (rows.map(\.guid), total)
  }

  @Test("no filters is every message")
  func unfiltered() async throws {
    try await withFixture { fixture in
      let result = try await page(fixture, [])
      #expect(result.guids.count == 6)
      #expect(result.total == 6)
    }
  }

  @Test("the row-id window the incremental sync sends")
  func rowIDWindow() async throws {
    try await withFixture { fixture in
      // The fixture seeds six messages in insertion order, so ROWID 4-6 is the last three.
      let above = try await page(fixture, [.rowIDGreaterThan(3)])
      #expect(above.guids.sorted() == ["MSG-0004", "MSG-0005", "MSG-0006"])
      // THE ASSERTION THE BUG WOULD HAVE FAILED: the total counts the filtered set, not
      // the database.
      #expect(above.total == 3)

      let window = try await page(fixture, [.rowIDGreaterThan(3), .rowIDAtMost(5)])
      #expect(window.guids.sorted() == ["MSG-0004", "MSG-0005"])
      #expect(window.total == 2)

      // A window past the end is empty, which is the condition that ENDS the client's
      // paging loop. Never reaching it is what turned a delta into a full re-sync.
      let beyond = try await page(fixture, [.rowIDGreaterThan(9_999)])
      #expect(beyond.guids.isEmpty)
      #expect(beyond.total == 0)
    }
  }

  @Test("is_from_me")
  func fromMe() async throws {
    try await withFixture { fixture in
      let mine = try await page(fixture, [.isFromMe(true)])
      #expect(mine.guids.sorted() == ["MSG-0002", "MSG-0004", "MSG-0005"])
      #expect(mine.total == 3)
      #expect(try await page(fixture, [.isFromMe(false)]).total == 3)
    }
  }

  @Test("text search matches the column, case-insensitively")
  func textLike() async throws {
    try await withFixture { fixture in
      let result = try await page(fixture, [.textLike("%GROUP%")])
      #expect(result.guids.sorted() == ["MSG-0004", "MSG-0005"])
      #expect(result.total == 2)
    }
  }

  @Test("a literal substring matches its characters, case-insensitively, and nothing wider")
  func textContains() async throws {
    try await withFixture { fixture in
      let base = Date(timeIntervalSince1970: 1_700_000_000)
      for (index, text) in [
        "Saturday is 50% off", "only 500 left", "the file_name field", "the file name field",
        "a back\\slash", "backslash",
      ].enumerated() {
        try await fixture.insertMessage(
          guid: "LITERAL-\(index)", text: text, at: base.addingTimeInterval(Double(index)))
      }

      // The control: as a pattern, `%` and `_` are wildcards and both rows of each pair match.
      #expect(try await page(fixture, [.textLike("%50%%")]).total == 2)
      #expect(try await page(fixture, [.textLike("%file_name%")]).total == 2)

      let percent = try await page(fixture, [.textContains("50%")])
      #expect(percent.guids == ["LITERAL-0"])
      #expect(percent.total == 1)

      let underscore = try await page(fixture, [.textContains("FILE_NAME")])
      #expect(underscore.guids == ["LITERAL-2"])
      #expect(underscore.total == 1)

      // The escape character is escaped too, or it would escape the `s` after it.
      let backslash = try await page(fixture, [.textContains("K\\S")])
      #expect(backslash.guids == ["LITERAL-4"])
      #expect(backslash.total == 1)

      // An ordinary word still finds what `%word%` finds.
      let word = try await page(fixture, [.textContains("GROUP")])
      #expect(word.guids.sorted() == ["MSG-0004", "MSG-0005"])
      #expect(word.total == 2)
    }
  }

  @Test("a guid list, and an empty one")
  func guidIn() async throws {
    try await withFixture { fixture in
      let result = try await page(fixture, [.guidIn(["MSG-0001", "MSG-0006"])])
      #expect(result.guids.sorted() == ["MSG-0001", "MSG-0006"])
      #expect(result.total == 2)

      // AN EMPTY LIST MATCHES NOTHING. `IN ()` is not valid SQLite, so the condition has to
      // be written as a constant false; dropping it instead would answer "hydrate these
      // zero messages" with every message in the database.
      let none = try await page(fixture, [.guidIn([])])
      #expect(none.guids.isEmpty)
      #expect(none.total == 0)

      // Above the bound-parameter chunk ceiling, `.guidIn` switches to `json_each` so a
      // large client-supplied list never exceeds `SQLITE_MAX_VARIABLE_NUMBER`.
      let large =
        (0..<600).map { "SYNTHETIC-GUID-\($0)" } + ["MSG-0001", "MSG-0006", #"QUOTE-"-\-GUID"#]
      let largeResult = try await page(fixture, [.guidIn(large)])
      #expect(largeResult.guids.sorted() == ["MSG-0001", "MSG-0006"])
      #expect(largeResult.total == 2)
    }
  }

  @Test("a chat guid, resolved by the service it names")
  func chatGUID() async throws {
    try await withFixture { fixture in
      let byExactGUID = try await page(
        fixture, [.chatGUID(ChatDatabaseFixture.chatGUID(ChatDatabaseFixture.aliceAddress))])
      #expect(byExactGUID.guids.sorted() == ["MSG-0001", "MSG-0002", "MSG-0003"])
      #expect(byExactGUID.total == 3)

      // A PREFIX THAT NAMES NO SERVICE still matches. macOS 26 rewrote every prefix to
      // `any`, so a client holding that spelling must not silently get an empty page. See
      // `ChatGUID`, and rule 3 in the root AGENTS.md.
      let byAnyPrefix = try await page(
        fixture, [.chatGUID("any;-;\(ChatDatabaseFixture.aliceAddress)")])
      #expect(byAnyPrefix.guids.sorted() == ["MSG-0001", "MSG-0002", "MSG-0003"])
      #expect(byAnyPrefix.total == 3)

      // A prefix that names ANOTHER service is a different conversation on this database,
      // which keeps one row per service, and alice has no SMS one: nothing, not her
      // iMessage chat. `RequestedServiceReadTests` drives the twin-row case.
      let bySMSPrefix = try await page(
        fixture, [.chatGUID("SMS;-;\(ChatDatabaseFixture.aliceAddress)")])
      #expect(bySMSPrefix.guids.isEmpty)
      #expect(bySMSPrefix.total == 0)
    }
  }

  @Test("a handle address")
  func handleAddress() async throws {
    try await withFixture { fixture in
      let result = try await page(fixture, [.handleAddress(ChatDatabaseFixture.carolAddress)])
      #expect(result.guids == ["MSG-0006"])
      #expect(result.total == 1)
    }
  }

  @Test("in any of several chats, and an empty list is no chat rather than every chat")
  func inChats() async throws {
    try await withFixture { fixture in
      let direct = "iMessage;-;\(ChatDatabaseFixture.aliceAddress)"
      let one = try await page(fixture, [.chatGUID(direct)])
      #expect(!one.guids.isEmpty)
      let same = try await page(fixture, [.inChats([direct])])
      #expect(same.guids == one.guids)
      #expect(same.total == one.total)
      let withUnknown = try await page(fixture, [.inChats([direct, "iMessage;-;nobody"])])
      #expect(withUnknown.guids == one.guids)
      let none = try await page(fixture, [.inChats([])])
      #expect(none.guids.isEmpty)
      #expect(none.total == 0)
    }
  }

  @Test("sent by: only what the address sent, and an empty list is nobody")
  func sentBy() async throws {
    try await withFixture { fixture in
      let sent = try await page(fixture, [.sentBy([ChatDatabaseFixture.aliceAddress])])
      let theirs = try await page(
        fixture, [.handleAddress(ChatDatabaseFixture.aliceAddress), .isFromMe(false)])
      #expect(!sent.guids.isEmpty)
      #expect(sent.guids == theirs.guids)
      #expect(sent.total == sent.guids.count)
      #expect(try await page(fixture, [.sentBy([])]).guids.isEmpty)
    }
  }

  @Test("unread incoming: by `is_read`, and never a message from me")
  func unreadIncoming() async throws {
    try await withFixture { fixture in
      // The fixture seeds every message with `is_read` 0, the three from me included, and
      // `date_read` set on two of them: the condition must read `is_read`, and must leave out
      // what I sent whatever its `is_read` says.
      let before = try await page(fixture, [.unreadIncoming])
      #expect(before.guids.sorted() == ["MSG-0001", "MSG-0003", "MSG-0006"])
      #expect(before.total == 3)

      try await fixture.markRead(guid: "MSG-0001", at: Date(timeIntervalSince1970: 1_700_000_000))
      let after = try await page(fixture, [.unreadIncoming])
      #expect(after.guids.sorted() == ["MSG-0003", "MSG-0006"])
      #expect(after.total == 2)

      // With the catch-up tool's other conditions: in a chat, and not a reaction.
      let recent = try await page(fixture, [.notAssociated, .unreadIncoming], requiresChat: true)
      #expect(recent.guids.sorted() == ["MSG-0003", "MSG-0006"])
      #expect(recent.total == 2)
    }
  }

  @Test("filters compose, and compose with the query's own conditions")
  func composition() async throws {
    try await withFixture { fixture in
      // Two filters are ANDed, as the reference brackets them.
      let both = try await page(fixture, [.rowIDGreaterThan(3), .isFromMe(true)])
      #expect(both.guids.sorted() == ["MSG-0004", "MSG-0005"])
      #expect(both.total == 2)

      // And they narrow `requiresChat`, which is the query's own predicate rather than a
      // filter: the listing and the count have to agree about both at once, which is the
      // whole reason they share one `MessageQueryPlan`.
      let withChats = try await page(fixture, [.isFromMe(true)], requiresChat: true)
      #expect(withChats.total == 3)
    }
  }

  @Test("a message in several chats is counted once")
  func noDuplicateRowsFromTheChatFilter() async throws {
    try await withFixture { fixture in
      // The chat filter is an EXISTS subquery, not a join, so a message belonging to more
      // than one chat cannot appear twice or inflate the total. A join here would need a
      // DISTINCT on every query to stay correct.
      try await fixture.addMessageToSecondChat(guid: "MSG-0001")
      let result = try await page(
        fixture, [.chatGUID(ChatDatabaseFixture.chatGUID("chat900001", service: "iMessage"))])
      #expect(result.guids.filter { $0 == "MSG-0001" }.count == 1)
      #expect(result.total == result.guids.count)
    }
  }
}
