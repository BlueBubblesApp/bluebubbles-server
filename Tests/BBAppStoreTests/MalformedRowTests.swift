//  MalformedRowTests
//  A row of the wrong shape in `app.db` is skipped, not a trap.
//
//  SQLite stores whatever a statement hands it, whatever the column says: TEXT in an INTEGER
//  column, a BLOB where a date belongs. GRDB's typed `Row` subscript ended the process on such
//  a cell, and the alerts are restored when the server starts, so one bad row was a server
//  that could not start. Each test writes one good row and one bad row with raw SQL, the way
//  another build or a hand edit could, and reads them back through the store: before the
//  stores read through `MappedRow`, the read did not return at all.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBAppStore
import BBPersistence
import Foundation
import GRDB
import Testing

@Suite("app.db rows of the wrong shape")
struct MalformedRowTests {

  private let moment = Date(timeIntervalSince1970: 1_767_225_600)

  private func insertAlert(
    into database: AppDatabase, uuid: DatabaseValue,
    title: DatabaseValue = "BB test alert".databaseValue,
    occurrenceCount: DatabaseValue = 1.databaseValue, createdAt: DatabaseValue? = nil
  ) async throws {
    let created = createdAt ?? moment.databaseValue
    let moment = self.moment
    try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO alert
            (uuid, severity, title, body, source, occurrence_count, created_at,
             last_occurred_at)
          VALUES (?, 'warning', ?, 'BB test body', 'storage', ?, ?, ?)
          """,
        arguments: [uuid, title, occurrenceCount, created, moment])
    }
  }

  @Test("An alert with a mistyped cell is skipped and the others are restored")
  func alertsSkipBadRows() async throws {
    let database = try AppDatabase.inMemory(contributors: [InterfacesSchema.self])
    let good = UUID()
    try await insertAlert(into: database, uuid: good.uuidString.databaseValue)
    // TEXT in the INTEGER count, a BLOB that is not UTF-8 for the title, a BLOB for a date.
    try await insertAlert(
      into: database, uuid: UUID().uuidString.databaseValue, occurrenceCount: "many".databaseValue)
    try await insertAlert(
      into: database, uuid: UUID().uuidString.databaseValue,
      title: Data([0xFF, 0xFE]).databaseValue)
    try await insertAlert(
      into: database, uuid: UUID().uuidString.databaseValue, createdAt: Data([0x00]).databaseValue)
    // An identifier stored as a number rather than as the UUID text.
    try await insertAlert(into: database, uuid: 42.databaseValue)

    let restored = try await AlertRepository(database: database)
      .restore(since: moment.addingTimeInterval(-60), limit: 10)
    #expect(restored.map(\.id) == [good])
  }

  @Test("A metric point with a mistyped value is a gap, not a trap")
  func metricPointsSkipBadRows() async throws {
    let database = try AppDatabase.inMemory(contributors: [MetricsSchema.self])
    let store = MetricsStore(database: database)
    try await store.record(minute: moment, values: [.requests: 3])
    let later = moment.addingTimeInterval(60)
    try await database.write { db in
      try db.execute(
        sql: "INSERT INTO metric_minute (metric, minute_at, value) VALUES (?, ?, 'lots')",
        arguments: [MetricKey.requests.rawValue, later])
      try db.execute(
        sql: "INSERT INTO metric_minute (metric, minute_at, value) VALUES (?, x'00', 1)",
        arguments: [MetricKey.requests.rawValue])
    }

    let series = try await store.series(.requests, since: moment.addingTimeInterval(-60))
    #expect(series == [MetricPoint(minute: moment, value: 3)])
  }

  @Test("A span with a mistyped start is skipped; a mistyped end reads as still open")
  func spansSkipBadRows() async throws {
    let database = try AppDatabase.inMemory(contributors: [MetricsSchema.self])
    let store = MetricsStore(database: database)
    let id = try await store.open(.server, at: moment)
    let openEnded = try await database.write { db in
      try db.execute(
        sql:
          "INSERT INTO availability_span (subject, started_at, ended_at) VALUES (?, x'00', NULL)",
        arguments: [AvailabilitySubject.server.rawValue])
      try db.execute(
        sql: "INSERT INTO availability_span (subject, started_at, ended_at) VALUES (?, ?, x'00')",
        arguments: [AvailabilitySubject.messagesHelper.rawValue, self.moment])
      return db.lastInsertedRowID
    }

    let spans = try await store.spans(since: moment.addingTimeInterval(-60))
    #expect(spans.map(\.id).sorted() == [id, openEnded].sorted())
    #expect(spans.first { $0.id == openEnded }?.end == nil)
  }
}
