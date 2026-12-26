//  ContactIndex+Administration
//  What the person running the server changes about the index: which contacts are served,
//  and removing the ones clients uploaded.
//
//  A pure move out of `ContactIndex.swift`, along the seam between answering lookups and
//  administering what they answer with. Nothing here is on the lookup hot path.

import BBCore
import BBPersistence
import Foundation
import GRDB

extension ContactIndex {

  /// Switches contacts off, or back on.
  ///
  /// Recorded by id, which survives a re-index: `reindexAll` removes the row of a contact
  /// the address book no longer has, and this table is deliberately not joined to it by a
  /// cascading key. A contact deleted from the address book therefore leaves its row here,
  /// and gets its setting back if it ever returns — which is the behavior somebody who
  /// unlinked an account and relinked it would expect.
  package func setEnabled(_ enabled: Bool, ids: [String]) async throws {
    guard !ids.isEmpty else { return }
    // Through `mutate`, which drops the resolution cache: it holds records keyed by address,
    // so a contact switched off while its name is cached would go on being served until the
    // entry expired.
    try await mutate { db in
      try Self.record(enabled, ids: ids, in: db)
    }
  }

  /// Switches every contact shown under one Account label off, or back on.
  ///
  /// Matched on the label the table DISPLAYS — the account name, falling back to the account
  /// kind and then to the source — so "disable everything from Google" means what the person
  /// reading that column thinks it means. `ContactOrder.account` sorts by the same expression,
  /// so the group a bulk action covers is exactly the block the sort puts together.
  ///
  /// It applies to the contacts that exist NOW. A contact synced later into an account that
  /// was bulk-disabled arrives enabled, because every contact is enabled by default and a
  /// stored per-account rule would be a second source of truth about the same question.
  @discardableResult
  package func setEnabled(_ enabled: Bool, accountLabel: String) async throws -> Int {
    try await mutate { db -> Int in
      let expression = ContactOrder.account.expression
      let ids = try String.fetchAll(
        db, sql: "SELECT c.id FROM contact c WHERE \(expression) = ?",
        arguments: [accountLabel])
      guard !ids.isEmpty else { return 0 }
      try Self.record(enabled, ids: ids, in: db)
      return ids.count
    }
  }

  /// Writes the switch for `ids`: deletes their rows from `contact_disabled` to switch them on,
  /// inserts one each to switch them off. Both `setEnabled` forms go through here, so a
  /// contact switched off one way is switched back on by the other.
  ///
  /// `DO NOTHING` on a contact already off, so `disabled_at` keeps the time it was FIRST
  /// switched off rather than the latest time somebody pressed the button.
  private static func record(_ enabled: Bool, ids: [String], in db: Database) throws {
    if enabled {
      // Chunked under SQLite's variable ceiling so large accounts do not hit
      // `SQLITE_MAX_VARIABLE_NUMBER`.
      for batch in ids.chunked(into: Self.sqlChunkSize) {
        let placeholders = SQLPlaceholders.list(batch.count)
        try db.execute(
          sql: "DELETE FROM contact_disabled WHERE contact_id IN (\(placeholders))",
          arguments: StatementArguments(batch))
      }
    } else {
      let now = Date()
      for id in ids {
        try db.execute(
          sql: """
            INSERT INTO contact_disabled (contact_id, disabled_at) VALUES (?, ?)
            ON CONFLICT(contact_id) DO NOTHING
            """, arguments: [id, now])
      }
    }
  }

  /// Every Account label in the index, with how many contacts carry it, for the bulk control.
  package func accountLabels() async throws -> [(label: String, count: Int)] {
    try await database.read { db in
      let expression = ContactOrder.account.expression
      return try Row.fetchAll(
        db,
        sql: """
          SELECT \(expression) AS label, COUNT(*) AS total
          FROM contact c GROUP BY label ORDER BY label ASC
          """
      ).map {
        // Decoded rather than subscripted, which traps on a value of the wrong kind.
        (
          label: try $0.decode(String?.self, forColumn: "label") ?? "",
          count: try $0.decode(Int.self, forColumn: "total")
        )
      }
    }
  }

  /// How many contacts came from `source`, counting the ones switched off.
  ///
  /// Counted with the switched-off ones because this is what a bulk removal of that source
  /// would remove, and a figure that leaves some out is a confirmation that undercounts.
  package func count(source: ContactSource) async throws -> Int {
    try await database.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM contact WHERE source = ?",
        arguments: [source.rawValue]) ?? 0
    }
  }

  /// Deletes every contact a client created (`.local`), and says how many went.
  ///
  /// **The address book is untouched by construction**: every account configured in
  /// Contacts — iCloud, Google, on this Mac — is `.macOS`, and the predicate names only
  /// `.local`. This exists to recover an index a client has flooded, such as one built by an
  /// address-book sync that ran before `mergeLocal` folded re-sent contacts together and
  /// left a copy of the whole book per sync.
  ///
  /// The contacts' switches go with them, unlike a re-index of the address book: a
  /// client-created id is a fresh UUID, so a switch naming one can never name anything again.
  /// Addresses cascade.
  ///
  /// The pictures those contacts uploaded are reported rather than removed: the files are
  /// `ContactAvatarStore`'s, and the caller removes them. Which ones nothing names any
  /// longer is decided here, inside the transaction and in one pass over the table, because
  /// asking `isAvatarReferenced(_:)` once per picture is one table scan per picture, and an
  /// index a sync has flooded holds thousands.
  ///
  /// One transaction, so a lookup sees all of them or none of them.
  @discardableResult
  package func removeClientContacts() async throws -> ClientContactRemoval {
    try await mutate { db -> ClientContactRemoval in
      let source = ContactSource.local.rawValue
      let pictures = try String.fetchAll(
        db,
        sql: """
          SELECT DISTINCT avatar_hash FROM contact
          WHERE source = ? AND avatar_hash IS NOT NULL
          """, arguments: [source])
      try db.execute(
        sql: """
          DELETE FROM contact_disabled
          WHERE contact_id IN (SELECT id FROM contact WHERE source = ?)
          """, arguments: [source])
      try db.execute(sql: "DELETE FROM contact WHERE source = ?", arguments: [source])
      // The contact rows alone: SQLite does not count what a foreign key cascades to.
      let removed = db.changesCount
      guard !pictures.isEmpty else {
        return ClientContactRemoval(removed: removed, unreferencedAvatarHashes: [])
      }
      let stillNamed = Set(
        try String.fetchAll(
          db, sql: "SELECT DISTINCT avatar_hash FROM contact WHERE avatar_hash IS NOT NULL"))
      return ClientContactRemoval(
        removed: removed,
        unreferencedAvatarHashes: pictures.filter { !stillNamed.contains($0) })
    }
  }

  /// What `removeClientContacts()` removed.
  package struct ClientContactRemoval: Sendable, Equatable {
    /// How many contacts went.
    package let removed: Int
    /// The uploaded pictures those contacts named and no remaining contact does.
    package let unreferencedAvatarHashes: [String]
  }
}
