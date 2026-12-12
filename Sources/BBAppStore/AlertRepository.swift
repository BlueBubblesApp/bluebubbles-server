//  AlertRepository
//  The only path to the `alert` table.
//
//  Its columns map one-to-one onto `UserAlert`, down to `occurrence_count`, `read_at` and
//  `dismissed_at`, which only mean anything because rows outlive the process; `AlertCenter`
//  applies a thirty-day retention window to them.
//
//  `is_durable` is the one column `createAlerts` did not have, added by its own migration.
//  See `UserAlert.isDurable` for what it decides.

import BBCore
import BBDiagnostics
import BBPersistence
import Foundation
import GRDB
import Logging

package struct AlertRepository: AlertStoring {

  private let database: AppDatabase

  package init(database: AppDatabase) {
    self.database = database
  }

  // MARK: - Reading

  package func restore(since cutoff: Date, limit: Int) async throws -> [UserAlert] {
    try await database.read { db in
      // Mapped inside the closure: `Row` borrows the statement's storage and is not
      // Sendable, so carrying rows out and reading them afterwards is a use-after-free.
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT id, uuid, severity, title, body, source, diagnostics, dedupe_key,
                 occurrence_count, created_at, last_occurred_at, read_at, is_durable
          FROM alert
          WHERE dismissed_at IS NULL AND last_occurred_at >= ?
          ORDER BY last_occurred_at DESC
          LIMIT ?
          """,
        arguments: [cutoff, limit]
      )
      let alerts = rows.mapRows(in: .appDatabase, Self.alert(from:)).compactMap { $0 }
      // Skipped, as a row this build cannot read should be (a severity a newer server
      // wrote, an identifier that is not one, a cell of the wrong type), and counted, as it
      // was not: an alert list that is shorter than the table said nothing about why.
      if alerts.count < rows.count {
        Self.logger.warning(
          "Skipped alerts this version cannot read",
          metadata: ["count": .stringConvertible(rows.count - alerts.count)])
      }
      return alerts
    }
  }

  private static let logger = Logger(label: "bluebubbles.alerts.store")

  // MARK: - Writing

  package func insert(_ alert: UserAlert) async throws -> Int {
    let diagnostics = Self.encode(alert.diagnostics)
    return try await database.write { db in
      try db.execute(
        sql: """
          INSERT INTO alert
            (uuid, severity, title, body, source, diagnostics, dedupe_key,
             occurrence_count, created_at, last_occurred_at, read_at, dismissed_at,
             is_durable)
          VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)
          """,
        arguments: [
          alert.id.uuidString, alert.severity.rawValue, alert.title, alert.body,
          alert.source.rawValue, diagnostics, alert.dedupeKey?.rawValue, alert.occurrenceCount,
          alert.createdAt, alert.lastOccurredAt, alert.readAt, alert.isDurable,
        ]
      )
      return Int(db.lastInsertedRowID)
    }
  }

  /// The fields that change after an alert exists: a recurrence bumping the count and
  /// clearing the read stamp, or the user reading it. Identity, text and severity never
  /// change, so they are not rewritten.
  package func update(_ alert: UserAlert) async throws {
    try await database.write { db in
      try db.execute(
        sql: """
          UPDATE alert
          SET occurrence_count = ?, last_occurred_at = ?, read_at = ?
          WHERE uuid = ?
          """,
        arguments: [
          alert.occurrenceCount, alert.lastOccurredAt, alert.readAt, alert.id.uuidString,
        ]
      )
    }
  }

  package func delete(_ id: UUID) async throws {
    try await database.write { db in
      try db.execute(sql: "DELETE FROM alert WHERE uuid = ?", arguments: [id.uuidString])
    }
  }

  package func deleteAll() async throws {
    try await database.write { db in
      try db.execute(sql: "DELETE FROM alert")
    }
  }

  /// The same two rules `AlertCenter.trim` applies in memory, so the rows that come back
  /// after a restart are the rows that were there before it.
  package func prune(before cutoff: Date, keeping capacity: Int) async throws {
    try await database.write { db in
      try db.execute(
        sql: "DELETE FROM alert WHERE last_occurred_at < ?", arguments: [cutoff])
      // Newest `capacity` rows survive; anything older than that is dropped.
      try db.execute(
        sql: """
          DELETE FROM alert WHERE id NOT IN (
            SELECT id FROM alert ORDER BY last_occurred_at DESC LIMIT ?
          )
          """,
        arguments: [capacity]
      )
    }
  }

  // MARK: - Mapping

  /// One stored alert, or nil when a cell it cannot exist without is NULL or does not hold
  /// its column's type.
  ///
  /// Read through `MappedRow`, never GRDB's typed subscript, which ends the process on such a
  /// cell: one bad row would take the server down at every launch, since alerts are restored
  /// at startup. A skipped row is counted by `restore`, and a cell that did not convert is
  /// logged by `MappedRow`; an optional one reads as NULL.
  private static func alert(from row: MappedRow) -> UserAlert? {
    guard let rawUUID: String = row.optional("uuid"), let id = UUID(uuidString: rawUUID),
      let rawSeverity: String = row.optional("severity"),
      let severity = Severity(rawValue: rawSeverity),
      let sequence: Int = row.optional("id"),
      let title: String = row.optional("title"),
      let body: String = row.optional("body"),
      let source: String = row.optional("source"),
      let createdAt: Date = row.optional("created_at"),
      let lastOccurredAt: Date = row.optional("last_occurred_at"),
      let occurrenceCount: Int = row.optional("occurrence_count")
    else { return nil }
    let dedupeKey: String? = row.optional("dedupe_key")

    return UserAlert.restored(
      id: id,
      sequence: sequence,
      severity: severity,
      title: title,
      body: body,
      source: Subsystem(rawValue: source),
      createdAt: createdAt,
      lastOccurredAt: lastOccurredAt,
      occurrenceCount: occurrenceCount,
      readAt: row.optional("read_at"),
      dedupeKey: dedupeKey.map(AlertKey.init(rawValue:)),
      isDurable: row.optional("is_durable") ?? true,
      diagnostics: decode(row.optional("diagnostics"))
    )
  }

  private static func encode(_ diagnostics: Diagnostics?) -> Data? {
    guard let diagnostics else { return nil }
    var object = JSONObjectBuilder()
    object.setOrNull("code", diagnostics.code.map(JSONValue.string))
    object.setOrNull("domain", diagnostics.domain.map(JSONValue.string))
    object.setOrNull(
      "underlying", diagnostics.underlyingDescription.map(JSONValue.string))
    // The stack trace and the log excerpt are deliberately dropped. Both are large, both
    // are only useful while the process that produced them is running, and storing them
    // would make the alert table the biggest thing in the database.
    object.set(
      "context",
      .object(diagnostics.context.mapValues { .string($0.redactedDescription) }))
    return try? object.build().serialize()
  }

  /// `JSONValue` exposes `stringValue` and `arrayValue` but no object accessor, so the
  /// case is matched directly.
  private static func context(from value: JSONValue?) -> [String: DiagnosticValue] {
    guard case .object(let fields)? = value else { return [:] }
    return fields.compactMapValues { $0.stringValue.map(DiagnosticValue.string) }
  }

  private static func decode(_ data: Data?) -> Diagnostics? {
    guard let data, let value = try? JSONValue.parse(data) else { return nil }
    return Diagnostics(
      code: value["code"]?.stringValue,
      domain: value["domain"]?.stringValue.map(Subsystem.init(rawValue:)),
      underlyingDescription: value["underlying"]?.stringValue,
      context: Self.context(from: value["context"])
    )
  }
}
