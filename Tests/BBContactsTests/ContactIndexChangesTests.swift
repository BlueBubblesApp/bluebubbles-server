//  ContactIndexChangesTests
//  `ContactIndex.changes()` says how many contacts this server would serve, and says it again
//  when the table moves, whichever path moved it.
//
//  The Guides page follows it to keep "N contacts indexed" true while an address book pass
//  finishes under it. The count is `count()`'s, switched-off contacts excluded, so the page
//  and `GET /contact/count` cannot disagree.

import BBContacts
import BBCore
import BBPersistence
import Foundation
import GRDB
import Testing

@Suite("Contact index changes")
struct ContactIndexChangesTests {

  @Test("The first count is the table now, and each change yields the new count")
  func followsTheTable() async throws {
    let database = AppDatabase(queue: try DatabaseQueue())
    try database.migrate(contributors: [ContactsSchema.self])
    let index = ContactIndex(database: database)
    try await index.upsert([ContactRecord(id: "a", source: .macOS, firstName: "Ada")])

    // Bounded: a stream that never yields again would otherwise hang the whole run.
    let seen = try await withTimeout(.seconds(5)) {
      var counts = index.changes().makeAsyncIterator()
      var seen = [try await counts.next()]
      try await index.upsert([ContactRecord(id: "b", source: .local, firstName: "Grace")])
      seen.append(try await counts.next())
      // Switched off is not served, so it is not counted: the figure `count()` gives.
      try await index.setEnabled(false, ids: ["a"])
      seen.append(try await counts.next())
      return seen
    }
    #expect(seen == [1, 2, 1])
    #expect(try await index.count() == 1)
  }
}
