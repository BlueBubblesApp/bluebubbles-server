//  ReadOnlyDatabase
//  A database handle that CANNOT be written to, by construction.
//
//  chat.db belongs to Messages.app. Corrupting a user's message history is unrecoverable,
//  and Messages is an actively-writing second process the whole time we are reading.
//
//  The guarantee here is structural rather than a flag, because a flag can be dropped,
//  overridden or forgotten in a new code path and nothing catches it until a user's history
//  is corrupted. This type exposes no write API at all: no write, no execute, no migrator,
//  so a write does not compile.
//
//  See `docs/agents/database.md`.

import BBCore
import Foundation
import GRDB
import Logging

package struct ReadOnlyDatabase: Sendable {

  /// Deliberately private. Handing out the reader would hand out its `write`.
  ///
  /// Two CONCRETE cases rather than `any DatabaseReader`, and that is not a style choice.
  /// Through the existential, `read` resolves against the protocol's requirement instead of
  /// `DatabaseQueue`'s own overload set: the same trap `AppDatabase` documents, where a
  /// closure returning non-`Sendable` statement storage picks a different overload than the
  /// author intended. Here it did more than block: the whole test bundle died with SIGBUS,
  /// reproducibly, and only in a full run. Switching on a concrete case keeps every call the
  /// same one it has always been.
  private enum Reader {
    case single(DatabaseQueue)
    case pooled(DatabasePool)
  }

  /// What `read` runs on: every API request, and everything else that is not watching.
  private let reader: Reader

  /// The connection reserved for watching the file for change, in both shapes, when the
  /// opener asked for one (`watchesForChanges`). Nil otherwise.
  ///
  /// Two reasons for it, and either alone would be enough. SQLite's `data_version` is only
  /// meaningful when the same connection asks twice, and a pool hands `read` whichever
  /// reader is free. And the change detector ticks twice a second: on the connection every
  /// request also reads through, a tick queues behind whatever a client asked for, so one
  /// slow request delays every new-message event by however long it takes. With one reader
  /// by default, that was the default. Kept to the detector's own statements, which are
  /// narrow seeks, so nothing a client sends can hold it.
  ///
  /// **Opt-in, because only `chat.db` is watched.** The sticker store and the call log are
  /// read on request and never ticked, and each SQLite connection is a file handle, a page
  /// cache and lock state of its own: a second connection on every handle was paid for a
  /// watcher that does not exist.
  private let watch: DatabaseQueue?
  private let logger = Logger(label: "bluebubbles.db.readonly")

  package let path: String

  /// Opens read-only.
  ///
  /// `immutable` is deliberately NOT set. It promises SQLite the file cannot change, which
  /// is false while Messages is running, and produces stale reads or corruption. We need
  /// live WAL content, which means accepting the cost of a normal read-only open.
  ///
  /// - Parameter maximumReaders: How many `read`s may be in flight at once. **One by
  ///   default, which is a single `DatabaseQueue`.** Anything greater opens a `DatabasePool`
  ///   instead. With `watchesForChanges`, either way there is one more connection, the watch
  ///   connection, which only the change detector reads through; see
  ///   `readOnWatchConnection(_:)`.
  ///
  ///   `Tests/BBIMessageTests/ReadConcurrencyBenchmark.swift` measures it on the Mac it runs on.
  ///   One connection's throughput does NOT move between one concurrent reader and sixteen,
  ///   because every read serializes through it. Four readers serve nearly four times as much,
  ///   for a few megabytes.
  ///
  ///   A read-only pool does NOT require WAL: it opens and gives real concurrency against a
  ///   rollback-journal file too. What both shapes DO require is that a WAL database have its
  ///   `-shm` file, which exists only while a writer holds it; without one, neither can open.
  ///   For chat.db that means "while Messages.app is running", which is when this server
  ///   reads it.
  /// Called with every statement this database executes.
  ///
  /// For tests that assert a page costs a bounded NUMBER of queries rather than a bounded
  /// time. A page of messages that runs three statements per ROW passes every other
  /// assertion: the answers are right and the tests are fast, because the fixture has seven
  /// messages. Counting statements is the only shape of test that notices.
  package typealias StatementObserver = @Sendable (String) -> Void

  /// - Parameter watchesForChanges: whether to open the watch connection. True only for a
  ///   database a change detector ticks against, which is `chat.db`. Without it, a single
  ///   connection answers `changeToken()` and `readOnWatchConnection(_:)` itself, where
  ///   `data_version` is still comparable, and a pool refuses both with
  ///   `ReadOnlyDatabaseError.notWatched`, because on a pool it is not.
  /// - Parameter observingStatements: nil everywhere but a test. GRDB's tracing costs a
  ///   closure call and a string per statement, and nothing in the server reads it.
  package init(
    path: String, maximumReaders: Int = 1, watchesForChanges: Bool = false,
    observingStatements: StatementObserver? = nil
  ) throws {
    var configuration = Configuration()
    configuration.readonly = true
    if let observingStatements {
      configuration.prepareDatabase { db in
        db.trace { observingStatements("\($0)") }
      }
    }
    configuration.maximumReaderCount = max(1, maximumReaders)
    // WAIT for a lock rather than failing on it. GRDB's default is `.immediateError`, so a
    // read that lands while the writer holds the database throws "database is locked":
    // and the writer here is Messages.app, which we do not control and cannot ask to
    // pause. chat.db is normally in WAL mode, where readers do not block, but a checkpoint
    // still takes a brief exclusive lock; two seconds is far longer than one needs and far
    // shorter than any request timeout.
    configuration.busyMode = .timeout(2)

    self.path = path

    // A pool that cannot open FALLS BACK to one connection rather than failing.
    //
    // Defense rather than a fix for a known case: no trigger has been reproduced. A pool was
    // expected to refuse a rollback-journal database and does not, and the one failure that
    // WAS found (a WAL database with no `-shm`) takes the single connection down with it,
    // so the fallback does not help there. It is kept because the cost is one `try?` and the
    // thing it protects is the user's entire message history: raising a performance setting
    // must not be able to remove the read path. If a trigger is ever found, it belongs in the
    // benchmark as a test.
    var single = configuration
    single.maximumReaderCount = 1
    var pool: DatabasePool?
    if maximumReaders > 1 {
      do {
        pool = try DatabasePool(path: path, configuration: configuration)
      } catch {
        // `ServerComposition` logs the reader count it ended up with; this is the reason.
        logger.warning(
          "Could not open a reader pool; falling back to one connection",
          metadata: [
            "requestedReaders": .stringConvertible(maximumReaders),
            "error": .string(String(describing: error)),
          ])
      }
    }
    do {
      if let pool {
        self.reader = .pooled(pool)
        self.readerCount = maximumReaders
      } else {
        self.reader = .single(try DatabaseQueue(path: path, configuration: single))
        self.readerCount = 1
      }
      self.watch =
        watchesForChanges ? try DatabaseQueue(path: path, configuration: single) : nil
    } catch {
      throw Self.openFailure(error, path: path)
    }
  }

  /// What an open that failed was about, in the cases worth naming.
  ///
  /// SQLite says "unable to open database file" for a file that is not there AND for one the
  /// process may not read, and the second is the one a person can fix: Full Disk Access.
  /// `stat` tells them apart without opening anything, because TCC refuses it the same way it
  /// refuses the open (`EPERM`), while a missing file is `ENOENT`. Anything else is passed on
  /// as SQLite said it.
  static func openFailure(_ error: any Error, path: String) -> any Error {
    var info = stat()
    guard stat(path, &info) != 0 else {
      // There, and plain file permissions say it cannot be read.
      return access(path, R_OK) == 0 ? error : ReadOnlyDatabaseError.permissionDenied(path: path)
    }
    switch errno {
    case ENOENT: return ReadOnlyDatabaseError.notFound(path: path)
    case EPERM, EACCES: return ReadOnlyDatabaseError.permissionDenied(path: path)
    default: return error
    }
  }

  /// SQLite's commit counter for this file, as one connection sees it.
  ///
  /// `PRAGMA data_version` changes whenever ANOTHER connection commits (Messages.app, in
  /// chat.db's case) and reads the WAL index out of shared memory, so it costs microseconds
  /// and no disk I/O. Two equal answers mean nothing was committed in between; the value
  /// itself is opaque and is only ever compared. The change detector uses it to know whether
  /// a query is worth running without depending on file-system events being delivered.
  ///
  /// Always asked on the watch connection: on a different one the numbers are not comparable.
  package func changeToken() async throws -> Int {
    try await readOnWatchConnection { db in
      try Int.fetchOne(db, sql: "PRAGMA data_version") ?? 0
    }
  }

  /// How many readers `read` actually opened with, which is not always what was asked for:
  /// see `init`. Callers log it rather than the request, so a silent fallback is visible.
  /// The watch connection, when there is one, is in addition to these.
  package let readerCount: Int

  /// Whether this handle opened the watch connection; see `watchesForChanges`.
  package var watchesForChanges: Bool { watch != nil }

  /// A read on the connection reserved for watching the file, for the change detector.
  ///
  /// Not for anything a request asks: the point of the connection is that a request cannot
  /// hold it. BBIMessage's `ChangeFeed` and `SearchFeed` are where its statements live. A
  /// statement here is paid on every tick, so it is a seek or a narrow page, never a scan.
  ///
  /// On a handle opened without `watchesForChanges`, a single connection answers itself, and a
  /// pool throws `ReadOnlyDatabaseError.notWatched` rather than answer from whichever reader
  /// is free.
  package func readOnWatchConnection<T: Sendable>(
    _ block: @Sendable (Database) throws -> T
  ) async throws -> T {
    if let watch { return try await watch.read(block) }
    switch reader {
    case .single(let queue): return try await queue.read(block)
    case .pooled: throw ReadOnlyDatabaseError.notWatched(path: path)
    }
  }

  /// The only way in. Note there is no `write` counterpart, and no way to obtain the
  /// underlying reader.
  package func read<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
    switch reader {
    case .single(let queue): try await queue.read(block)
    case .pooled(let pool): try await pool.read(block)
    }
  }

  // MARK: - Introspection

  /// Columns present on a table, for the schema profile.
  ///
  /// Necessary because Apple's schema changes per release in both directions: Sonoma adds
  /// six message columns, Sequoia adds six more AND removes a table Sonoma had.
  package func columns(of table: String) async throws -> Set<String> {
    let quoted = "\"\(table.replacingOccurrences(of: "\"", with: "\"\""))\""
    return try await read { db in
      let rows = try Row.fetchAll(db, sql: "PRAGMA table_info(\(quoted))")
      return Set(rows.compactMap { $0["name"] as String? })
    }
  }

  package func tables() async throws -> Set<String> {
    try await read { db in
      let rows = try Row.fetchAll(
        db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'"
      )
      return Set(rows.compactMap { $0["name"] as String? })
    }
  }

  /// Returns the query plan of a statement and its arguments.
  ///
  /// For tests: nothing in the server asks for a plan. The suites that build a statement
  /// themselves plan it here (`ChangeDetectorTests`, `ChatJoinHoldTests`). `QueryPlanTests`,
  /// which plans every statement the readers run, records them as text without their
  /// arguments and plans them unbound through `read` instead.
  package func explainQueryPlan(
    sql: String,
    arguments: StatementArguments = StatementArguments()
  ) async throws -> [String] {
    try await read { db in
      let rows = try Row.fetchAll(
        db, sql: "EXPLAIN QUERY PLAN \(sql)", arguments: arguments
      )
      return rows.compactMap { $0["detail"] as String? }
    }
  }
}

package enum ReadOnlyDatabaseError: BBError, Equatable {
  case notFound(path: String)
  /// Opening succeeded but reading did not: almost always missing Full Disk Access,
  /// which is worth naming explicitly since the generic SQLite error is unhelpful.
  case permissionDenied(path: String)
  case tableMissing(String)
  /// A watch read asked of a pool opened without the watch connection, where the commit
  /// counter would come from whichever reader was free.
  case notWatched(path: String)
}

extension ReadOnlyDatabaseError {
  package var code: String {
    switch self {
    case .notFound: "database.not_found"
    case .permissionDenied: "database.permission_denied"
    case .tableMissing: "database.table_missing"
    case .notWatched: "database.not_watched"
    }
  }

  package var domain: Subsystem { .storage }

  package var title: String {
    switch self {
    case .permissionDenied: "This server cannot read the message database"
    default: "A database could not be opened"
    }
  }

  package var body: String {
    switch self {
    case .notFound(let path): "There is no database at \(path)."
    case .permissionDenied(let path):
      "\(path) exists but could not be read. Granting this server Full Disk Access in "
        + "System Settings is what fixes it."
    case .tableMissing(let table):
      "The database has no \(table) table, so this version of macOS may not be supported yet."
    case .notWatched(let path):
      "\(path) was opened with several readers and no watch connection, so it cannot say "
        + "whether it changed."
    }
  }
}
