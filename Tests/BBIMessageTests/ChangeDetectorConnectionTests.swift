//  ChangeDetectorConnectionTests
//  A request holding chat.db does not hold the change detector.
//
//  Every API read goes through `ReadOnlyDatabase.read`, and with the default of one reader
//  that is one connection. The detector reads through the watch connection instead, so a slow
//  request (a deep page, a search that falls back to `LIKE`) cannot delay a tick, and with it
//  every new-message event. These hold every `read` connection open with a read that does not
//  return until it is released, then tick, and assert the tick found the new message while
//  the read was still held.
//
//  No sleep decides the outcome. The read is released either by the test, after the tick
//  returns, or by a deadline that exists only so a regression fails rather than hangs: a tick
//  that queued behind the held read would otherwise wait for ever.

import BBCore
import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBIMessage

@Suite("The change detector's own connection")
struct ChangeDetectorConnectionTests {

  private static let now = Date(timeIntervalSince1970: 1_700_010_000)

  /// Reads that hold their connection until released, and say when they have it.
  private final class HeldReads: Sendable {
    private let release = DispatchSemaphore(value: 0)
    private let (entered, enteredContinuation) = AsyncStream<Void>.makeStream()
    private let releasedByDeadline = Locked(false)
    private let count: Int
    private let tasks: [Task<Int, any Error>]

    /// Starts `count` reads on `database`, and returns once every one holds a connection.
    static func start(_ count: Int, on database: ReadOnlyDatabase) async -> HeldReads {
      let held = HeldReads(count: count, database: database)
      var reached = 0
      for await _ in held.entered {
        reached += 1
        if reached == count { break }
      }
      return held
    }

    private init(count: Int, database: ReadOnlyDatabase) {
      self.count = count
      let release = self.release
      let continuation = enteredContinuation
      tasks = (0..<count).map { _ in
        Task {
          try await database.read { db in
            // A real statement first, so the connection is genuinely in use, not merely
            // dequeued.
            let rows = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message") ?? 0
            continuation.yield()
            release.wait()
            return rows
          }
        }
      }
    }

    /// Releases the reads after `deadline` unless `finish()` has by then, so a test that
    /// regressed fails instead of hanging.
    func arm(deadline: Duration) -> Task<Void, Never> {
      Task { [self] in
        guard (try? await Task.sleep(for: deadline)) != nil else { return }
        releasedByDeadline.withLock { $0 = true }
        for _ in 0..<count { release.signal() }
      }
    }

    /// Releases the reads and waits for them. True when the deadline had not already.
    func finish(_ deadline: Task<Void, Never>) async throws -> Bool {
      deadline.cancel()
      let heldThroughout = !releasedByDeadline.withLock { $0 }
      if heldThroughout { for _ in 0..<count { release.signal() } }
      for task in tasks { _ = try await task.value }
      return heldThroughout
    }
  }

  /// - Parameter open: the database under test, over the fixture's file.
  private func detectsWhileHeld(
    readers: Int, _ open: (String) throws -> ReadOnlyDatabase
  ) async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let database = try open(fixture.path)
    #expect(database.readerCount == readers)
    let repository = ChatDatabase(database: database, profile: fixture.profile)
    let detector = ChangeDetector(feed: repository.changeFeed, startingFrom: Self.now)
    _ = try await detector.tick(now: Self.now)

    let guid = try await fixture.insertMessage(
      guid: "HELD-READ-0001", at: Self.now.addingTimeInterval(1))

    let held = await HeldReads.start(readers, on: database)
    let deadline = held.arm(deadline: .seconds(20))
    let batch = try await detector.tick(now: Self.now.addingTimeInterval(2))
    let heldThroughout = try await held.finish(deadline)

    #expect(heldThroughout, "the tick waited for a request's read to finish")
    #expect(batch.messages.map(\.message.guid).contains(guid))
  }

  @Test("With one reader, the default, a tick runs while a request holds that reader")
  func singleReader() async throws {
    try await detectsWhileHeld(readers: 1) {
      try ReadOnlyDatabase(path: $0, watchesForChanges: true)
    }
  }

  @Test("With a pool, a tick runs while requests hold every reader in it")
  func pooledReaders() async throws {
    try await detectsWhileHeld(readers: 2) {
      try ReadOnlyDatabase(path: $0, maximumReaders: 2, watchesForChanges: true)
    }
  }

  @Test("The commit counter is asked on one connection, whichever shape `read` has")
  func changeTokenIsStableAcrossShapes() async throws {
    // `data_version` is only comparable on the connection that asked before; on a pool's
    // free reader it would compare numbers from two connections and invent or miss commits.
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    for readers in [1, 3] {
      let database = try ReadOnlyDatabase(
        path: fixture.path, maximumReaders: readers, watchesForChanges: true)
      let before = try await database.changeToken()
      #expect(try await database.changeToken() == before, "a token moved with no commit")
      try await fixture.insertMessage(
        guid: "TOKEN-\(readers)", at: Self.now.addingTimeInterval(Double(readers)))
      #expect(try await database.changeToken() != before, "a commit did not move the token")
    }
  }
}
