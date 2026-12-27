//  ScheduledMessageRepository
//  The only path to the `scheduled_message` table.
//
//  `ScheduleInterface` owned the record type and every CRUD statement, and
//  `ScheduledMessageService` reached around it with two hand-written UPDATEs against the
//  same table, including the one that decides whether a recurring message moves forward or
//  is marked terminal. A table whose most consequential write lives outside its owner is a
//  table with no owner.
//
//  Storage lives here. `ScheduleInterface` keeps what is genuinely its job (validating what
//  a client sent) and the service keeps the scheduling decisions.

import BBCore
import BBPersistence
import Foundation
import GRDB

/// What a scheduled message is waiting on.
package enum ScheduledMessageStatus: String, Sendable, CaseIterable {
  case pending
  case sent
  case failed
  /// Recurring schedules stay `pending` and move their date forward; this is for one the
  /// user stopped. The raw value is the stored `status`, so it keeps the spelling rows were
  /// written with.
  case canceled = "cancelled"
}

package struct ScheduledMessage: Sendable, Codable, FetchableRecord, PersistableRecord {
  package static let databaseTableName = "scheduled_message"

  package var id: Int64?
  package var type: String
  package var payload: Data
  package var scheduledFor: Date
  /// The date the series started from, which recurrence counts from; see
  /// `ScheduleInterface.nextOccurrence`. Set when the message is created or
  /// rescheduled and never moved by a send. Nil only on a row written before the column
  /// existed and not yet backfilled, which the service treats as "count from
  /// `scheduledFor`". Not on the wire: the v1 projection is frozen.
  package var firstScheduledFor: Date?
  /// Recurrence, as an opaque client blob. Nil for a one-shot.
  package var schedule: Data?
  package var status: String
  package var error: String?
  package var sentAt: Date?
  package var createdAt: Date
  /// The row id of the MCP access token whose assistant scheduled this message, or nil for
  /// one a person or a client scheduled. The scheduler asks again, when the message is due,
  /// whether that token may still send (`ScheduledMessageService`).
  ///
  /// A column, not a key in `payload`: the payload is stored and returned verbatim, so a
  /// mark kept there was shown to every v1 client and sent back by one that edited the
  /// message. Not on the wire, for the reason `firstScheduledFor` gives, and not in a server
  /// export, which carries no access token for it to name.
  package var mcpClientID: String?

  enum CodingKeys: String, CodingKey {
    case id, type, payload, schedule, status, error
    case scheduledFor = "scheduled_for"
    case firstScheduledFor = "first_scheduled_for"
    case sentAt = "sent_at"
    case createdAt = "created_at"
    case mcpClientID = "mcp_client_id"
  }

  package init(
    id: Int64?,
    type: String,
    payload: Data,
    scheduledFor: Date,
    schedule: Data?,
    status: String,
    error: String?,
    sentAt: Date?,
    createdAt: Date,
    firstScheduledFor: Date? = nil,
    mcpClientID: String? = nil
  ) {
    self.id = id
    self.type = type
    self.payload = payload
    self.scheduledFor = scheduledFor
    self.firstScheduledFor = firstScheduledFor
    self.schedule = schedule
    self.status = status
    self.error = error
    self.sentAt = sentAt
    self.createdAt = createdAt
    self.mcpClientID = mcpClientID
  }
}

package struct ScheduledMessageRepository: Sendable {

  private let database: AppDatabase

  package init(database: AppDatabase) {
    self.database = database
  }

  package func all(status: ScheduledMessageStatus? = nil) async throws -> [ScheduledMessage] {
    try await database.read { db in
      var request = ScheduledMessage.order(Column("scheduled_for").asc)
      if let status { request = request.filter(Column("status") == status.rawValue) }
      return try request.fetchAll(db)
    }
  }

  package func find(id: Int64) async throws -> ScheduledMessage? {
    try await database.read { db in
      try ScheduledMessage.filter(Column("id") == id).fetchOne(db)
    }
  }

  /// Messages that are due, oldest first.
  ///
  /// Bounded: a server that was off for a month must not try to send its whole backlog in
  /// one tick. The rest go on the next one.
  package func due(
    at moment: Date, limit: Int = 50
  ) async throws -> [ScheduledMessage] {
    try await database.read { db in
      try ScheduledMessage
        .filter(Column("status") == ScheduledMessageStatus.pending.rawValue)
        .filter(Column("scheduled_for") <= moment)
        .order(Column("scheduled_for").asc)
        .limit(limit)
        .fetchAll(db)
    }
  }

  /// Inserts a new message and returns it with its assigned id.
  package func insert(_ record: ScheduledMessage) async throws -> ScheduledMessage {
    try await database.write { db in
      var stored = record
      try stored.insert(db)
      stored.id = db.lastInsertedRowID
      return stored
    }
  }

  package func update(_ record: ScheduledMessage) async throws {
    try await database.write { db in try record.update(db) }
  }

  /// Removes one message and returns the row as it was, or nil when there was none.
  ///
  /// The row comes back because clients are told what went (`scheduled-message-deleted`
  /// carries the records), and it is read in the same transaction as the delete so the
  /// record announced is the one removed.
  package func delete(id: Int64) async throws -> ScheduledMessage? {
    try await database.write { db in
      let request = ScheduledMessage.filter(Column("id") == id)
      guard let row = try request.fetchOne(db) else { return nil }
      try request.deleteAll(db)
      return row
    }
  }

  /// Removes every message that has reached a terminal status, and returns the rows that
  /// went, read in the same transaction for the reason `delete(id:)` gives.
  ///
  /// Keyed on NOT pending rather than on a list of finished statuses, so a status added
  /// later is cleared rather than left behind. Pending is the one row this must not touch,
  /// and it includes a recurring message between occurrences: that one stays `pending` and
  /// moves its date forward, so it never appears in the history this clears.
  package func deleteFinished() async throws -> [ScheduledMessage] {
    try await database.write { db in
      let request = ScheduledMessage.filter(
        Column("status") != ScheduledMessageStatus.pending.rawValue)
      let rows = try request.fetchAll(db)
      try request.deleteAll(db)
      return rows
    }
  }

  /// Takes a due message OUT of the due set, before the send is attempted.
  ///
  /// **This is what makes a dispatch at-most-once, and it has to happen first.** `due(at:)`
  /// selects on `status = pending AND scheduled_for <= now`, so a row stays due for as long
  /// as it has not been written. Recording the outcome only AFTER the send meant a crash, an
  /// out-of-memory kill or a `replaceProcess()` mid-send left the row exactly as it was, and
  /// the next sweep sent the same message to a real person again. The comment on the sweep
  /// described this ordering; the code did not implement it.
  ///
  /// The trade is deliberate and is the one the sweep's comment asks for: a send interrupted
  /// after this write and before it completes is NOT retried. Sending a message twice is
  /// visible to the recipient and cannot be taken back; not sending one is visible to the
  /// sender, who still has the text. `recordOutcome` corrects the row afterwards, including
  /// back to `failed` when the send threw.
  ///
  /// **And it is a compare-and-set, because the row can change under the sweep.** The
  /// sweep reads its batch once and then sends one row at a time, so by the time it reaches
  /// a row the person may have canceled it, deleted it or moved it later, and a sweep from
  /// a restarted service may already have claimed it. The claim succeeds only while the row
  /// is still pending and still due, and says whether it did; a row it did not claim is not
  /// sent.
  ///
  /// - Parameter nextOccurrence: the next due date for a recurring message, nil for a
  ///   one-shot, which is then marked sent provisionally.
  /// - Returns: whether this call took the row. False means somebody else did, or it is no
  ///   longer a message to send.
  package func claimForDispatch(id: Int64, nextOccurrence: Date?, at moment: Date) async throws
    -> Bool
  {
    try await database.write { db in
      let pending = ScheduledMessageStatus.pending.rawValue
      if let nextOccurrence {
        try db.execute(
          sql: """
            UPDATE scheduled_message
            SET scheduled_for = ?, sent_at = ?, error = NULL
            WHERE id = ? AND status = ? AND scheduled_for <= ?
            """,
          arguments: [nextOccurrence, moment, id, pending, moment]
        )
      } else {
        try db.execute(
          sql: """
            UPDATE scheduled_message
            SET status = ?, sent_at = ?, error = NULL
            WHERE id = ? AND status = ? AND scheduled_for <= ?
            """,
          arguments: [ScheduledMessageStatus.sent.rawValue, moment, id, pending, moment]
        )
      }
      return db.changesCount > 0
    }
  }

  /// Records what a dispatch attempt did.
  ///
  /// The two branches are the whole recurrence rule. A RECURRING message stays `pending` and
  /// moves its date forward whatever this attempt did; only a one-shot reaches a terminal
  /// status. Keeping both in one method is what stops the rule from being restated
  /// (differently) wherever a dispatch happens to end.
  ///
  /// **A failure does not end the series.** Rescheduling only on `outcome == .sent` writes
  /// a recurring row whose send threw as `failed`, and nothing ever picks it up again. One
  /// transient refusal from Messages — the app restarting, a chat momentarily unresolvable,
  /// the helper reconnecting — would silently end a daily reminder, with the only trace a
  /// status the user has no reason to look at. The reference puts such a row back to
  /// pending and reschedules it.
  ///
  /// The error text is still recorded on the recurring row, so a series that is failing every
  /// time is visible rather than merely quiet. What is not done is giving up after N
  /// failures: a schedule the user created should outlive a bad week, and nothing here can
  /// tell a bad week from a permanent one.
  ///
  /// `sent_at` stays where `claimForDispatch` put it. On this path the column records when
  /// the dispatch was attempted, not when it last succeeded, and that predates this change.
  package func recordOutcome(
    id: Int64,
    nextOccurrence: Date?,
    outcome: ScheduledMessageStatus,
    failure: String?,
    at moment: Date
  ) async throws {
    try await database.write { db in
      if let nextOccurrence {
        try db.execute(
          sql: """
            UPDATE scheduled_message
            SET scheduled_for = ?, error = ?
            WHERE id = ?
            """,
          arguments: [
            nextOccurrence,
            outcome == .sent ? nil : failure,
            // `sent_at` is deliberately NOT written here. `claimForDispatch` sets it when it
            // takes the row, which is the moment the dispatch was attempted, and that is
            // what the column has always meant on this path. Re-writing it from the outcome
            // would either restate the same value or, on a failure, have to decide between
            // erasing a real timestamp and carrying a stale one.
            id,
          ]
        )
      } else {
        try db.execute(
          sql: """
            UPDATE scheduled_message
            SET status = ?, sent_at = ?, error = ?
            WHERE id = ?
            """,
          arguments: [outcome.rawValue, outcome == .sent ? moment : nil, failure, id]
        )
      }
    }
  }
}
