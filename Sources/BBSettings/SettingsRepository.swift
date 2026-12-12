//  SettingsRepository
//  The SQL over `app.db`'s `setting` table, and nothing else.
//
//  The table is declared by `SettingsSchema` and created by the migrator that runs every
//  contributor, never here: two definitions of one table under one migration identifier
//  drift with nothing to catch it. This is the only code that reads or writes its rows, so
//  the statements have one home and the actor above it holds no GRDB type. That matters
//  because `Row` borrows the statement's storage and is not `Sendable`: rows are mapped into
//  `StoredValue` inside the read closure, where a returned `Row` is a compile error rather
//  than a silent fall back to GRDB's synchronous overload (see `AppDatabase.queue`).
//
//  The value column is JSON and the type tag is a column of its own, so nothing is ever
//  inferred from the stored bytes; a secret's row holds an empty value and says only that
//  the Keychain has one. See `.claude/docs/database.md`.

import BBPersistence
import Foundation
import GRDB

/// One row of the `setting` table as the store holds it in memory.
///
/// `Equatable` so a write can tell whether it actually moved anything; `Data` compares by
/// content, which is what makes the check meaningful.
struct StoredValue: Sendable, Equatable {
  let json: Data
  let typeTag: String
  let isSecret: Bool

  /// The value as `Value`, or nil when the row is a secret's marker, carries another type,
  /// or will not decode. For the stored-only reads, which have no layer to fall back to.
  func decoded<Value: SettingValue>(as type: Value.Type) -> Value? {
    guard !isSecret, typeTag == Value.typeTag else { return nil }
    // A row that will not decode reads as nothing stored: the stored-only reads amend what
    // is stored, and amending a damaged row is the same as writing a fresh one.
    return try? JSONDecoder().decode(Value.self, from: json)
  }
}

/// A row about to be written, bound out of a batch's operation before the database closure.
/// The operation holds a validate closure and so is not `Sendable`; these fields are, and
/// they are all the write needs.
struct StoredRow: Sendable {
  let key: String
  let value: StoredValue
}

struct SettingsRepository: Sendable {

  let database: AppDatabase

  /// Every row, keyed by setting key. Small enough to hold whole.
  func loadAll() async throws -> [String: StoredValue] {
    try await database.read { db in
      var loaded: [String: StoredValue] = [:]
      for row in try Row.fetchAll(db, sql: "SELECT key, value, type_tag, is_secret FROM setting") {
        let key: String = row["key"]
        loaded[key] = StoredValue(
          json: row["value"],
          typeTag: row["type_tag"],
          isSecret: row["is_secret"]
        )
      }
      return loaded
    }
  }

  /// Upserts every row in ONE transaction, in order, so a later row for the same key wins.
  /// Per-row transactions would let a failure partway through commit the earlier keys with
  /// nobody told.
  func upsert(_ rows: [StoredRow], at now: Date) async throws {
    try await database.write { db in
      for row in rows {
        try db.execute(
          sql: """
            INSERT INTO setting (key, value, type_tag, is_secret, updated_at)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value,
                type_tag = excluded.type_tag, is_secret = excluded.is_secret,
                updated_at = excluded.updated_at
            """,
          arguments: [row.key, row.value.json, row.value.typeTag, row.value.isSecret, now]
        )
      }
    }
  }

  func delete(key: String) async throws {
    try await database.write { db in
      try db.execute(sql: "DELETE FROM setting WHERE key = ?", arguments: [key])
    }
  }
}
