//  ContactIndex+ChangeTracking
//  What lets a client keep a copy of the contact list: a revision of everything served, the
//  page that goes with it, the served-only lookup by id, and a contact's uploaded picture.
//
//  **The revision is derived, never stored.** It is a digest over the id, `content_hash` and
//  `updated_at` of every contact this server serves, so it moves when a contact is added,
//  changed, removed or switched on or off, and at no other time, and it is the same after a
//  restart. A counter would have to be bumped by every write path, and the one that forgot
//  would serve a stale list under a current tag. A cheaper derivation, the row count with the
//  latest `updated_at`, misses a removal paired with an addition whenever the clock stands
//  still or steps back between them.
//
//  The cost is one pass over `contact` in storage order, which is what reading the latest
//  `updated_at` costs too, since no index carries that column. The per-row digests are
//  combined with XOR, so the pass needs no `ORDER BY` and with it no walk of the id index.

import BBCore
import BBPersistence
import CryptoKit
import Foundation
import GRDB

extension ContactIndex {

  // MARK: The served list

  /// One page of the served list, with the revision and the total it was read under.
  ///
  /// All three from ONE read. Asked separately, an index pass can commit between them, and
  /// the page then travels under a revision that describes a different list: a client that
  /// stored the pair would be told its copy is current when it is not.
  package struct ServedPage: Sendable {
    package let contacts: [ContactRecord]
    /// Every contact served, before the page was taken.
    package let total: Int
    package let revision: String
  }

  /// The revision of the served list: what a client compares to learn whether its copy of
  /// the list is current, without being sent the list.
  package func listRevision() async throws -> String {
    try await database.read { db in try Self.revision(in: db).revision }
  }

  /// A page of the served list in id order, as `page(limit:offset:)` reads it.
  package func servedPage(limit: Int, offset: Int) async throws -> ServedPage {
    try await database.read { db in
      let (revision, total) = try Self.revision(in: db)
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT \(Self.contactColumns)
          FROM contact c WHERE \(Self.enabledPredicate) ORDER BY c.id LIMIT ? OFFSET ?
          """, arguments: [limit, offset])
      return ServedPage(
        contacts: try Self.hydrate(rows: rows, db: db), total: total, revision: revision)
    }
  }

  /// The digest and the count, from one cursor, holding one row at a time.
  ///
  /// The count leads the revision so the two ends of a sync can be told apart by eye, and so
  /// an empty list has a revision of its own rather than sixteen zero bytes alone.
  private static func revision(in db: Database) throws -> (revision: String, total: Int) {
    var combined = [UInt8](repeating: 0, count: SHA256.byteCount)
    var total = 0
    // `updated_at` as the text SQLite holds, so the digest does not depend on how a date is
    // decoded. A NULL digest is a row from before the digest existed; its timestamp still
    // tells it apart from its next write.
    let rows = try Row.fetchCursor(
      db,
      sql: """
        SELECT c.id, COALESCE(c.content_hash, ''), CAST(c.updated_at AS TEXT)
        FROM contact c WHERE \(enabledPredicate)
        """)
    while let row = try rows.next() {
      var hasher = SHA256()
      for index in 0..<3 {
        let bytes = Array((try row.decode(String?.self, atIndex: index) ?? "").utf8)
        // Length-prefixed, so no two rows can spell the same input between them.
        withUnsafeBytes(of: UInt32(bytes.count).littleEndian) { hasher.update(bufferPointer: $0) }
        hasher.update(data: bytes)
      }
      for (position, byte) in hasher.finalize().enumerated() { combined[position] ^= byte }
      total += 1
    }
    return ("\(total)-\(combined.prefix(16).hexString())", total)
  }

  // MARK: Served-only lookup

  /// The contact with this id, unless it is switched off.
  ///
  /// `contact(id:)` answers for a switched-off contact too, because the routes that
  /// administer a contact have to reach one. A route that SERVES a contact asks here, so a
  /// contact the person switched off is served nowhere, its picture included. Takes the id
  /// as stored or as serialized, as `contact(id:)` does.
  package func servedContact(id: String) async throws -> ContactRecord? {
    try await database.read { db in
      let candidates =
        id.hasPrefix(Self.addressBookPrefix)
        ? [id] : [id, Self.addressBookPrefix + id]
      for candidate in candidates {
        if let contact = try Self.firstContact(
          db, "FROM contact c WHERE c.id = ? AND \(Self.enabledPredicate)",
          arguments: [candidate])
        {
          return contact
        }
      }
      return nil
    }
  }

  // MARK: Uploaded pictures

  /// What `setAvatarHash(_:id:now:)` did.
  package struct AvatarChange: Sendable {
    /// The contact as it is now stored.
    package let contact: ContactRecord
    /// The picture it named before, when that is a different one. Its file is the caller's
    /// to remove, once `isAvatarReferenced(_:)` says no other contact names it.
    package let replaced: String?
  }

  /// Names the picture a contact carries, or clears it with nil, and says what it replaced.
  ///
  /// Nil when no contact has this STORED id. Naming the picture the contact already carries
  /// writes nothing, so `updated_at` stays where it was and the list revision does not move.
  /// Otherwise the digest is rewritten with the row: `content_hash` covers the picture, and
  /// a stale one would have the next `write` of this contact skip a row that had changed.
  package func setAvatarHash(
    _ hash: String?, id: String, now: Date = Date()
  ) async throws -> AvatarChange? {
    // Through `mutate`: the cache holds whole records, and this one's picture fields move.
    try await mutate { db -> AvatarChange? in
      guard
        var contact = try Self.firstContact(
          db, "FROM contact c WHERE c.id = ?", arguments: [id])
      else { return nil }
      let previous = contact.avatarHash
      guard previous != hash else { return AvatarChange(contact: contact, replaced: nil) }

      contact.avatarHash = hash
      contact.hasAvatar = hash != nil
      try db.execute(
        sql: """
          UPDATE contact
          SET avatar_hash = ?, has_avatar = ?, content_hash = ?, updated_at = ?
          WHERE id = ?
          """,
        arguments: [hash, contact.hasAvatar, contact.contentHash, now, id])
      // Read back rather than patched in memory: the timestamp is stored to the
      // millisecond, and the one a caller is handed has to be the one a later read gives.
      guard
        let stored = try Self.firstContact(
          db, "FROM contact c WHERE c.id = ?", arguments: [id])
      else { return nil }
      return AvatarChange(contact: stored, replaced: previous)
    }
  }
}
