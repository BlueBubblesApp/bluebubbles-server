//  AuthFailureRowTests
//  A stored failure of the wrong shape is read without trapping.
//
//  `auth_failure.path` and `reason` are nullable columns, and `AuthFailureRecord` holds both
//  as non-optional strings. GRDB's typed subscript trapped on a NULL there, and the ring is
//  restored when the server starts, so one such row was a server that could not start. A row
//  whose time is not a time cannot be placed in the ring and is skipped.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAuth
import BBPersistence
import Foundation
import Testing

@Suite("Stored auth failures of the wrong shape")
struct AuthFailureRowTests {

  @Test("A NULL path or reason reads as empty, and an unreadable time is skipped")
  func malformedFailuresDoNotTrap() async throws {
    let database = try AppDatabase.inMemory(contributors: [AccessControlSchema.self])
    let moment = Date(timeIntervalSince1970: 1_767_225_600)
    try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO auth_failure (address, occurred_at, path, reason)
          VALUES ('192.0.2.10', ?, NULL, NULL)
          """,
        arguments: [moment])
      try db.execute(
        sql: """
          INSERT INTO auth_failure (address, occurred_at, path, reason)
          VALUES ('192.0.2.11', ?, '/api/v1/ping', 'BB test reason')
          """,
        arguments: [moment.addingTimeInterval(1)])
      // A BLOB where the time belongs: there is nowhere in the ring to put it.
      try db.execute(
        sql: """
          INSERT INTO auth_failure (address, occurred_at, path, reason)
          VALUES ('192.0.2.12', x'00', '/api/v1/ping', 'BB test reason')
          """)
    }

    let failures = try await AccessControlStore(database: database).loadFailures(limit: 10)
    #expect(failures.map(\.address) == ["192.0.2.10", "192.0.2.11"], "oldest first")
    #expect(failures.first?.path == "")
    #expect(failures.first?.reason == "")
    #expect(failures.last?.path == "/api/v1/ping")
  }
}
