//  ContactIndexCacheTests
//  The lookup cache must never outlive a write it predates.
//
//  `ContactIndex` is an actor, and actors are reentrant: a lookup suspended in its database
//  read lets a write commit underneath it. What that lookup then holds is the answer from
//  before the write, and caching it would serve it for the whole TTL. These drive exactly that
//  interleaving, deterministically, through the hook `findContact(address:)` calls between
//  resolving and caching: the write is committed while the lookup is parked there, so nothing
//  depends on a scheduler or a sleep.

import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBContacts

@Suite("The contact lookup cache")
struct ContactIndexCacheTests {

  private func seeded() async throws -> ContactIndex {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    let index = ContactIndex(database: database)
    try await index.upsert([
      ContactRecord(
        id: "macos:one", source: .macOS, firstName: "Before", phoneNumbers: ["+12025550143"])
    ])
    return index
  }

  /// A one-shot pair of signals: the lookup says it has resolved, then waits to be let go.
  private final class Gate: Sendable {
    let (reached, reachedContinuation) = AsyncStream<Void>.makeStream()
    let (released, releaseContinuation) = AsyncStream<Void>.makeStream()

    /// What the lookup runs between resolving and caching.
    func park() async {
      reachedContinuation.yield()
      reachedContinuation.finish()
      for await _ in released { return }
    }

    func waitUntilReached() async {
      for await _ in reached { return }
    }

    func release() {
      releaseContinuation.yield()
      releaseContinuation.finish()
    }
  }

  /// Parks one lookup after it has resolved, runs `write` while it is parked, then lets it go.
  /// Returns what the parked lookup answered.
  private func lookUp(
    _ address: String, in index: ContactIndex, while write: () async throws -> Void
  ) async throws -> ContactRecord? {
    let gate = Gate()
    await index.setAfterResolving { await gate.park() }
    let parked = Task { try await index.findContact(address: address) }
    await gate.waitUntilReached()
    // Cleared before the release, so the lookups after this one are not parked too.
    await index.setAfterResolving(nil)
    try await write()
    gate.release()
    return try await parked.value
  }

  @Test("A lookup suspended across a rebuild's commit does not cache what it read before it")
  func rebuildDuringLookupIsNotCachedStale() async throws {
    let index = try await seeded()

    let answered = try await lookUp("+12025550143", in: index) {
      let rebuild = try index.beginRebuild(of: .macOS)
      try rebuild.add([
        ContactRecord(
          id: "macos:one", source: .macOS, firstName: "After", phoneNumbers: ["+12025550143"])
      ])
      // No `invalidateCache()` after it: the commit has to be enough on its own.
      try rebuild.commit()
      // Another lookup in the same window, as serialization makes one per handle. It brings
      // the cache up to the new generation, so what keeps the parked answer out is the check
      // the parked lookup makes, not a lazy clear that happens to run later.
      _ = try await index.findContact(address: "+12025550199")
    }

    // What it read was true when it asked, so that is what this caller gets.
    #expect(answered?.firstName == "Before")
    // And nothing after it does.
    #expect(try await index.findContact(address: "+12025550143")?.firstName == "After")
  }

  @Test("A lookup suspended across a targeted write does not cache what it read before it")
  func upsertDuringLookupIsNotCachedStale() async throws {
    let index = try await seeded()

    _ = try await lookUp("+12025550143", in: index) {
      try await index.upsert([
        ContactRecord(
          id: "macos:one", source: .macOS, firstName: "Renamed", phoneNumbers: ["+12025550143"])
      ])
    }

    #expect(try await index.findContact(address: "+12025550143")?.firstName == "Renamed")
  }

  @Test("A cached MISS does not survive a suspended lookup and the contact arriving")
  func missDuringLookupIsNotCachedStale() async throws {
    // The miss is the case worth most: caching "no such contact" is most of the cache's
    // value, and a stale one shows a phone number instead of a name for five minutes.
    let index = try await seeded()

    let answered = try await lookUp("+12025550188", in: index) {
      try await index.upsert([
        ContactRecord(
          id: "macos:two", source: .macOS, firstName: "Arrived", phoneNumbers: ["+12025550188"])
      ])
    }

    #expect(answered == nil)
    #expect(try await index.findContact(address: "+12025550188")?.firstName == "Arrived")
  }

  @Test("A rebuild's commit empties entries cached before it, with nobody asking")
  func commitInvalidatesEarlierEntries() async throws {
    let index = try await seeded()
    #expect(try await index.findContact(address: "+12025550143")?.firstName == "Before")

    let rebuild = try index.beginRebuild(of: .macOS)
    try rebuild.add([
      ContactRecord(
        id: "macos:one", source: .macOS, firstName: "After", phoneNumbers: ["+12025550143"])
    ])
    try rebuild.commit()

    #expect(try await index.findContact(address: "+12025550143")?.firstName == "After")
  }

  @Test("Without a write in between, a lookup is cached")
  func quietLookupIsCached() async throws {
    // The other half: the generation check must not have turned the cache off. Proved by
    // changing the row underneath the index, which a cached answer does not see.
    let queue = try DatabaseQueue()
    let database = AppDatabase(queue: queue)
    try database.migrate(contributors: [ContactsSchema.self])
    let index = ContactIndex(database: database)
    try await index.upsert([
      ContactRecord(
        id: "macos:one", source: .macOS, firstName: "Cached", phoneNumbers: ["+12025550143"])
    ])
    #expect(try await index.findContact(address: "+12025550143")?.firstName == "Cached")

    try await queue.write { db in
      try db.execute(sql: "UPDATE contact SET first_name = 'Underneath' WHERE id = 'macos:one'")
    }
    #expect(try await index.findContact(address: "+12025550143")?.firstName == "Cached")
    await index.invalidateCache()
    #expect(try await index.findContact(address: "+12025550143")?.firstName == "Underneath")
  }
}
