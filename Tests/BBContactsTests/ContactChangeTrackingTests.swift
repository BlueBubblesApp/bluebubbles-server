//  ContactChangeTrackingTests
//  `updated_at` as a change marker, the rebuild that writes only what differs, and the list
//  revision derived from both.
//
//  The property under test is mostly an ABSENCE: an address book read again unchanged must
//  write no row, move no timestamp and leave the revision where it was. A behavioral test
//  cannot see that, because a pass that rewrites every row arrives at the same index. So the
//  rebuild tests count row writes per table through GRDB's transaction observer, and the
//  timestamp tests write under explicit, different clocks.

import BBContacts
import BBPersistence
import Foundation
import GRDB
import Testing

/// Counts the rows written to each table, from SQLite's own update hook.
private final class RowWriteCounter: TransactionObserver, @unchecked Sendable {
  private let lock = NSLock()
  private var counts: [String: Int] = [:]

  func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { true }

  func databaseDidChange(with event: DatabaseEvent) {
    lock.lock()
    defer { lock.unlock() }
    counts[event.tableName, default: 0] += 1
  }

  func databaseDidCommit(_ db: Database) {}
  func databaseDidRollback(_ db: Database) {}

  func writes(to table: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return counts[table] ?? 0
  }

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    counts = [:]
  }
}

private struct Fixture {
  let queue: DatabaseQueue
  let database: AppDatabase
  let index: ContactIndex
  let counter = RowWriteCounter()

  init() throws {
    queue = try DatabaseQueue()
    database = AppDatabase(queue: queue)
    try database.migrate(contributors: [ContactsSchema.self])
    index = ContactIndex(database: database)
    queue.add(transactionObserver: counter, extent: .observerLifetime)
  }

  func updatedAt(_ id: String) throws -> Date? {
    try queue.read { db in
      try Date.fetchOne(db, sql: "SELECT updated_at FROM contact WHERE id = ?", arguments: [id])
    }
  }

  /// Replaces the address book with `contacts`, as `reindexAll` does.
  func rebuild(_ contacts: [ContactRecord], now: Date) async throws {
    let rebuild = try index.beginRebuild(of: .macOS)
    try rebuild.add(contacts, now: now)
    try rebuild.commit()
  }
}

private let early = Date(timeIntervalSince1970: 1_800_000_000)
private let later = Date(timeIntervalSince1970: 1_800_000_600)

private func person(_ number: Int, firstName: String? = nil) -> ContactRecord {
  ContactRecord(
    id: "macos:c\(number)", source: .macOS, firstName: firstName ?? "Person\(number)",
    externalID: "c\(number)",
    phoneNumbers: [String(format: "+120255501%02d", number)],
    emailAddresses: ["person\(number)@example.com"])
}

@Suite("updated_at is a change marker")
struct ContactUpdatedAtTests {

  @Test("Writing a contact again unchanged writes no row and keeps its timestamp")
  func unchangedUpsertIsNotAWrite() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert([person(1)], now: early)
    fixture.counter.reset()

    try await fixture.index.upsert([person(1)], now: later)

    #expect(try fixture.updatedAt("macos:c1") == early)
    #expect(fixture.counter.writes(to: "contact") == 0)
    #expect(fixture.counter.writes(to: "contact_address") == 0)
  }

  @Test("Writing a contact that differs moves its timestamp and replaces its addresses")
  func changedUpsertMoves() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert([person(1)], now: early)

    var changed = person(1)
    changed.phoneNumbers = ["+12025550143"]
    try await fixture.index.upsert([changed], now: later)

    #expect(try fixture.updatedAt("macos:c1") == later)
    let stored = try #require(try await fixture.index.contact(id: "macos:c1"))
    #expect(stored.phoneNumbers == ["+12025550143"])
    #expect(stored.updatedAt == later)
  }

  @Test("Address order is not a change")
  func addressOrderIsNotAChange() async throws {
    let fixture = try Fixture()
    var contact = person(1)
    contact.phoneNumbers = ["+12025550143", "+12025550144"]
    try await fixture.index.upsert([contact], now: early)

    contact.phoneNumbers.reverse()
    try await fixture.index.upsert([contact], now: later)

    #expect(try fixture.updatedAt("macos:c1") == early)
  }

  @Test("A row with no digest counts as changed, once")
  func undigestedRowIsRewrittenOnce() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert([person(1)], now: early)
    // The state of a row written before the digest column existed.
    try await fixture.queue.write { db in
      try db.execute(sql: "UPDATE contact SET content_hash = NULL")
    }
    let middle = early.addingTimeInterval(60)

    try await fixture.index.upsert([person(1)], now: middle)
    #expect(try fixture.updatedAt("macos:c1") == middle, "a row with no digest was skipped")

    try await fixture.index.upsert([person(1)], now: later)
    #expect(try fixture.updatedAt("macos:c1") == middle, "it was rewritten a second time")
  }
}

@Suite("A rebuild writes only what differs")
struct ContactRebuildDiffTests {

  @Test("An unchanged address book commits with no row written")
  func unchangedBookWritesNothing() async throws {
    let fixture = try Fixture()
    let book = (0..<40).map { person($0) }
    try await fixture.rebuild(book, now: early)
    let revision = try await fixture.index.listRevision()
    fixture.counter.reset()

    try await fixture.rebuild(book, now: later)

    #expect(fixture.counter.writes(to: "contact") == 0)
    #expect(fixture.counter.writes(to: "contact_address") == 0)
    #expect(try fixture.updatedAt("macos:c7") == early)
    #expect(try await fixture.index.listRevision() == revision)
    // Still the whole address book, addresses included.
    #expect(try await fixture.index.count() == 40)
    #expect(try await fixture.index.findContact(address: "+12025550107")?.id == "macos:c7")
  }

  @Test("One changed, one removed and one added contact are the only rows written")
  func slightChangeWritesOnlyTheDifference() async throws {
    let fixture = try Fixture()
    try await fixture.rebuild((0..<40).map { person($0) }, now: early)
    fixture.counter.reset()

    // 3 is renamed, 5 is gone, 40 is new.
    var book = (0..<40).filter { $0 != 5 }.map { person($0, firstName: $0 == 3 ? "Renamed" : nil) }
    book.append(person(40))
    try await fixture.rebuild(book, now: later)

    // A delete, an update and an insert.
    #expect(fixture.counter.writes(to: "contact") == 3)
    // Each contact has a phone number and an email. Two rows go with the removed contact,
    // by cascade; two are removed for the renamed one; two are written for it and two for
    // the new one. The other thirty-eight contacts' seventy-six rows are not touched.
    #expect(fixture.counter.writes(to: "contact_address") == 8)

    #expect(try fixture.updatedAt("macos:c3") == later)
    #expect(try fixture.updatedAt("macos:c40") == later)
    #expect(try fixture.updatedAt("macos:c4") == early, "an unchanged contact was rewritten")
    #expect(try await fixture.index.contact(id: "macos:c5") == nil)
    #expect(try await fixture.index.findContact(address: "+12025550105") == nil)
    #expect(try await fixture.index.contact(id: "macos:c3")?.firstName == "Renamed")
    #expect(try await fixture.index.findContact(address: "+12025550140")?.id == "macos:c40")
    #expect(try await fixture.index.count() == 40)
  }

  @Test("A row with no digest is rewritten by the next rebuild, and not by the one after")
  func undigestedRowsAreRewrittenOnce() async throws {
    let fixture = try Fixture()
    let book = (0..<5).map { person($0) }
    try await fixture.rebuild(book, now: early)
    try await fixture.queue.write { db in
      try db.execute(sql: "UPDATE contact SET content_hash = NULL")
    }
    let middle = early.addingTimeInterval(60)

    fixture.counter.reset()
    try await fixture.rebuild(book, now: middle)
    #expect(fixture.counter.writes(to: "contact") == 5)
    #expect(try fixture.updatedAt("macos:c2") == middle)

    fixture.counter.reset()
    try await fixture.rebuild(book, now: later)
    #expect(fixture.counter.writes(to: "contact") == 0)
    #expect(try fixture.updatedAt("macos:c2") == middle)
  }

  @Test("An id held by another source is taken over, old addresses and all")
  func takeoverFromAnotherSource() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert(
      [
        ContactRecord(
          id: "shared", source: .local, firstName: "Client", phoneNumbers: ["+12025550101"])
      ], now: early)

    try await fixture.rebuild(
      [
        ContactRecord(
          id: "shared", source: .macOS, firstName: "Book", phoneNumbers: ["+12025550102"])
      ], now: later)

    let stored = try #require(try await fixture.index.contact(id: "shared"))
    #expect(stored.source == .macOS)
    #expect(stored.firstName == "Book")
    #expect(stored.phoneNumbers == ["+12025550102"])
    #expect(try await fixture.index.findContact(address: "+12025550101") == nil)
  }

  @Test("Contacts from another source, and the switches, are left alone")
  func otherSourcesAndSwitchesSurvive() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert(
      [
        ContactRecord(
          id: "local-1", source: .local, firstName: "Client", phoneNumbers: ["+12025550101"])
      ], now: early)
    try await fixture.rebuild((0..<3).map { person($0) }, now: early)
    try await fixture.index.setEnabled(false, ids: ["macos:c1"])

    try await fixture.rebuild([person(0), person(1, firstName: "Renamed")], now: later)

    #expect(try await fixture.index.contact(id: "local-1") != nil)
    #expect(try fixture.updatedAt("local-1") == early)
    // 0 and the local one: 1 is still switched off, and 2 is gone.
    #expect(try await fixture.index.count() == 2)
    #expect(try await fixture.index.servedContact(id: "macos:c1") == nil)
  }

  @Test("An empty address book removes every contact of that source")
  func emptyBookRemovesTheSource() async throws {
    let fixture = try Fixture()
    try await fixture.rebuild((0..<3).map { person($0) }, now: early)
    try await fixture.rebuild([], now: later)
    #expect(try await fixture.index.count() == 0)
  }
}

@Suite("The contact list revision")
struct ContactListRevisionTests {

  private func seeded() async throws -> Fixture {
    let fixture = try Fixture()
    try await fixture.rebuild((0..<10).map { person($0) }, now: early)
    return fixture
  }

  @Test("It is the same on every read, and for a second index over the same database")
  func stableAcrossReadsAndRestarts() async throws {
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()

    #expect(try await fixture.index.listRevision() == revision)
    // A restart: nothing of the first index survives but the database.
    let restarted = ContactIndex(database: fixture.database)
    #expect(try await restarted.listRevision() == revision)
    #expect(revision.hasPrefix("10-"), "the count leads the revision")
  }

  @Test("Writing every contact again unchanged does not move it")
  func unchangedWritesDoNotMoveIt() async throws {
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()

    try await fixture.index.upsert((0..<10).map { person($0) }, now: later)
    #expect(try await fixture.index.listRevision() == revision)
  }

  @Test("Adding, changing or removing a contact moves it")
  func contentChangesMoveIt() async throws {
    let fixture = try await seeded()
    var seen: Set<String> = [try await fixture.index.listRevision()]

    try await fixture.index.upsert([person(10)], now: later)
    #expect(seen.insert(try await fixture.index.listRevision()).inserted, "an addition")

    try await fixture.index.upsert([person(4, firstName: "Renamed")], now: later)
    #expect(seen.insert(try await fixture.index.listRevision()).inserted, "a change")

    try await fixture.index.remove(ids: ["macos:c9"])
    #expect(seen.insert(try await fixture.index.listRevision()).inserted, "a removal")
  }

  @Test("A removal paired with an addition under the same clock moves it")
  func removalPlusAdditionMovesIt() async throws {
    // The case a count and a latest timestamp cannot see: the count is back where it was,
    // and the new row's timestamp is no later than the latest one already there.
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()

    try await fixture.index.remove(ids: ["macos:c9"])
    try await fixture.index.upsert([person(10)], now: early)

    #expect(try await fixture.index.count() == 10)
    #expect(try await fixture.index.listRevision() != revision)
  }

  @Test("Switching a contact off moves it, and switching it back on restores it")
  func switchesMoveIt() async throws {
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()

    try await fixture.index.setEnabled(false, ids: ["macos:c2"])
    let switchedOff = try await fixture.index.listRevision()
    #expect(switchedOff != revision)
    #expect(switchedOff.hasPrefix("9-"))

    // The list is what it was, so a client holding the first copy is current again.
    try await fixture.index.setEnabled(true, ids: ["macos:c2"])
    #expect(try await fixture.index.listRevision() == revision)
  }

  @Test("Switching off a contact that is not in the index does not move it")
  func irrelevantSwitchDoesNotMoveIt() async throws {
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()
    try await fixture.index.setEnabled(false, ids: ["macos:nobody"])
    #expect(try await fixture.index.listRevision() == revision)
  }

  @Test("A page carries the revision and total it was read under")
  func servedPageAgreesWithItself() async throws {
    let fixture = try await seeded()
    try await fixture.index.setEnabled(false, ids: ["macos:c0"])

    let page = try await fixture.index.servedPage(limit: 4, offset: 0)
    #expect(page.contacts.map(\.id) == ["macos:c1", "macos:c2", "macos:c3", "macos:c4"])
    #expect(page.total == 9)
    #expect(page.revision == (try await fixture.index.listRevision()))
    #expect(page.contacts.allSatisfy { $0.updatedAt == early })
    #expect(page.contacts.allSatisfy { !$0.phoneNumbers.isEmpty })

    let last = try await fixture.index.servedPage(limit: 4, offset: 8)
    #expect(last.contacts.map(\.id) == ["macos:c9"])
    #expect(last.revision == page.revision)
  }
}

@Suite("A contact's uploaded picture, on its row")
struct ContactAvatarHashTests {

  private static let first = String(repeating: "a", count: 64)
  private static let second = String(repeating: "b", count: 64)

  private func seeded() async throws -> Fixture {
    let fixture = try Fixture()
    try await fixture.index.upsert(
      [
        ContactRecord(
          id: "local-1", source: .local, firstName: "Client", phoneNumbers: ["+12025550143"])
      ], now: early)
    return fixture
  }

  @Test("Naming a picture sets both fields, moves the timestamp and the revision")
  func settingAPicture() async throws {
    let fixture = try await seeded()
    let revision = try await fixture.index.listRevision()

    let change = try #require(
      try await fixture.index.setAvatarHash(Self.first, id: "local-1", now: later))

    #expect(change.replaced == nil)
    #expect(change.contact.avatarHash == Self.first)
    #expect(change.contact.hasAvatar)
    #expect(change.contact.updatedAt == later)
    let stored = try #require(try await fixture.index.contact(id: "local-1"))
    #expect(stored.avatarHash == Self.first)
    #expect(stored.hasAvatar)
    #expect(try fixture.updatedAt("local-1") == later)
    #expect(try await fixture.index.listRevision() != revision)
    #expect(try await fixture.index.isAvatarReferenced(Self.first))
  }

  @Test("Naming the picture a contact already has writes nothing")
  func sameAgainIsNotAWrite() async throws {
    let fixture = try await seeded()
    _ = try await fixture.index.setAvatarHash(Self.first, id: "local-1", now: early)
    let revision = try await fixture.index.listRevision()
    fixture.counter.reset()

    let change = try #require(
      try await fixture.index.setAvatarHash(Self.first, id: "local-1", now: later))

    #expect(change.replaced == nil)
    #expect(fixture.counter.writes(to: "contact") == 0)
    #expect(try fixture.updatedAt("local-1") == early)
    #expect(try await fixture.index.listRevision() == revision)
  }

  @Test("Replacing and clearing each say which picture went")
  func replacedIsReported() async throws {
    let fixture = try await seeded()
    _ = try await fixture.index.setAvatarHash(Self.first, id: "local-1", now: early)

    let replaced = try #require(
      try await fixture.index.setAvatarHash(Self.second, id: "local-1", now: later))
    #expect(replaced.replaced == Self.first)
    #expect(try await fixture.index.isAvatarReferenced(Self.first) == false)

    let cleared = try #require(
      try await fixture.index.setAvatarHash(nil, id: "local-1", now: later))
    #expect(cleared.replaced == Self.second)
    #expect(cleared.contact.avatarHash == nil)
    #expect(cleared.contact.hasAvatar == false)
    #expect(try await fixture.index.contact(id: "local-1")?.hasAvatar == false)
  }

  @Test("The stored digest stays the contact's own, so the same contact is not a change")
  func digestFollowsThePicture() async throws {
    let fixture = try await seeded()
    let change = try #require(
      try await fixture.index.setAvatarHash(Self.first, id: "local-1", now: early))
    fixture.counter.reset()

    // What is stored, written again: a stale digest would make this a rewrite.
    try await fixture.index.upsert([change.contact], now: later)

    #expect(fixture.counter.writes(to: "contact") == 0)
    #expect(try fixture.updatedAt("local-1") == early)
  }

  @Test("An id that names no contact answers nil")
  func unknownContact() async throws {
    let fixture = try await seeded()
    #expect(try await fixture.index.setAvatarHash(Self.first, id: "nobody") == nil)
  }
}

@Suite("The served-only lookup by id")
struct ServedContactLookupTests {

  @Test("It takes either spelling of an id, and leaves out a switched-off contact")
  func servedOnly() async throws {
    let fixture = try Fixture()
    try await fixture.index.upsert([person(1)], now: early)

    #expect(try await fixture.index.servedContact(id: "c1")?.id == "macos:c1")
    #expect(try await fixture.index.servedContact(id: "macos:c1")?.id == "macos:c1")

    try await fixture.index.setEnabled(false, ids: ["macos:c1"])
    #expect(try await fixture.index.servedContact(id: "c1") == nil)
    #expect(try await fixture.index.servedContact(id: "macos:c1") == nil)
    // The administering lookup still reaches it.
    #expect(try await fixture.index.contact(id: "c1") != nil)
  }
}
