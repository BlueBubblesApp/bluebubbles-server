//  ContactIndex
//  Address -> contact, as an indexed lookup.
//
//  This lookup is on the hot path: it runs once per handle during message serialization, so
//  a 2000-contact address book must not cost a map rebuild plus four suffix scans per
//  message.
//
//  The matching RULE is preserved exactly, because it is what makes "+1 (555) 010-1234" in
//  the address book match "5550101234" from chat.db: strip non-alphanumerics, then try the
//  full string as a suffix, then drop one leading character, then two, then three. First
//  match wins. That last part matters: dropping up to three leading characters is how a
//  country code and a trunk prefix get tolerated, and it is also why the match is fuzzy
//  enough to occasionally pick the wrong contact. We keep the behavior; fixing it would
//  change which name a client displays.
//
//  The cost: because SQLite can range-scan a prefix but not a suffix, the
//  normalized address is stored REVERSED and indexed, so "ends with these digits" becomes a
//  prefix range on an index: four indexed probes instead of four scans over a map that no
//  longer has to be built at all.
//
//  The record it stores is `ContactRecord.swift`; the spelling it stores it under is
//  `AddressNormalizer.swift`. Choosing what is served, and removing what clients uploaded,
//  is `ContactIndex+Administration.swift`; the list revision, the served page and a
//  contact's uploaded picture are `ContactIndex+ChangeTracking.swift`.
//
//  See `docs/agents/architecture.md`.

import BBCore
import BBPersistence
import Foundation
import GRDB

// MARK: - The index

package actor ContactIndex {

  /// The index's reads. Internal rather than private for the extensions in other files.
  ///
  /// Reads only, by construction: a write goes through `mutate(_:)`, which is what keeps the
  /// lookup cache from answering with a contact the write just changed. Holding the database
  /// itself here would let a write in any extension compile without that step, so each write
  /// would have to remember it by hand.
  let database: Reads

  /// The database, for `mutate(_:)` and the rebuild's blocking writes. Never handed out.
  private let storage: AppDatabase

  /// Small, bounded, and keyed by the query address. Serialization asks for the same
  /// handles repeatedly within one response, so this absorbs the burst without holding a
  /// full contact list in memory.
  private var lookupCache: BoundedCache<String, ContactRecord?>

  /// How many times the index has been written, as far as the cache is concerned.
  ///
  /// Locked rather than actor state because `Rebuild.commit()` is synchronous and runs off
  /// the actor, inside the Contacts enumeration; it advances this itself, so a rebuild that
  /// commits invalidates the cache whether or not its caller remembers to say so.
  private let generation: Locked<UInt64>
  /// The generation `lookupCache` was filled under. Behind `generation`, the cache is stale.
  private var cachedGeneration: UInt64 = 0

  /// Called after a lookup has resolved and before it caches what it found. Nil everywhere but
  /// a test, which uses it to commit a write inside the window `generation` guards.
  private var afterResolving: (@Sendable () async -> Void)?

  package init(database: AppDatabase, cacheCapacity: Int = 512) {
    self.storage = database
    self.database = Reads(database: database)
    self.generation = Locked(0)
    self.lookupCache = BoundedCache(capacity: cacheCapacity, ttl: .seconds(300))
  }

  /// What the index may do to `app.db` outside `mutate(_:)`: read.
  struct Reads: Sendable {
    fileprivate let database: AppDatabase

    func read<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
      try await database.read(block)
    }
  }

  // MARK: Lookup

  /// The hot path. Four indexed range probes, shortest-drop last, first match wins.
  package func findContact(address: String) async throws -> ContactRecord? {
    let generation = currentGeneration()
    // Double optional on purpose: the outer says "cached", the inner says "cached as no
    // match". Caching a miss is most of the value here: an unknown number is looked up
    // once per message otherwise.
    if let cached = lookupCache[address] { return cached }

    let kind = AddressNormalizer.classify(address)
    let normalized = AddressNormalizer.normalize(address, kind: kind)
    guard !normalized.isEmpty else { return nil }

    let result = try await resolve(normalized: normalized, kind: kind)
    if let afterResolving { await afterResolving() }
    // The actor is reentrant, so a write can commit while `resolve` is suspended, and what
    // came back may predate it. Cached, that answer would outlive the write by the whole TTL,
    // a renamed contact served under its old name for five minutes. It is still RETURNED:
    // it was true when it was read, and this caller asked before the write.
    if self.generation.withLock({ $0 }) == generation {
      lookupCache.insert(result, for: address)
    }
    return result
  }

  /// The generation now, with the cache emptied first if it was filled under an older one.
  private func currentGeneration() -> UInt64 {
    let current = generation.withLock { $0 }
    if current != cachedGeneration {
      lookupCache.removeAll()
      cachedGeneration = current
    }
    return current
  }

  /// Writes to the index, then invalidates every cached lookup.
  ///
  /// The one write path, so no write can forget the second half. Internal rather than private
  /// for the extensions in other files.
  func mutate<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
    // Invalidated even when the write throws: a transaction that failed changed nothing, and
    // a cache emptied for nothing costs one lookup per address.
    defer { invalidateCache() }
    return try await storage.write(block)
  }

  /// Sets the hook `findContact(address:)` calls between resolving and caching. For a test.
  func setAfterResolving(_ hook: (@Sendable () async -> Void)?) {
    afterResolving = hook
  }

  private func resolve(normalized: String, kind: AddressKind) async throws -> ContactRecord? {
    // An email is matched WHOLE: by equality, not by a zero-drop suffix probe.
    //
    // The distinction is not pedantic. Normalization strips non-alphanumerics, so
    // `a@example.com` becomes "aexamplecom" and `bba@example.com` becomes
    // "bbaexamplecom". The second ends with the first, so a suffix match (even with
    // drop == 0) resolves one person's address to another person's contact. Only an
    // equality probe is correct here.
    if kind == .email {
      return try await matchExactReversed(AddressNormalizer.reversed(normalized), kind: .email)
    }

    for drop in [0, 1, 2, 3] {
      guard normalized.count > drop else { break }
      let candidate = String(normalized.dropFirst(drop))
      // Below this length a suffix match is noise, not a match: without the floor a
      // 3-digit tail matches every contact in the book.
      guard candidate.count >= 4 else { break }

      if let contact = try await matchSuffix(candidate) { return contact }
    }
    return nil
  }

  /// `normalized LIKE '%candidate'`, expressed as an indexed prefix range on `reversed`.
  ///
  /// The upper bound is the prefix with its last scalar incremented, which is the standard
  /// way to turn a prefix match into a half-open range a B-tree can seek. Falls back to an
  /// equality probe when that increment would overflow.
  private func matchSuffix(_ candidate: String) async throws -> ContactRecord? {
    let prefix = AddressNormalizer.reversed(candidate)
    guard let upperBound = Self.rangeUpperBound(of: prefix) else {
      return try await matchExactReversed(prefix, kind: .phone)
    }

    return try await database.read { db in
      // Ordered by source so macOS Contacts wins over Google over local when several
      // contacts carry the same number, deterministically.
      try Self.firstContact(
        db,
        """
        FROM contact_address a
        JOIN contact c ON c.id = a.contact_id
        WHERE a.kind = ?
          AND a.reversed >= ? AND a.reversed < ?
          AND \(Self.enabledPredicate)
        ORDER BY c.source ASC, LENGTH(a.normalized) ASC, c.id ASC
        LIMIT 1
        """, arguments: [AddressKind.phone.rawValue, prefix, upperBound])
    }
  }

  private func matchExactReversed(_ prefix: String, kind: AddressKind) async throws
    -> ContactRecord?
  {
    try await database.read { db in
      try Self.firstContact(
        db,
        """
        FROM contact_address a
        JOIN contact c ON c.id = a.contact_id
        WHERE a.kind = ?
          AND a.reversed = ?
          AND \(Self.enabledPredicate)
        ORDER BY c.source ASC, c.id ASC
        LIMIT 1
        """, arguments: [kind.rawValue, prefix])
    }
  }

  /// Batch form for serializing a page of messages.
  ///
  /// NOT one query: it is a loop over the deduplicated addresses, one lookup each. What the
  /// batching actually buys is the deduplication
  /// — a page of a hundred messages in one conversation is one lookup, not a hundred — and
  /// a single call site instead of one per serializer. Worth making a real batch if a page
  /// ever spans enough distinct addresses for it to matter.
  package func findContacts(addresses: [String]) async throws -> [String: ContactRecord] {
    var result: [String: ContactRecord] = [:]
    for address in Set(addresses) {
      if let contact = try await findContact(address: address) {
        result[address] = contact
      }
    }
    return result
  }

  // MARK: Ingest

  /// Stores the given contacts, replacing the address rows of each one that changed. A
  /// contact identical to what is stored is left as it is; see `write`.
  ///
  /// Called with a bounded batch from a streaming enumeration: never with the whole
  /// address book. The caller drives `CNContactStore.enumerateContacts` and hands batches
  /// here, so peak memory is the batch, not the address book.
  package func upsert(_ contacts: [ContactRecord], now: Date = Date()) async throws {
    guard !contacts.isEmpty else { return }

    // Any cached miss could now be a hit; `mutate` is what says so.
    try await mutate { db in
      try ContactIndex.write(contacts, to: db, into: .live, now: now)
    }
  }

  /// Stores a client-supplied contact, merging it into the local contact it describes, and
  /// returns what is now stored.
  ///
  /// **A client re-sends the same contact, and that must not add a row.** The Android app's
  /// automatic contact sync posts its whole address book on every sync. A blind insert under
  /// a fresh id adds another full copy of that address book each time, every copy a separate
  /// row in the contacts page and a separate candidate in name resolution.
  ///
  /// Which local contact a record describes: the one with the same `externalID` when the
  /// record carries one, otherwise the one with the same first name, last name and display
  /// name, an absent part matching an empty one. That triple is the local contact's identity
  /// in the reference too, where it is a unique key. The cost is that two people stored with
  /// exactly the same name and no external id are one contact holding both their addresses.
  ///
  /// On a match the record keeps the matched contact's id (so its Served switch stays where
  /// it was), takes the incoming names, and ADDS any address it does not already hold; an
  /// address is never removed by a create, because a client that sends one number for a
  /// contact is not saying the others are gone. More than one match can only be copies
  /// written before this merge existed, so they are folded into the oldest, addresses and
  /// all, which heals an index on the next sync rather than refusing every entry.
  ///
  /// Only `.local` contacts are candidates: the address book is replaced wholesale by a
  /// re-index, and a client must not write into it.
  ///
  /// **The uploaded picture follows the same rule as an address.** A record that names one
  /// (`avatarHash`) replaces whatever the matched contact had. A record that names none
  /// keeps the stored one under `.keepStored`, which is what a re-sent contact with no
  /// picture means on the v1 wire: the client left the field out, it did not ask for the
  /// picture to go. `.removeStored` is the explicit removal.
  ///
  /// One transaction, so two uploads arriving together cannot both find nothing and both
  /// insert.
  package func mergeLocal(
    _ record: ContactRecord, absentAvatar: AbsentAvatar = .keepStored, now: Date = Date()
  ) async throws -> LocalMerge {
    try await mutate { db -> LocalMerge in
      let matches = try Self.localMatches(for: record, in: db)
      guard let survivor = matches.first else {
        try Self.write([record], to: db, into: .live, now: now)
        return LocalMerge(contact: record, supersededAvatarHashes: [])
      }

      let everything = matches + [record]
      let merged = ContactRecord(
        id: survivor.id,
        source: .local,
        firstName: record.firstName,
        lastName: record.lastName,
        displayName: record.displayName,
        nickname: record.nickname ?? survivor.nickname,
        birthday: record.birthday ?? survivor.birthday,
        externalID: record.externalID ?? survivor.externalID,
        phoneNumbers: Self.union(everything.map(\.phoneNumbers), kind: .phone),
        emailAddresses: Self.union(everything.map(\.emailAddresses), kind: .email),
        account: record.account ?? survivor.account,
        avatarHash: record.avatarHash
          ?? (absentAvatar == .keepStored ? matches.lazy.compactMap(\.avatarHash).first : nil)
      )
      try Self.write([merged], to: db, into: .live, now: now)

      let copies = Array(matches.dropFirst().map(\.id))
      for batch in copies.chunked(into: Self.sqlChunkSize) {
        let placeholders = SQLPlaceholders.list(batch.count)
        try db.execute(
          sql: "DELETE FROM contact WHERE id IN (\(placeholders))",
          arguments: StatementArguments(batch))
        // A copy's switch goes with it: the row it named no longer exists.
        try db.execute(
          sql: "DELETE FROM contact_disabled WHERE contact_id IN (\(placeholders))",
          arguments: StatementArguments(batch))
      }
      var superseded: [String] = []
      for hash in matches.compactMap(\.avatarHash)
      where hash != merged.avatarHash && !superseded.contains(hash) {
        superseded.append(hash)
      }
      return LocalMerge(contact: merged, supersededAvatarHashes: superseded)
    }
  }

  /// What a merged record that names no picture means for the picture already stored.
  package enum AbsentAvatar: Sendable, Equatable {
    case keepStored
    case removeStored
  }

  /// What `mergeLocal(_:absentAvatar:now:)` stored, and what it stopped naming.
  package struct LocalMerge: Sendable {
    /// The contact as it is now stored.
    package let contact: ContactRecord
    /// The uploaded pictures the matched contacts named and the stored one does not.
    ///
    /// Handed back because only the merge knows which contacts it matched, and the file
    /// store is not the index's to touch: the caller removes each one that
    /// `isAvatarReferenced(_:)` says no other contact names.
    package let supersededAvatarHashes: [String]
  }

  /// The local contacts `record` describes, oldest first; see
  /// `mergeLocal(_:absentAvatar:now:)`.
  private static func localMatches(
    for record: ContactRecord, in db: Database
  ) throws -> [ContactRecord] {
    let rows: [Row]
    if let externalID = record.externalID, !externalID.isEmpty {
      rows = try Row.fetchAll(
        db,
        sql: """
          SELECT \(contactColumns) FROM contact c
          WHERE c.source = ? AND c.external_id = ? ORDER BY c.rowid
          """,
        arguments: [ContactSource.local.rawValue, externalID])
    } else {
      rows = try Row.fetchAll(
        db,
        sql: """
          SELECT \(contactColumns) FROM contact c
          WHERE c.source = ?
            AND COALESCE(c.first_name, '') = ?
            AND COALESCE(c.last_name, '') = ?
            AND COALESCE(c.display_name, '') = ?
          ORDER BY c.rowid
          """,
        arguments: [
          ContactSource.local.rawValue, record.firstName ?? "", record.lastName ?? "",
          record.displayName ?? "",
        ])
    }
    return try hydrate(rows: rows, db: db)
  }

  /// Every address in `lists`, first spelling kept, one per lookup key.
  ///
  /// By the normalized key rather than the raw string, because the index stores one address
  /// row per key and contact: "+1 (202) 555-0143" and "+12025550143" are one address, and
  /// keeping both spellings would only have the second overwrite the first on write.
  private static func union(_ lists: [[String]], kind: AddressKind) -> [String] {
    var seen: Set<String> = []
    var result: [String] = []
    for address in lists.joined() {
      let key = AddressNormalizer.normalize(address, kind: kind)
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      result.append(address)
    }
    return result
  }

  /// Begins replacing every contact from `source`, beside the live index.
  ///
  /// **A replacement is built where nobody reads it and swapped in whole.** Deleting the
  /// address-book rows and then inserting the new ones a batch at a time, each batch its own
  /// transaction, shows every lookup in between (every message serialized while a large
  /// address book is read) a partial index: names missing for contacts not yet reached, and
  /// an EMPTY one in the first moment. A pass that fails or is canceled part-way would leave
  /// that partial index in place until the next one.
  ///
  /// So the batches go into two TEMPORARY tables, private to this database's one connection
  /// and named per rebuild, and `Rebuild.commit()` replaces the live rows in ONE transaction.
  /// A reader sees the old index or the new one, never a mixture, and a rebuild that is
  /// abandoned changes nothing. Memory stays one batch: the staged rows are SQLite's to hold,
  /// in its temporary file, not this process's.
  ///
  /// `nonisolated` and synchronous for the Contacts enumeration callback, which cannot await.
  /// Named per rebuild, so two at once (a refresh asked for while the service is re-reading)
  /// stage apart and each commits a whole address book.
  package nonisolated func beginRebuild(of source: ContactSource) throws -> Rebuild {
    let rebuild = Rebuild(database: storage, source: source, generation: generation)
    try storage.writeSynchronously { db in try rebuild.create(in: db) }
    return rebuild
  }

  /// A replacement for one source's contacts, being built. See `beginRebuild(of:)`.
  ///
  /// Finished by exactly one of `commit()` or `discard()`.
  package struct Rebuild: Sendable {

    fileprivate let database: AppDatabase
    fileprivate let source: ContactSource
    /// Internal rather than fileprivate for the test that compares them with the live tables.
    let tables: Tables
    /// The ids `commit()` has to write, held for the length of its transaction.
    fileprivate let changed: String
    /// The index's; see `ContactIndex.generation`.
    fileprivate let generation: Locked<UInt64>

    fileprivate init(database: AppDatabase, source: ContactSource, generation: Locked<UInt64>) {
      self.database = database
      self.source = source
      self.generation = generation
      // Generated here, never from input, which is what makes interpolating it into SQL
      // safe.
      let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      self.tables = Tables(
        contact: "temp.contact_rebuild_\(token)",
        address: "temp.contact_address_rebuild_\(token)")
      self.changed = "temp.contact_changed_\(token)"
    }

    /// The staging pair, DERIVED from the live tables as they are on this database.
    ///
    /// Keyed as the live tables are, so the same upsert writes both and a contact listed
    /// twice, or a number listed twice on one contact, collapses the same way. Read from the
    /// live schema rather than written out, because a hand-written copy is a fifth statement
    /// of four migrations: a column a migration added and the copy lacked made every rebuild
    /// throw. What is copied is every column with its type, `NOT NULL` and default, and the
    /// primary key. What is not is foreign keys and indexes: a temporary table cannot name a
    /// table in `main`, and nothing reads the staging pair by anything but its key.
    fileprivate func create(in db: Database) throws {
      try db.execute(
        sql: try ContactIndex.stagingDefinition(of: "contact", as: tables.contact, in: db))
      try db.execute(
        sql: try ContactIndex.stagingDefinition(of: "contact_address", as: tables.address, in: db))
    }

    /// Stages one batch. Bounded by the caller, never the whole address book.
    package func add(_ contacts: [ContactRecord], now: Date = Date()) throws {
      guard !contacts.isEmpty else { return }
      try database.writeSynchronously { db in
        try ContactIndex.write(contacts, to: db, into: tables, now: now)
      }
    }

    /// Makes the live contacts from this source match the staged ones, in one transaction,
    /// writing only what differs.
    ///
    /// **A contact whose digest is unchanged is not touched.** Rewriting every row on every
    /// pass moves every `updated_at`, so a client holding a copy of the list is told the whole
    /// address book changed each time the server starts, and an old disk rewrites thousands
    /// of rows to arrive where it began. An address book that has not changed commits with no
    /// row written to `contact` or `contact_address` at all.
    ///
    /// Three steps: remove this source's contacts that are no longer staged, which cascades to
    /// their addresses; work out which staged contacts are new or carry a different
    /// `content_hash`; write those rows and replace their addresses. A stored digest of NULL
    /// is a row from before the digest existed and matches nothing, so it is written once.
    ///
    /// `contact_disabled` is untouched: it is keyed on the contact id and deliberately carries
    /// no foreign key, so a contact the person switched off stays off. The write is an upsert
    /// for the reason `write` is one: an id present from another source is taken over rather
    /// than refused, and because the digest covers the source, that row always counts as
    /// changed and its old addresses go with it.
    package func commit() throws {
      // Advanced after the transaction, whether or not anything moved: a lookup that read the
      // old rows and has not cached them yet must not, and the caller has nothing to remember.
      defer { generation.withLock { $0 &+= 1 } }
      try database.writeSynchronously { db in
        try db.execute(
          sql: """
            DELETE FROM contact
            WHERE source = ? AND id NOT IN (SELECT id FROM \(tables.contact))
            """, arguments: [source.rawValue])

        // Decided before any row is written, because the upsert below makes every digest
        // match and the address rows could no longer tell which contacts moved.
        try db.execute(
          sql: """
            CREATE TABLE \(changed) AS
            SELECT s.id AS id FROM \(tables.contact) s
            WHERE NOT EXISTS (
              SELECT 1 FROM contact c WHERE c.id = s.id AND c.content_hash = s.content_hash)
            """)
        let anyChanged =
          try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM \(changed))") ?? false
        if anyChanged {
          // The `WHERE` is also SQLite's own requirement: an upsert over a SELECT needs
          // one, or the parser reads `ON` as a join constraint.
          let columns = ContactIndex.contactWriteColumnList
          try db.execute(
            sql: """
              INSERT INTO contact (\(columns))
              SELECT \(columns)
              FROM \(tables.contact) WHERE id IN (SELECT id FROM \(changed))
              ON CONFLICT(id) DO UPDATE SET \(ContactIndex.contactUpdateAssignments)
              """)
          try db.execute(
            sql: """
              DELETE FROM contact_address
              WHERE contact_id IN (SELECT id FROM \(changed))
              """)
          let addressColumns = ContactIndex.addressWriteColumnList
          try db.execute(
            sql: """
              INSERT OR REPLACE INTO contact_address (\(addressColumns))
              SELECT \(addressColumns) FROM \(tables.address)
              WHERE contact_id IN (SELECT id FROM \(changed))
              """)
        }
        try drop(in: db)
      }
    }

    /// Abandons the rebuild. The live index is exactly as it was.
    ///
    /// A failure here is not reported, and nothing is lost by it: the staging tables are
    /// temporary, so they go when the connection closes, and the next rebuild stages under
    /// names of its own.
    package func discard() {
      try? database.writeSynchronously { db in try drop(in: db) }
    }

    private func drop(in db: Database) throws {
      try db.execute(sql: "DROP TABLE IF EXISTS \(tables.contact)")
      try db.execute(sql: "DROP TABLE IF EXISTS \(tables.address)")
      try db.execute(sql: "DROP TABLE IF EXISTS \(changed)")
    }
  }

  /// Which pair of tables a write lands in: the live index, or a rebuild's staging pair.
  struct Tables: Sendable {
    let contact: String
    let address: String

    static let live = Tables(contact: "contact", address: "contact_address")
  }

  /// Invalidates the lookup cache.
  ///
  /// Every write through this type already does: `mutate(_:)` calls this, and
  /// `Rebuild.commit()` advances the generation itself. What is left for a caller is a write
  /// this type did not make, which is a restore replacing the contact tables wholesale.
  package func invalidateCache() {
    generation.withLock { $0 &+= 1 }
    _ = currentGeneration()
  }

  // MARK: Columns

  /// Every `contact` column a write names, in the order `write` binds them.
  ///
  /// ONE list for the targeted upsert and the rebuild's copy, so a column cannot reach one and
  /// not the other: missing from the copy, a rebuild never wrote it while a targeted write
  /// did. `ContactStagingSchemaTests` holds it to the live table, so a migration that adds a
  /// column and leaves it out of here fails a test rather than silently going unwritten.
  static let contactWriteColumns = [
    "id", "source", "first_name", "last_name", "display_name", "nickname", "birthday",
    "external_id", "account_kind", "account_name", "search_haystack", "content_hash",
    "has_avatar", "avatar_hash", "updated_at",
  ]

  /// Every `contact_address` column a write names, in the order `write` binds them.
  static let addressWriteColumns = ["normalized", "reversed", "kind", "contact_id", "raw"]

  static let contactWriteColumnList = contactWriteColumns.joined(separator: ", ")
  static let addressWriteColumnList = addressWriteColumns.joined(separator: ", ")

  /// `SET` for an upsert on `id`: every other column taken from the incoming row.
  static let contactUpdateAssignments =
    contactWriteColumns
    .filter { $0 != "id" }
    .map { "\($0) = excluded.\($0)" }
    .joined(separator: ", ")

  /// A `CREATE TABLE` for `staging` with the columns and primary key `live` has here.
  ///
  /// Internal rather than private for the test that compares the result with the live table.
  static func stagingDefinition(of live: String, as staging: String, in db: Database) throws
    -> String
  {
    let columns = try db.columns(in: live)
    let primaryKey = try db.primaryKey(live).columns
    var parts = columns.map { column -> String in
      var part = "\(column.name.quotedDatabaseIdentifier) \(column.type)"
      if column.isNotNull { part += " NOT NULL" }
      if let defaultValue = column.defaultValueSQL { part += " DEFAULT \(defaultValue)" }
      return part
    }
    parts.append(
      "PRIMARY KEY (\(primaryKey.map(\.quotedDatabaseIdentifier).joined(separator: ", ")))")
    return "CREATE TABLE \(staging) (\(parts.joined(separator: ", ")))"
  }

  /// Writes each contact that is new or differs from what is stored, and skips the rest.
  ///
  /// **`updated_at` moves only when the contact did.** The upsert's `WHERE` compares the
  /// stored `content_hash` with the incoming one, so a contact written again unchanged keeps
  /// its row, its timestamp and its address rows exactly as they are. That is what makes
  /// `updated_at` a change marker a client can sync against, and what keeps a re-sent contact
  /// from costing a row write. `IS NOT` rather than `<>`: a stored digest of NULL is a row
  /// from before the digest existed, and it has to compare as different, once.
  fileprivate static func write(
    _ contacts: [ContactRecord], to db: Database, into tables: Tables, now: Date
  ) throws {
    for contact in contacts {
      try db.execute(
        sql: """
          INSERT INTO \(tables.contact) (\(contactWriteColumnList))
          VALUES (\(SQLPlaceholders.list(contactWriteColumns.count)))
          ON CONFLICT(id) DO UPDATE SET \(contactUpdateAssignments)
          WHERE content_hash IS NOT excluded.content_hash
          """,
        // In `contactWriteColumns` order.
        arguments: [
          contact.id, contact.source.rawValue, contact.firstName, contact.lastName,
          contact.displayName, contact.nickname, contact.birthday,
          contact.externalID, contact.account?.kind.rawValue, contact.account?.name,
          // Written on every upsert, so a contact re-indexed after a rename is findable
          // by the new name and not by the old one.
          ContactSearchText.haystack(for: contact),
          contact.contentHash, contact.hasAvatar, contact.avatarHash,
          now,
        ])
      // Nothing was written, so the stored contact is this one: the digest covers its
      // addresses, and they are already in place.
      guard db.changesCount > 0 else { continue }

      // Delete-then-insert rather than diffing: a contact's address list is small,
      // and diffing would have to handle a number moving between contacts.
      try db.execute(
        sql: "DELETE FROM \(tables.address) WHERE contact_id = ?",
        arguments: [contact.id]
      )

      let addresses =
        contact.phoneNumbers.map { ($0, AddressKind.phone) }
        + contact.emailAddresses.map { ($0, AddressKind.email) }

      for (raw, kind) in addresses {
        let normalized = AddressNormalizer.normalize(raw, kind: kind)
        guard !normalized.isEmpty else { continue }
        // `raw` alongside the key, because the key is lossy BY DESIGN: it strips
        // everything that is not alphanumeric so that "+1 (555) 010-1234" and
        // "5550101234" collide. Storing only the key meant every read, including
        // GET /api/v1/contact, handed back `personnameexample.com` for an address the
        // user entered as `person.name@example.com`.
        try db.execute(
          sql: """
            INSERT OR REPLACE INTO \(tables.address) (\(addressWriteColumnList))
            VALUES (\(SQLPlaceholders.list(addressWriteColumns.count)))
            """,
          // In `addressWriteColumns` order.
          arguments: [
            normalized, AddressNormalizer.reversed(normalized),
            kind.rawValue, contact.id, raw,
          ])
      }
    }
  }

  /// Removes contacts by identifier. Address rows cascade.
  package func remove(ids: [String]) async throws {
    guard !ids.isEmpty else { return }
    try await mutate { db in
      for batch in ids.chunked(into: Self.sqlChunkSize) {
        let placeholders = SQLPlaceholders.list(batch.count)
        try db.execute(
          sql: "DELETE FROM contact WHERE id IN (\(placeholders))",
          arguments: StatementArguments(batch)
        )
      }
    }
  }

  /// Drops everything from one source without touching the others: how a full re-index of
  /// macOS Contacts runs without discarding Google or locally-created contacts.
  package func removeAll(source: ContactSource) async throws {
    try await mutate { db in
      try db.execute(
        sql: "DELETE FROM contact WHERE source = ?", arguments: [source.rawValue]
      )
    }
  }

  /// The count `count()` gives, again after every commit that touches the contact table,
  /// whichever path wrote it: an address book pass, a client's upload, a source removed.
  ///
  /// For a screen that shows the count and has nothing else to tell it the index moved. The
  /// first element is the count now. A plain stream, so a follower does not import GRDB.
  package nonisolated func changes() -> AsyncThrowingStream<Int, any Error> {
    storage.changes(buffering: .newestOnly) { db in
      try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM contact c WHERE \(Self.enabledPredicate)")
        ?? 0
    }
  }

  /// How many contacts this server would serve.
  ///
  /// Excludes the ones switched off, because this backs `GET /contact/count` and a count that
  /// disagrees with the list it counts is worse than no count.
  package func count() async throws -> Int {
    try await database.read { db in
      try Int.fetchOne(
        db, sql: "SELECT COUNT(*) FROM contact c WHERE \(Self.enabledPredicate)") ?? 0
    }
  }

  /// Accepts the id as STORED or as SERIALIZED, which are not the same for an address-book
  /// record.
  ///
  /// One table holds both sources, so an address-book row is keyed `macos:<identifier>` to
  /// keep it from colliding with a client-created one. The reference has two stores and sends
  /// the bare identifier, so that is what goes on the wire, and a client that reads an `id`
  /// from `GET /contact` and hands it back to `PUT`, `DELETE` or `/contact/:id/avatar` sends
  /// the bare form. Looking up only the stored form would 404 every address-book contact the
  /// client had just been given.
  package func contact(id: String) async throws -> ContactRecord? {
    try await database.read { db in
      // Exact first: a client-created id is stored as it is serialized, and an id that
      // already carries the prefix must not be prefixed twice.
      let candidates =
        id.hasPrefix(Self.addressBookPrefix)
        ? [id] : [id, Self.addressBookPrefix + id]
      for candidate in candidates {
        if let contact = try Self.firstContact(
          db, "FROM contact c WHERE c.id = ?", arguments: [candidate])
        {
          return contact
        }
      }
      return nil
    }
  }

  /// Whether any contact names the uploaded picture stored under `hash`.
  ///
  /// Asked before a picture's file is removed: the store is content-addressed, so two
  /// contacts given the same picture share one file, and removing it for the first would
  /// take it from the second.
  package func isAvatarReferenced(_ hash: String) async throws -> Bool {
    try await database.read { db in
      try Bool.fetchOne(
        db, sql: "SELECT EXISTS (SELECT 1 FROM contact WHERE avatar_hash = ?)",
        arguments: [hash]) ?? false
    }
  }

  /// Which of `ids` have never been through an index pass that records whether a picture
  /// exists.
  ///
  /// A row written before the change-tracking columns existed has `has_avatar` 0 because
  /// that is the column's default, not because Contacts said so, and it stays that way until
  /// the next index pass rewrites it. `content_hash` is written by every pass and is NULL
  /// only on such a row, so it is what tells "no picture" from "nobody asked". A reader that
  /// skips contacts with no picture asks this first, or every picture in the address book
  /// disappears from clients between an upgrade and the first pass after it.
  package func idsWithUnknownAvatarState(among ids: [String]) async throws -> Set<String> {
    guard !ids.isEmpty else { return [] }
    return try await database.read { db in
      var unknown: Set<String> = []
      for batch in ids.chunked(into: Self.sqlChunkSize) {
        let placeholders = SQLPlaceholders.list(batch.count)
        unknown.formUnion(
          try String.fetchAll(
            db,
            sql: """
              SELECT id FROM contact
              WHERE id IN (\(placeholders)) AND content_hash IS NULL
              """,
            arguments: StatementArguments(batch)))
      }
      return unknown
    }
  }

  /// Namespaces an address-book record's primary key. Storage only; never on the wire.
  package static let addressBookPrefix = "macos:"

  /// Every contact, paged. Used by GET /api/v1/contact, which must still return the full
  /// list; but it streams a page at a time rather than materializing everything.
  /// One contact by its identifier in the source system.
  ///
  /// Distinct from `contact(id:)`, which takes our own row id. External identifiers are
  /// what a client that synced from Google or the address book already holds, and looking
  /// one up is how it avoids creating a duplicate.
  package func contact(externalID: String) async throws -> ContactRecord? {
    try await database.read { db in
      try Self.firstContact(
        db, "FROM contact c WHERE c.external_id = ? LIMIT 1", arguments: [externalID])
    }
  }

  package func page(limit: Int, offset: Int) async throws -> [ContactRecord] {
    try await database.read { db in
      let rows = try Row.fetchAll(
        db,
        sql: """
          SELECT \(Self.contactColumns)
          FROM contact c WHERE \(Self.enabledPredicate) ORDER BY c.id LIMIT ? OFFSET ?
          """, arguments: [limit, offset])
      return try Self.hydrate(rows: rows, db: db)
    }
  }

  /// A contact the user has switched off.
  ///
  /// **Disabling reaches NAME RESOLUTION, not just the contact endpoints.** That is the
  /// stronger reading of "do not serve this contact" and it is the one chosen: a message from
  /// a disabled contact shows the raw address in every client and in notifications, because
  /// this predicate is on the lookups that turn a handle into a name as well as on the lists.
  ///
  /// Written as `NOT EXISTS` rather than `NOT IN`: `NOT IN` against a subquery that can yield
  /// NULL answers NULL for every row, which would serve nobody at all.
  static let enabledPredicate =
    "NOT EXISTS (SELECT 1 FROM contact_disabled d WHERE d.contact_id = c.id)"

  // MARK: Internals

  /// The `contact` columns `hydrate(row:addresses:)` reads, over the alias `c`.
  ///
  /// One list for every read that builds a record, so a column added to `ContactRecord`
  /// reaches the single lookups and the pages together. A read that left it out would hand
  /// back a record with that field silently nil, on that path only.
  static let contactColumns = """
    c.id, c.source, c.first_name, c.last_name, c.display_name, c.nickname,
    c.birthday, c.external_id, c.account_kind, c.account_name,
    c.has_avatar, c.avatar_hash, c.updated_at
    """

  /// The first contact a statement finds, hydrated with its addresses, or nil.
  ///
  /// `tail` is the statement after its `SELECT` list: a `FROM` that joins `contact` as `c`,
  /// and whatever filters, orders and limits it.
  ///
  /// Internal rather than private for `ContactIndex+ChangeTracking.swift`.
  static func firstContact(
    _ db: Database, _ tail: String, arguments: StatementArguments
  ) throws -> ContactRecord? {
    guard
      let row = try Row.fetchOne(
        db, sql: "SELECT \(contactColumns) \(tail)", arguments: arguments)
    else { return nil }
    return try hydrate(row: row, db: db)
  }

  /// The address as it was entered, falling back to the lookup key.
  ///
  /// Rows written before `raw` existed have none, and there is nothing to recover it from:
  /// the original was never stored. They read as they did before until the next re-index,
  /// which is strictly better than dropping them.
  private static func address(_ row: Row) throws -> String? {
    try row.decode(String?.self, forColumn: "raw")
      ?? row.decode(String?.self, forColumn: "normalized")
  }

  /// A PAGE of contacts, with their addresses read in one query.
  ///
  /// `hydrate(row:db:)` asks for one contact's addresses, which is right for a single lookup
  /// and wrong for a list: a page of a hundred cost a hundred and one queries, and the number
  /// grew with the page rather than staying put. One `IN` clause, grouped in memory.
  ///
  /// Order is the caller's: the rows come back in whatever the query's `ORDER BY` decided, and
  /// a page is a window onto that ordering, so this must not re-sort them.
  ///
  /// Every cell is DECODED, never read through GRDB's subscript, whose `try!` ends the
  /// process on a value of the wrong kind or a NULL where a value is required. A row like
  /// that cannot be written by this type or restored from an archive
  /// (`contacts.requireContactID`, `ContactsArchive`), so meeting one is a database somebody
  /// edited by hand, and the read throws to its caller rather than trapping.
  ///
  /// Internal rather than private for `ContactIndex+ChangeTracking.swift`.
  /// Maximum bound parameters per `IN (...)` statement, well below SQLite's variable ceiling.
  static let sqlChunkSize = 500

  static func hydrate(rows: [Row], db: Database) throws -> [ContactRecord] {
    guard !rows.isEmpty else { return [] }
    let ids = try rows.map { try $0.decode(String.self, forColumn: "id") }
    var addressesByContact: [String: [Row]] = [:]
    for batch in ids.chunked(into: Self.sqlChunkSize) {
      let placeholders = SQLPlaceholders.list(batch.count)
      let addressRows = try Row.fetchAll(
        db,
        sql: """
          SELECT contact_id, normalized, raw, kind FROM contact_address
          WHERE contact_id IN (\(placeholders))
          """,
        arguments: StatementArguments(batch)
      )
      for row in addressRows {
        addressesByContact[try row.decode(String.self, forColumn: "contact_id"), default: []]
          .append(row)
      }
    }
    return try zip(rows, ids).map { row, id in
      try hydrate(row: row, addresses: addressesByContact[id] ?? [])
    }
  }

  private static func hydrate(row: Row, db: Database) throws -> ContactRecord {
    let id = try row.decode(String.self, forColumn: "id")
    let addresses = try Row.fetchAll(
      db,
      sql: "SELECT normalized, raw, kind FROM contact_address WHERE contact_id = ?",
      arguments: [id]
    )
    return try hydrate(row: row, addresses: addresses)
  }

  /// Builds one record from a contact row and the addresses already read for it, decoding
  /// each cell; see `hydrate(rows:db:)`.
  ///
  /// The shared half of the two above, so a single lookup and a page cannot drift into
  /// describing the same contact differently.
  private static func hydrate(row: Row, addresses: [Row]) throws -> ContactRecord {
    let id = try row.decode(String.self, forColumn: "id")

    let accountName = try row.decode(String?.self, forColumn: "account_name")
    let account: ContactAccount? = try row.decode(String?.self, forColumn: "account_kind")
      .flatMap(ContactAccount.Kind.init(rawValue:))
      .map { ContactAccount(kind: $0, name: accountName) }

    var phoneNumbers: [String] = []
    var emailAddresses: [String] = []
    for address in addresses {
      guard let value = try Self.address(address) else { continue }
      switch try address.decode(Int?.self, forColumn: "kind") {
      case AddressKind.phone.rawValue: phoneNumbers.append(value)
      case AddressKind.email.rawValue: emailAddresses.append(value)
      default: continue
      }
    }

    return ContactRecord(
      id: id,
      source: ContactSource(rawValue: try row.decode(Int?.self, forColumn: "source") ?? 0)
        ?? .local,
      firstName: try row.decode(String?.self, forColumn: "first_name"),
      lastName: try row.decode(String?.self, forColumn: "last_name"),
      displayName: try row.decode(String?.self, forColumn: "display_name"),
      nickname: try row.decode(String?.self, forColumn: "nickname"),
      birthday: try row.decode(String?.self, forColumn: "birthday"),
      externalID: try row.decode(String?.self, forColumn: "external_id"),
      phoneNumbers: phoneNumbers,
      emailAddresses: emailAddresses,
      account: account,
      hasAvatar: try row.decode(Bool?.self, forColumn: "has_avatar") ?? false,
      avatarHash: try row.decode(String?.self, forColumn: "avatar_hash"),
      updatedAt: try row.decode(Date?.self, forColumn: "updated_at")
    )
  }

  /// The exclusive upper bound for a prefix range: the prefix with its final scalar
  /// incremented. Returns nil when the last scalar cannot be incremented, in which case
  /// the caller falls back to an equality probe.
  static func rangeUpperBound(of prefix: String) -> String? {
    guard let last = prefix.unicodeScalars.last else { return nil }
    guard last.value < 0x10FFFF, let next = Unicode.Scalar(last.value + 1) else { return nil }
    var scalars = String.UnicodeScalarView(prefix.unicodeScalars.dropLast())
    scalars.append(next)
    return String(scalars)
  }
}
