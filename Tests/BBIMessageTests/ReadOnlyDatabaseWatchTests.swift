//  ReadOnlyDatabaseWatchTests
//  The watch connection is opened only by a database that asks for one.
//
//  Only chat.db is ticked by a change detector, so only chat.db needs a second connection set
//  aside for the commit counter. The sticker store and the call log are read on request, and a
//  watch connection on each was a file handle and a page cache nothing read through. These
//  count the descriptors this process holds on the database file, which is what a connection
//  costs and what an implementation detail cannot fake, and pin what a handle without one
//  answers when it is asked anyway.

import BBPersistence
import Darwin
import Foundation
import Testing

@Suite("The watch connection is opt-in")
struct ReadOnlyDatabaseWatchTests {

  @Test("A database opened without watching holds one connection, and with it two")
  func onlyAWatchedDatabaseOpensTheSecondConnection() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let before = try Self.descriptors(on: fixture.path)

    let unwatched = try ReadOnlyDatabase(path: fixture.path)
    #expect(!unwatched.watchesForChanges)
    #expect(try Self.descriptors(on: fixture.path) - before == 1)

    let watched = try ReadOnlyDatabase(path: fixture.path, watchesForChanges: true)
    #expect(watched.watchesForChanges)
    #expect(try Self.descriptors(on: fixture.path) - before == 1 + 2)
    withExtendedLifetime((unwatched, watched)) {}
  }

  @Test("One connection without a watch answers the commit counter itself")
  func singleConnectionAnswersTheChangeToken() async throws {
    // `data_version` is comparable on the connection that asked before, and a single reader
    // is always that connection, so the answer is still a true one.
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let database = try ReadOnlyDatabase(path: fixture.path)

    let first = try await database.changeToken()
    #expect(try await database.changeToken() == first, "a token moved with no commit")
    try await fixture.insertMessage(
      guid: "UNWATCHED-TOKEN", at: Date(timeIntervalSince1970: 1_700_020_000))
    #expect(try await database.changeToken() != first, "a commit did not move the token")
  }

  @Test("A pool without a watch refuses the commit counter rather than guess")
  func poolWithoutAWatchRefuses() async throws {
    // On a pool the question would land on whichever reader was free, and two readers'
    // counters are not comparable: an answer would invent or miss commits.
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let database = try ReadOnlyDatabase(path: fixture.path, maximumReaders: 2)
    #expect(database.readerCount == 2)

    await #expect(throws: ReadOnlyDatabaseError.notWatched(path: fixture.path)) {
      _ = try await database.changeToken()
    }
  }

  /// How many descriptors this process holds open on the file at `path` itself, its `-wal`
  /// and `-shm` companions excluded.
  private static func descriptors(on path: String) throws -> Int {
    let wanted = try #require(
      realpath(path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
      })
    let process = getpid()
    let bytes = proc_pidinfo(process, PROC_PIDLISTFDS, 0, nil, 0)
    try #require(bytes > 0)
    var entries = [proc_fdinfo](
      repeating: proc_fdinfo(), count: Int(bytes) / MemoryLayout<proc_fdinfo>.stride + 16)
    let filled = entries.withUnsafeMutableBytes { buffer in
      proc_pidinfo(process, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
    }
    try #require(filled > 0)
    var count = 0
    for entry in entries.prefix(Int(filled) / MemoryLayout<proc_fdinfo>.stride)
    where entry.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
      var info = vnode_fdinfowithpath()
      let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
      guard proc_pidfdinfo(process, entry.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size
      else { continue }
      let opened = withUnsafeBytes(of: info.pvip.vip_path) { raw in
        String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
      }
      if opened == wanted { count += 1 }
    }
    return count
  }
}
