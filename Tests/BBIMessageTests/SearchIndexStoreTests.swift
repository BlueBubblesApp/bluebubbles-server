//  SearchIndexStoreTests
//  The index file's lifecycle, and the three properties `docs/SEARCH.md` promises a user.
//
//  Two of those promises are the reason this feature is allowed to exist at all, so they are
//  asserted rather than described: turning it off leaves nothing on disk, and the file cannot
//  be read by anything that happens to be running as this user.
//
//  The third — that it cannot stop the server — is structural rather than testable here: the
//  store is not a `SchemaContributor`, so `AppDatabase.open` never touches it.
//  `SchemaContributionTests.freshDatabaseIsComplete` is where that stays true, because a
//  `message_search` table appearing in `app.db` would show up there.

import BBCore
import BBIMessage
import Foundation
import GRDB
import Testing

@Suite("Search index store")
struct SearchIndexStoreTests {

  /// A store in a directory of its own, removed with the test.
  private func temporaryStore() -> (SearchIndexStore, URL) {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-search-\(UUID().uuidString)", isDirectory: true)
    let url = root.appendingPathComponent("search-index.db")
    return (SearchIndexStore(url: url), root)
  }

  /// The row ids a raw FTS5 expression matches, read through a connection of the test's own.
  ///
  /// A second connection rather than the store's, because the store's never leaves its
  /// actor: what a test inspects here is the FILE, which is also what a user's disk holds.
  private func match(_ store: SearchIndexStore, _ expression: String) async throws -> [Int64] {
    let queue = try DatabaseQueue(path: store.fileURL.path)
    defer { try? queue.close() }
    return try await queue.read { db in
      try Int64.fetchAll(
        db, sql: "SELECT rowid FROM message_search WHERE message_search MATCH ? ORDER BY rowid",
        arguments: [expression])
    }
  }

  private func text(_ rowID: Int64, _ words: String) -> SearchFeed.SearchableText {
    SearchFeed.SearchableText(rowID: rowID, text: words)
  }

  // MARK: Creating

  @Test("Opening creates the index, and opening again reuses it")
  func opensAndCreates() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let first = try await store.open()
    #expect(first == .available)
    #expect(await store.exists)

    // Idempotent: a second open must not rebuild, which would throw away a backfill.
    try await store.setBackfillCursor(4182)
    #expect(try await store.open() == .available)
    #expect(try await store.backfillCursor() == 4182)
  }

  @Test("The table is contentless, and deletes work without the original text")
  func tableIsContentlessAndDeletable() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(1, "dinner at eight"), text(2, "breakfast tomorrow")])
    #expect(try await match(store, "dinner") == [1])

    // The whole reason `contentless_delete=1` is on: an edited message has to lose its old
    // tokens, and a plain contentless table refuses `DELETE` outright.
    try await store.remove(rowIDs: [1])
    #expect(try await match(store, "dinner").isEmpty)
    #expect(try await store.indexedRowIDs(from: 1, through: 10) == [2])
  }

  @Test("Indexing a row again replaces its words rather than adding to them")
  func indexingReplaces() async throws {
    // The edit case, and the reason every write is DELETE-then-INSERT: a bare insert of the
    // new wording would leave the old words matching beside it.
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(4182, "the original wording")])
    try await store.index([text(4182, "the corrected wording")])
    #expect(try await match(store, "original").isEmpty)
    #expect(try await match(store, "corrected") == [4182])
  }

  @Test("Re-indexing removes a row that came back with no words, and rewrites the rest")
  func reindexRemovesAbsentRows() async throws {
    // `searchableText(rowIDs:)` leaves out a row with nothing to say, an unsend. Absent is
    // the instruction to remove it; it must not be read as "leave it alone".
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(1, "kept words"), text(2, "retracted words")])
    try await store.reindex(rowIDs: [1, 2], from: [text(1, "edited words")])
    #expect(try await match(store, "words") == [1])
    #expect(try await match(store, "edited") == [1])
    #expect(try await match(store, "retracted").isEmpty)
  }

  @Test("Every write refuses once the store is closed, rather than landing on a closed file")
  func writesAfterCloseRefuse() async throws {
    // The reason the queue never leaves the actor: a handle taken before `destroy()` would
    // have outlived it. Through the actor there is no handle to outlive anything.
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()
    try await store.destroy()

    await #expect(throws: SearchIndexError.notOpen) {
      try await store.index([text(1, "late write")])
    }
    await #expect(throws: SearchIndexError.notOpen) { try await store.remove(rowIDs: [1]) }
    #expect(!(await store.exists), "a refused write must not have recreated the file")
  }

  @Test("The tokenizer folds accents, so `cafe` finds `café`")
  func tokenizerFoldsDiacritics() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(7, "meet at the café")])
    #expect(try await match(store, "cafe") == [7])
  }

  @Test("`detail=none` is in force: the index cannot answer a phrase query")
  func phraseQueriesAreUnsupported() async throws {
    // Not a limitation being worked around — it is the POINT. Token positions are what make
    // an index reconstructable back into sentences, and their absence is what lets the
    // onboarding copy say "a word list, not your conversations". If this test ever starts
    // passing a phrase query, the privacy claim in `docs/SEARCH.md` has quietly stopped
    // being true.
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(1, "see you tomorrow")])

    await #expect(throws: (any Error).self) {
      try await match(store, "\"see you\"")
    }
  }

  // MARK: The promises

  @Test("Turning it off leaves nothing on disk")
  func destroyRemovesEverything() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    try await store.index([text(1, "something private")])

    try await store.destroy()
    #expect(!(await store.exists))
    // The sidecars too: a `-wal` left behind holds the tokens of whatever was written last,
    // which is exactly the residue `destroy` exists to remove.
    for suffix in ["-wal", "-shm"] {
      #expect(!FileManager.default.fileExists(atPath: store.fileURL.path + suffix))
    }
  }

  @Test("The index file is not readable by anything else running as this user")
  func fileIsNotWorldReadable() async throws {
    // `app.db` sits at 0644 in a 0755 directory, and the source this is derived from —
    // `chat.db` — is behind TCC. The file mode is the only thing standing between this
    // index and any process running as this user, so it is asserted.
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()

    let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
    let mode = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    #expect(mode & 0o077 == 0, "index mode is \(String(mode, radix: 8)), expected 0600")

    let directory = try FileManager.default.attributesOfItem(atPath: root.path)
    let directoryMode = (directory[.posixPermissions] as? NSNumber)?.intValue ?? 0
    #expect(
      directoryMode & 0o077 == 0,
      "directory mode is \(String(directoryMode, radix: 8)), expected 0700")
  }

  // MARK: Rebuilding

  @Test("An index built by a different schema version is rebuilt, not read")
  func schemaVersionMismatchRebuilds() async throws {
    // A tokenizer change makes an existing index disagree with the queries run against it,
    // silently. Rebuilding costs seconds; reading it would cost correctness.
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()
    try await store.setBackfillCursor(9999)
    try await store.setBackfillComplete(true)
    try await store.close()

    // Stand in for "built by a future version".
    let queue = try DatabaseQueue(path: store.fileURL.path)
    try await queue.write { db in
      try db.execute(sql: "UPDATE search_state SET schema_version = ?", arguments: [99])
    }
    try queue.close()

    #expect(try await store.open() == .available)
    #expect(try await store.backfillCursor() == 0, "a rebuild starts from nothing")
    #expect(try await store.isBackfillComplete() == false)
  }

  @Test("State survives a close and reopen")
  func stateIsDurable() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()
    try await store.setBackfillCursor(1234)
    try await store.setIndexedCount(56)
    try await store.setBackfillComplete(true)
    try await store.close()

    let reopened = SearchIndexStore(url: store.fileURL)
    try await reopened.open()
    #expect(try await reopened.backfillCursor() == 1234)
    #expect(try await reopened.indexedCount() == 56)
    #expect(try await reopened.isBackfillComplete())
  }

  @Test("Reading before opening refuses rather than opening implicitly")
  func readingBeforeOpenThrows() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    await #expect(throws: SearchIndexError.notOpen) {
      _ = try await store.backfillCursor()
    }
    #expect(!(await store.exists), "a refused read must not have created a file")
  }

  @Test("recordBackfillProgress advances cursor and accumulates indexedCount together")
  func recordBackfillProgressIsAtomic() async throws {
    let (store, root) = temporaryStore()
    defer { try? FileManager.default.removeItem(at: root) }
    try await store.open()
    try await store.recordBackfillProgress(cursor: 100, added: 42)
    try await store.recordBackfillProgress(cursor: 250, added: 18)

    #expect(try await store.backfillCursor() == 250)
    #expect(try await store.indexedCount() == 60)
  }
}
