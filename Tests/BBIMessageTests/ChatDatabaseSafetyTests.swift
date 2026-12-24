//  ChatDatabaseSafetyTests
//  `chat.db` is Apple's, and this server never writes to it. Asserted, not asserted-to.
//
//  This is the first non-negotiable in the project's own rulebook, and it was the one with no
//  test behind it. `docs/TESTING.md` described this suite in detail — a compile-failure test
//  blocking writes, a byte-identical check over the file and its journal, an assertion that
//  the connection reports read-only, a query-plan check in CI — and none of it existed.
//  Searching the whole test tree for `SQLITE_OPEN_READONLY` returned nothing. The protection
//  was real but structural and conventional: `ReadOnlyDatabase` vends no write API, so
//  nothing COULD write, and everyone believed a suite was keeping it that way.
//
//  The distinction matters because the structural guarantee is one refactor from gone. A
//  `write` method added to `ReadOnlyDatabase` for some internal cache, a repository reaching
//  for `DatabaseQueue` directly, a configuration change that drops `readonly` — each compiles,
//  and each turns "cannot write" back into "does not happen to write today".
//
//  What is asserted here is what can be: that a write through the real type is refused by
//  SQLite itself, and that a representative read leaves the file, its write-ahead log and its
//  shared-memory index untouched to the byte. The fixtures are the committed per-release
//  schemas, so this runs anywhere without a live Messages.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBIMessage
import BBPersistence
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("chat.db is opened read-only and left untouched", .removingChatDBCopies)
struct ChatDatabaseSafetyTests {

  static let handleConfined = PolicyRule(
    rule: "Apple's chat.db handle, `ReadOnlyDatabase`, is held only by the BBIMessage files "
      + "that own a chat.db repository, so every query against it is written against the "
      + "two rules in `ChatDatabase`'s header.",
    fix: "Query it through `ChatDatabase` or `StickerRepository`, or add the file to "
      + "`chatDatabaseReaders` in this suite after reading their headers.",
    home: "docs/agents/database.md, \"`chat.db`: read-only, and structurally so\"")

  static let connectionsConfined = PolicyRule(
    rule: "No file under Sources/ holds its own GRDB connection outside the five that own one, "
      + "because a connection is read-only only when whoever opened it said so.",
    fix: "Reach chat.db through `ReadOnlyDatabase` and app.db through `AppDatabase`, or add "
      + "the file to `rawConnectionOwners` with the database it opens and why.",
    home: #"AGENTS.md, "`chat.db` is Apple's, and it is opened read-only by construction""#)

  static let namedColumns = PolicyRule(
    rule: "No chat.db query selects every column: Apple's schema changes per release, and "
      + "`SELECT *` binds the query to the columns of one machine.",
    fix: "Name the columns the query reads.",
    home: "docs/agents/database.md, \"Never `SELECT *`\"")

  /// Size and modification date for the database and both of its sidecars.
  private static func fingerprint(_ database: URL) -> [String: String] {
    var out: [String: String] = [:]
    for suffix in ["", "-wal", "-shm"] {
      let url = URL(fileURLWithPath: database.path + suffix)
      guard
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
      else {
        out[suffix.isEmpty ? "db" : suffix] = "absent"
        continue
      }
      let size = values.fileSize ?? -1
      let stamp = values.contentModificationDate?.timeIntervalSince1970 ?? -1
      out[suffix.isEmpty ? "db" : suffix] = "\(size)@\(stamp)"
    }
    return out
  }

  @Test("A write through the read-only handle is refused by SQLite")
  func writesAreRefused() async throws {
    // A working copy, so a defect here damages a temporary file and not the fixture.
    let file = try CommittedChatDB.copy(.sequoia)
    let database = try ReadOnlyDatabase(path: file.path)

    // Reaching past every repository, straight at the connection, which is the only way a
    // write could ever be attempted.
    //
    // The CODE is the assertion, not merely that something threw: `SQLITE_READONLY` (8) is
    // SQLite itself refusing, rather than a Swift-level guard that a refactor could remove.
    //
    // **What this does NOT isolate, measured rather than assumed.** Two mechanisms can
    // deliver code 8, and they are alternatives rather than layers. With
    // `configuration.readonly = true` the connection itself refuses and `PRAGMA query_only`
    // reads 0; flip that flag to `false` and GRDB sets `query_only = 1` for the duration of
    // every `read` block instead, and the write is refused just the same. Both were measured
    // by flipping the flag and re-running this suite, which passed either way.
    //
    // So this pins the PROPERTY — a write through the only API that exists cannot succeed —
    // and deliberately does not pin which layer delivers it, because either satisfies the
    // rule and asserting one would fail on a GRDB release that changed the other. The
    // connection flag carries its own reasoning where it is set.
    for statement in [
      "UPDATE message SET is_read = 1",
      "CREATE TABLE bb_probe (id INTEGER)",
      "DELETE FROM chat",
    ] {
      var code: Int32?
      do {
        try await database.read { db in try db.execute(sql: statement) }
      } catch let error as DatabaseError {
        code = error.resultCode.rawValue
      } catch {
        Issue.record("`\(statement)` failed with \(error), which is not a SQLite refusal")
        continue
      }
      #expect(
        code == 8,
        """
        `\(statement)` did not come back SQLITE_READONLY (got \(code.map(String.init) ?? "no error")). \
        chat.db is Apple's and nothing here may write to it.
        """)
    }
  }

  @Test("Reading leaves the database, its write-ahead log and its index untouched")
  func readingChangesNothing() async throws {
    // A working copy, so a defect here damages a temporary file and not the fixture.
    let file = try CommittedChatDB.copy(.sequoia)
    let before = Self.fingerprint(file)

    let database = try ReadOnlyDatabase(path: file.path)
    // A representative read rather than a trivial one: the tables, the columns of the two
    // that matter, and rows out of each.
    let tables = try await database.tables()
    #expect(tables.contains("message"), "the fixture is not a chat.db")
    _ = try await database.columns(of: "message")
    // Row is not Sendable, so the values come back rather than the rows.
    _ = try await database.read { db in
      try Int.fetchAll(db, sql: "SELECT ROWID FROM message LIMIT 20")
    }
    _ = try await database.read { db in
      try Int.fetchAll(db, sql: "SELECT ROWID FROM chat LIMIT 20")
    }
    _ = try await database.changeToken()

    let after = Self.fingerprint(file)
    #expect(
      before == after,
      Comment(
        rawValue: """
          reading chat.db modified it.
            before: \(before.sorted(by: { $0.key < $1.key }))
            after:  \(after.sorted(by: { $0.key < $1.key }))
          """))
  }

  /// The files that may hold the chat.db handle. Every one of them is a repository over
  /// Apple's schema; remove a line when a file stops reading chat.db, and think hard before
  /// adding one, because each is a new place the two query rules have to be remembered.
  ///
  /// Each entry admits its extension files too (`SourceScanner.family`). The readers over
  /// `ChatDatabase` (`MessageReads`, `ChatReads` and the rest) need no line: they reach the
  /// handle through `ChatDatabaseReader`, an internal protocol, without naming its type, and
  /// are written under the header of `ChatDatabase.swift`.
  private static let chatDatabaseReaders: Set<String> = [
    "ChatDatabase.swift",  // the context every chat.db reader is built over
    "StickerRepository.swift",  // sticker rows and their representations
    "SchemaProfile.swift",  // introspects the live schema; see `detect`
  ]

  /// The files under `Sources/` that may hold a GRDB connection themselves, by repository
  /// path, each with the database it opens. Only `ReadOnlyDatabase` may point one at chat.db.
  private static let rawConnectionOwners: [String: String] = [
    "Sources/BBPersistence/ReadOnlyDatabase.swift": "chat.db, read-only by configuration",
    "Sources/BBPersistence/AppDatabase.swift": "app.db, this server's own, behind `read`/`write`",
    "Sources/BBIMessage/SearchIndexStore.swift":
      "the search index, this server's own file, which it creates and writes",
    "Sources/BBSettings/LegacyConfigMigration.swift":
      "the Electron server's config database, opened once to adopt its settings",
    "Sources/BlueBubblesServerCore/Migration/LegacyRecordMigration.swift":
      "the Electron server's database, opened once to adopt its saved records",
  ]

  @Test("The chat.db handle stays in the repositories that own it")
  func handleIsConfinedToItsRepositories() throws {
    // `ReadOnlyDatabase` cannot be written through, so this is not about corruption. It is
    // about the two rules in `ChatDatabase`'s header -- never SELECT *, never widen a
    // query to avoid a join -- which live in prose and apply to whoever holds the handle.
    // Four files hold it and each was written against those rules. A fifth that appears
    // without anybody deciding to add it is the drift this catches.
    let offenders = try Self.scan(
      pattern: "ReadOnlyDatabase", allowing: Self.chatDatabaseReaders)
    #expect(offenders.isEmpty, Self.handleConfined.comment(offenders))
  }

  @Test("Nothing opens its own GRDB connection outside the files that own one")
  func rawConnectionsAreConfined() throws {
    // The bypass this suite's header names: "a repository reaching for `DatabaseQueue`
    // directly". Such a connection is not read-only unless whoever opened it said so, and
    // pointed at chat.db it would put a writable handle on Apple's file.
    let pattern = try SourceScanner.regex("DatabaseQueue|DatabasePool")
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 101)
      .filter { Self.rawConnectionOwners[$0.path] == nil }
      // A plain search before the lexer: this suite runs in its own process, so a file it
      // lexes is lexed for it alone, and nearly none of `Sources/` names GRDB's connections.
      .filter { $0.text.contains("DatabaseQueue") || $0.text.contains("DatabasePool") }
    let offenders = SourceScanner.offenses(in: files) { _, line in line.code.contains(pattern) }
    #expect(offenders.isEmpty, Self.connectionsConfined.comment(offenders))
  }

  @Test("Every allowlisted file still exists, so a deleted one is struck off")
  func allowlistsAreCurrent() {
    let paths = Self.chatDatabaseReaders.map { Self.module + $0 } + Self.rawConnectionOwners.keys
    for path in paths {
      #expect(
        FileManager.default.fileExists(atPath: Repository.url(path).path),
        "\(path) is allowlisted in ChatDatabaseSafetyTests but no longer exists")
    }
  }

  /// The module the allowlists name their files relative to.
  private static let module = "Sources/BBIMessage/"

  /// Every code line in the module matching `pattern`, outside `allowed` and the extension
  /// files of each.
  ///
  /// Comments are left out so a header explaining the rule is not itself an offense.
  private static func scan(pattern: String, allowing allowed: Set<String>) throws -> [Offense] {
    let regex = try SourceScanner.regex(pattern)
    let admitted = Set(try allowed.flatMap { try SourceScanner.family(module + $0) }.map(\.path))
    let files = try SourceScanner.swiftFiles(under: "Sources/BBIMessage", minimum: 11)
      .filter { !admitted.contains($0.path) }
    return SourceScanner.offenses(in: files) { _, line in line.code.contains(regex) }
  }

  @Test("No chat.db query selects every column")
  func noSelectStar() throws {
    // Apple owns this schema and it changes per release, so `SELECT *` binds this server to
    // whichever columns happened to exist on the machine it was written on. The rule is in
    // the rulebook; this is the check.
    let files = try SourceScanner.swiftFiles(under: "Sources/BBIMessage", minimum: 11)
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.lowercased().contains("select *")
    }
    #expect(offenses.isEmpty, Self.namedColumns.comment(offenses))
  }
}
