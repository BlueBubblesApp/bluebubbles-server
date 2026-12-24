//  ContactWriter
//  Every write to the contact index: the contacts clients create, update and delete, alone
//  and in batches; vCard import; the pictures clients upload; and which contacts are served.
//
//  **A picture is a file and a row, and every write that can store or remove one runs inside
//  one gate** (`avatarWrites`). The store is content-addressed, so two contacts may share a
//  file, and nothing makes the file step and the row step atomic. Overlapped, clearing the
//  picture from one contact can remove the file between another contact's upload finding it
//  already stored and that contact's row naming it, which leaves a row naming no file.
//
//  This server never writes to the address book: a contact read from Contacts can be
//  switched off here and updated into a client copy, never edited in place.

import BBContacts
import BBCore
import Foundation
import Logging

package struct ContactWriter: Sendable {

  private let index: ContactIndex
  /// Where the pictures clients upload are kept. A value with a default rather than an
  /// optional: the store is a directory, and it exists whether or not Contacts is granted.
  private let avatars: ContactAvatarStore
  private let gate: ContactsSwitch
  private let logger: Logger

  init(index: ContactIndex, avatars: ContactAvatarStore, gate: ContactsSwitch, logger: Logger) {
    self.index = index
    self.avatars = avatars
    self.gate = gate
    self.logger = logger
  }

  /// One picture write at a time, across every `ContactWriter` in the process.
  ///
  /// Static because the store is a directory the whole process shares: two writers over it
  /// (the server's, and a test's or a tool's beside it) holding a gate each would protect
  /// nothing. Every write that can store or remove a picture runs inside it, the v1 contact
  /// writes included: a gate that only half the writers take protects nothing either.
  static let avatarWrites = OneAtATime()

  // MARK: - Choosing what is served

  /// Switches contacts off, or back on.
  ///
  /// A disabled contact is served nowhere: not by `GET /contact`, not by the count, and not by
  /// the lookup that turns a phone number into a name — so a message from them shows the raw
  /// address in every client. That is the point of the feature and the thing to say out loud
  /// wherever it is offered, because the symptom is easy to mistake for a broken index.
  ///
  /// Administering the list is allowed while the integration is switched off, unlike reading
  /// it: the integration being off already means nothing is served, and refusing to let
  /// somebody fix their selection until they turn serving back on is a locked door with the
  /// key behind it.
  package func setEnabled(_ enabled: Bool, ids: [String]) async throws {
    try await index.setEnabled(enabled, ids: ids)
  }

  /// Switches every contact under one Account label off, or back on, and says how many moved.
  @discardableResult
  package func setEnabled(_ enabled: Bool, accountLabel: String) async throws -> Int {
    try await index.setEnabled(enabled, accountLabel: accountLabel)
  }

  /// Deletes every contact a client uploaded, leaving the address book alone, and says how
  /// many went.
  ///
  /// Allowed while the integration is switched off, for the reason `setEnabled` gives: it
  /// administers the index rather than serving it.
  ///
  /// Nothing tells a client. A client that syncs its address book again uploads it again,
  /// and `create` merges what it re-sends, so the index ends with one copy of each contact.
  ///
  /// The pictures those contacts uploaded go with them, each one that no remaining contact
  /// names: a picture is a file, and a file nothing names is disk nobody gets back.
  @discardableResult
  package func removeClientContacts() async throws -> Int {
    let (index, avatars) = (index, avatars)
    // Inside the picture-write gate, so an upload cannot find one of these files already
    // stored in the moment before it is removed.
    let removal = try await Self.avatarWrites.run {
      let removal = try await index.removeClientContacts()
      for hash in removal.unreferencedAvatarHashes { avatars.remove(hash: hash) }
      return removal
    }
    logger.notice("Deleted \(removal.removed) client-uploaded contacts")
    return removal.removed
  }

  // MARK: - Importing

  /// Imports a vCard file's contents, as a client uploads an export: the raw file, not JSON.
  ///
  /// Refused before the integration's switch is asked, in this order: bytes that are not
  /// UTF-8, then a file with no card this parser can use. A file of nothing usable stores
  /// nothing and says so rather than answering an empty success.
  package func importVCardFile(_ file: Data) async throws -> [ContactRecord] {
    guard let text = String(data: file, encoding: .utf8) else {
      throw InterfaceError.invalidRequest("the vCard file is not valid UTF-8")
    }
    let cards = VCard.parse(text)
    guard !cards.isEmpty else {
      throw InterfaceError.invalidRequest("no usable contacts in that file")
    }
    return try await importVCards(cards)
  }

  /// Stores parsed vCards as local contacts and returns what was stored.
  ///
  /// Each card becomes a NEW record with a fresh id: a vCard carries no identity this index
  /// recognizes, so an import is always additive.
  package func importVCards(_ cards: [VCard]) async throws -> [ContactRecord] {
    try await gate.require()
    let records = cards.map { card in
      ContactRecord(
        id: UUID().uuidString,
        source: .local,
        firstName: card.firstName,
        lastName: card.lastName,
        displayName: card.displayName,
        nickname: card.nickname,
        birthday: card.birthday,
        externalID: card.externalID,
        phoneNumbers: card.phoneNumbers,
        emailAddresses: card.emailAddresses
      )
    }
    try await index.upsert(records)
    return records
  }

  // MARK: - One contact

  /// Creates a client-supplied contact, or adds to the local one it describes.
  ///
  /// A create of a contact that is already stored MERGES into it rather than adding a row:
  /// clients that sync an address book re-send every contact on every sync. Which contact it
  /// describes is `ContactIndex.mergeLocal(_:absentAvatar:now:)`'s decision: the same
  /// `externalID` when the draft carries one, otherwise the same name.
  ///
  /// The draft's picture is stored and named by the contact; see
  /// `ContactInterface.ContactDraft.AvatarUpload` for what each case does to one already
  /// stored.
  package func create(_ draft: ContactInterface.ContactDraft) async throws -> ContactRecord {
    try await gate.require()
    return try await Self.avatarWrites.run { try await createLocked(draft) }
  }

  /// `create(_:)`, inside the picture-write gate; see `avatarWrites`.
  private func createLocked(_ draft: ContactInterface.ContactDraft) async throws -> ContactRecord {
    // Validated before the picture is stored, so a draft that is refused leaves no file.
    var record = try Self.record(from: draft)
    let avatar = store(draft.avatar)
    if case .stored(let hash) = avatar {
      record.avatarHash = hash
      record.hasAvatar = true
    }
    let merge: ContactIndex.LocalMerge
    do {
      merge = try await index.mergeLocal(
        record, absentAvatar: avatar == .keep ? .keepStored : .removeStored)
    } catch {
      // The picture was stored for a row that was never written.
      if let hash = record.avatarHash { await discardUnreferenced([hash]) }
      throw error
    }
    await discardUnreferenced(merge.supersededAvatarHashes)
    return merge.contact
  }

  package func update(id: String, _ draft: ContactInterface.ContactDraft) async throws
    -> ContactRecord
  {
    try await gate.require()
    return try await Self.avatarWrites.run { try await updateLocked(id: id, draft) }
  }

  /// `update(id:_:)`, inside the picture-write gate; see `avatarWrites`.
  private func updateLocked(
    id: String, _ draft: ContactInterface.ContactDraft
  ) async throws -> ContactRecord {
    // 400, NOT 404, and the sentence is the reference's own.
    //
    // The reference's update and delete routes answer an unknown contact ID with a 400
    // "Validation Error" whose `error.message` is "No contact found with the ID: <id>". A
    // 404 "Database Error" is a different status AND a different error type for the same
    // request, so a client branching on either sees a failure mode that does not exist on
    // the reference.
    //
    // The corpus records both routes against a contact that IS present, so the replay
    // compares only the success path; the miss is held by the interface tests instead.
    guard let existing = try await index.contact(id: id) else {
      throw InterfaceError.invalidRequest("No contact found with the ID: \(id)")
    }
    // A partial merge, which is what the v1 wire does and a recorded update holds: an
    // entry carrying only names answers with the contact's addresses still on it. A field
    // the entry leaves out keeps its stored value, and the addresses it carries are ADDED
    // to the stored ones, never a replacement for them. Replacing instead would refuse an
    // entry that names only what changed (a new picture, a corrected name), and would drop
    // every address a client did not think to send back.
    //
    // Written under the STORED id, not the one the client sent. They differ for an
    // address-book record: the wire carries the bare identifier and storage keys it
    // `macos:<identifier>`, and upserting under the bare form would write a SECOND row
    // rather than update the one just found.
    var record = ContactRecord(
      id: existing.id,
      source: .local,
      firstName: draft.firstName ?? existing.firstName,
      lastName: draft.lastName ?? existing.lastName,
      displayName: draft.displayName ?? existing.displayName,
      nickname: draft.nickname ?? existing.nickname,
      birthday: draft.birthday ?? existing.birthday,
      externalID: draft.externalID ?? existing.externalID,
      phoneNumbers: Self.adding(draft.phoneNumbers, to: existing.phoneNumbers, kind: .phone),
      emailAddresses: Self.adding(
        draft.emailAddresses, to: existing.emailAddresses, kind: .email),
      // Not from the address book: it arrived through this endpoint.
      account: ContactAccount(kind: .server)
    )
    // The picture follows the same rule: left out, it is kept.
    switch store(draft.avatar) {
    case .keep: record.avatarHash = existing.avatarHash
    case .clear: record.avatarHash = nil
    case .stored(let hash): record.avatarHash = hash
    }
    record.hasAvatar = record.avatarHash != nil
    do {
      try await index.upsert([record])
    } catch {
      // A picture stored for this update is named by no row.
      if let hash = record.avatarHash, hash != existing.avatarHash {
        await discardUnreferenced([hash])
      }
      throw error
    }
    if let replaced = existing.avatarHash, replaced != record.avatarHash {
      await discardUnreferenced([replaced])
    }
    return record
  }

  package func delete(id: String) async throws {
    try await gate.require()
    try await Self.avatarWrites.run { try await deleteLocked(id: id) }
  }

  /// `delete(id:)`, inside the picture-write gate; see `avatarWrites`.
  private func deleteLocked(id: String) async throws {
    // 400 with the reference's sentence; see `updateLocked` above for why.
    guard let existing = try await index.contact(id: id) else {
      throw InterfaceError.invalidRequest("No contact found with the ID: \(id)")
    }
    // Removed by the STORED id, for the same reason `update` writes by it: a bare
    // address-book identifier matches no row, so the delete would report success and
    // remove nothing.
    try await index.remove(ids: [existing.id])
    if let hash = existing.avatarHash { await discardUnreferenced([hash]) }
  }

  /// `stored` with each of `added` it does not already hold, stored spellings first.
  ///
  /// Compared by the lookup key, as the index stores them: "+1 (202) 555-0143" and
  /// "+12025550143" are one address, and adding the second spelling would only have it
  /// overwrite the first on write.
  private static func adding(
    _ added: [String], to stored: [String], kind: AddressKind
  ) -> [String] {
    var seen = Set(stored.map { AddressNormalizer.normalize($0, kind: kind) })
    var result = stored
    for address in added {
      let key = AddressNormalizer.normalize(address, kind: kind)
      guard !key.isEmpty, seen.insert(key).inserted else { continue }
      result.append(address)
    }
    return result
  }

  /// The record a draft describes, or the reason it describes none.
  private static func record(from draft: ContactInterface.ContactDraft) throws -> ContactRecord {
    guard draft.firstName != nil || draft.lastName != nil || draft.displayName != nil else {
      throw InterfaceError.invalidRequest(
        "a contact needs at least one of firstName, lastName or displayName")
    }
    guard !draft.phoneNumbers.isEmpty || !draft.emailAddresses.isEmpty else {
      throw InterfaceError.invalidRequest(
        "a contact needs at least one phone number or email address")
    }

    return ContactRecord(
      id: UUID().uuidString,
      source: .local,
      firstName: draft.firstName,
      lastName: draft.lastName,
      displayName: draft.displayName,
      nickname: draft.nickname,
      birthday: draft.birthday,
      externalID: draft.externalID,
      phoneNumbers: draft.phoneNumbers,
      emailAddresses: draft.emailAddresses,
      // Not from the address book: it arrived through this endpoint.
      account: ContactAccount(kind: .server)
    )
  }

  // MARK: - Batches
  //
  // `POST /contact`, `PUT /contact` and `DELETE /contact` are BATCH routes: the reference
  // returns an array, and reports the bad entries in `metadata.errors` while committing the
  // rest. Both halves matter to a client. The shape is what a parser breaks on; the
  // partial-success behavior is what an address-book sync depends on, because one malformed
  // entry in a hundred otherwise costs the other ninety-nine.

  package func create(
    batch drafts: [ContactInterface.ContactDraft]
  ) async throws -> ContactInterface.BatchOutcome<ContactRecord> {
    try await gate.require()
    var created: [ContactRecord] = []
    var failures: [ContactInterface.BatchOutcome<ContactRecord>.Failure] = []
    for (index, draft) in drafts.enumerated() {
      do {
        created.append(try await create(draft))
      } catch {
        failures.append(.init(index: index, message: DiagnosticText.sentence(for: error)))
      }
    }
    logBatch("Contacts created", succeeded: created.count, failed: failures.count)
    return ContactInterface.BatchOutcome(succeeded: created, failures: failures)
  }

  /// - Parameter entries: each contact with the id it updates. Where the caller named no
  ///   id the entry's `externalID` finds the contact, as it does on the v1 wire; an entry
  ///   with neither fails, and no other entry with it.
  package func update(
    batch entries: [(id: String?, draft: ContactInterface.ContactDraft)]
  ) async throws -> ContactInterface.BatchOutcome<ContactRecord> {
    try await gate.require()
    var updated: [ContactRecord] = []
    var failures: [ContactInterface.BatchOutcome<ContactRecord>.Failure] = []
    for (index, entry) in entries.enumerated() {
      do {
        let id: String
        if let named = entry.id {
          id = named
        } else if let externalID = entry.draft.externalID, !externalID.isEmpty {
          guard let found = try await self.index.contact(externalID: externalID) else {
            throw InterfaceError.invalidRequest(
              "No contact found with the externalId: \(externalID)")
          }
          id = found.id
        } else {
          throw InterfaceError.invalidRequest("an `id` or an `externalId` is required")
        }
        updated.append(try await update(id: id, entry.draft))
      } catch {
        failures.append(.init(index: index, message: DiagnosticText.sentence(for: error)))
      }
    }
    logBatch("Contacts updated", succeeded: updated.count, failed: failures.count)
    return ContactInterface.BatchOutcome(succeeded: updated, failures: failures)
  }

  /// - Parameter ids: the contacts to delete; nil where the caller named none, which fails
  ///   that entry and no other.
  package func delete(batch ids: [String?]) async throws -> ContactInterface.BatchOutcome<String> {
    try await gate.require()
    var deleted: [String] = []
    var failures: [ContactInterface.BatchOutcome<String>.Failure] = []
    for (index, id) in ids.enumerated() {
      guard let id else {
        failures.append(.init(index: index, message: "`id` is required"))
        continue
      }
      do {
        try await delete(id: id)
        deleted.append(id)
      } catch {
        failures.append(.init(index: index, message: DiagnosticText.sentence(for: error)))
      }
    }
    logBatch("Contacts deleted", succeeded: deleted.count, failed: failures.count)
    return ContactInterface.BatchOutcome(succeeded: deleted, failures: failures)
  }

  /// Counts only. A contact is a person by definition, so nothing from the record goes in.
  private func logBatch(_ what: String, succeeded: Int, failed: Int) {
    logger.info(
      "\(what)",
      metadata: [
        "succeeded": .stringConvertible(succeeded),
        "failed": .stringConvertible(failed),
      ])
  }

  // MARK: - A picture on its own (v2)

  /// Stores `image` as the picture of the client-created contact `id`, and returns the
  /// contact as it is now stored.
  ///
  /// The bytes are kept exactly as sent, so the digest a client computes over its own copy
  /// is the digest the contact carries. Giving a contact the picture it already has writes
  /// nothing and succeeds. A picture this replaces is removed once no contact names it.
  package func setAvatar(id: String, image: Data) async throws -> ContactRecord {
    try await gate.require()
    let stored = try await uploadedContact(id: id).id
    let (index, avatars) = (index, avatars)
    return try await Self.avatarWrites.run {
      let hash: String
      do {
        hash = try avatars.store(image)
      } catch let refusal as ContactAvatarStore.StoreError {
        // Each refusal is something about the bytes the client sent.
        throw InterfaceError.invalidRequest(refusal.body)
      }
      let change: ContactIndex.AvatarChange?
      do {
        change = try await index.setAvatarHash(hash, id: stored)
      } catch {
        await Self.removeIfUnreferenced(hash, index: index, avatars: avatars)
        throw error
      }
      guard let change else {
        // Deleted between the lookup and the write.
        await Self.removeIfUnreferenced(hash, index: index, avatars: avatars)
        throw InterfaceError.notFound("no contact has that id")
      }
      if let replaced = change.replaced {
        await Self.removeIfUnreferenced(replaced, index: index, avatars: avatars)
      }
      return change.contact
    }
  }

  /// Clears the picture of the client-created contact `id`, and returns the contact as it
  /// is now stored. Clearing a contact that has none writes nothing and succeeds.
  package func removeAvatar(id: String) async throws -> ContactRecord {
    try await gate.require()
    let stored = try await uploadedContact(id: id).id
    let (index, avatars) = (index, avatars)
    return try await Self.avatarWrites.run {
      guard let change = try await index.setAvatarHash(nil, id: stored) else {
        throw InterfaceError.notFound("no contact has that id")
      }
      if let replaced = change.replaced {
        await Self.removeIfUnreferenced(replaced, index: index, avatars: avatars)
      }
      return change.contact
    }
  }

  /// The contact a picture write names, or the reason it cannot take one.
  ///
  /// Looked up with the switched-off contacts included, as the other contact writes are: a
  /// contact that is not being served can still be administered.
  private func uploadedContact(id: String) async throws -> ContactRecord {
    guard let contact = try await index.contact(id: id) else {
      throw InterfaceError.notFound("no contact has that id")
    }
    guard contact.source == .local else {
      throw InterfaceError.invalidRequest(
        "That contact comes from the address book on the Mac, and this server never writes "
          + "to Contacts. Only a contact a client created can be given a picture or have "
          + "one removed; change this one in Contacts.")
    }
    return contact
  }

  /// Removes a picture's file when no contact names it.
  private static func removeIfUnreferenced(
    _ hash: String, index: ContactIndex, avatars: ContactAvatarStore
  ) async {
    // A lookup that fails leaves the file where it is, and the cost is only that file: a
    // later upload of the same picture finds it and writes nothing.
    guard let referenced = try? await index.isAvatarReferenced(hash), !referenced else { return }
    avatars.remove(hash: hash)
  }

  // MARK: - A picture inside a v1 write

  /// What a draft's picture came to once it was stored.
  private enum StoredAvatar: Equatable {
    case keep
    case clear
    case stored(hash: String)
  }

  /// Stores the picture a draft carries and says what the contact's row should name.
  ///
  /// **A picture the store refuses costs the picture and never the contact.** The reference
  /// accepts whatever it is sent, so a write that failed here would turn one oversized
  /// photograph into a contact that never syncs. The contact is written with the picture it
  /// already had, and the refusal is logged with the size alone: a picture is a person, and
  /// nothing about one goes in a log.
  private func store(_ upload: ContactInterface.ContactDraft.AvatarUpload) -> StoredAvatar {
    let bytes: Data
    switch upload {
    case .keep: return .keep
    case .clear: return .clear
    case .picture(let data): bytes = data
    case .encoded(let text):
      // Four characters of text are three bytes of picture, so text this long cannot be a
      // picture the store takes whatever it decodes to, and is not decoded to find out.
      // Twice the limit, to leave room for line breaks a client may have wrapped it with.
      guard text.utf8.count <= ContactAvatarStore.maximumBytes / 3 * 4 * 2 else {
        logRefusedPicture(bytes: text.utf8.count / 4 * 3, reason: "contacts.avatar_too_large")
        return .keep
      }
      bytes = ContactInterface.decodeBase64(text)
      guard !bytes.isEmpty else { return .clear }
    }
    do {
      return .stored(hash: try avatars.store(bytes))
    } catch let error as ContactAvatarStore.StoreError {
      logRefusedPicture(bytes: bytes.count, reason: error.code)
      return .keep
    } catch {
      // The file could not be written: a full disk, or a directory that cannot be made.
      logRefusedPicture(bytes: bytes.count, reason: "contacts.avatar_not_written")
      return .keep
    }
  }

  private func logRefusedPicture(bytes: Int, reason: String) {
    logger.warning(
      "A contact picture was not stored; the contact was written without it",
      metadata: ["bytes": .stringConvertible(bytes), "reason": .string(reason)])
  }

  /// Removes each picture that no contact names any longer.
  ///
  /// The store is content-addressed, so two contacts given the same picture share one file
  /// and the index is asked before each removal. A check that fails leaves the file where
  /// it is: an unused file costs its size, and a removed one that was still named costs a
  /// contact its picture.
  private func discardUnreferenced(_ hashes: [String]) async {
    for hash in Set(hashes) {
      do {
        guard try await !index.isAvatarReferenced(hash) else { continue }
        avatars.remove(hash: hash)
      } catch {
        logger.warning("Could not tell whether a contact picture is still in use; it was kept")
      }
    }
  }
}

extension ContactInterface {

  /// What a batch did, and what it could not do.
  package struct BatchOutcome<Value: Sendable>: Sendable {
    package let succeeded: [Value]
    package let failures: [Failure]

    package init(succeeded: [Value], failures: [Failure]) {
      self.succeeded = succeeded
      self.failures = failures
    }

    /// Which entry did not take, by its position in the batch as given, and why. The
    /// position rather than the entry, so a caller that has to echo what it was sent (the
    /// reference echoes it, and a client sending a hundred contacts has no other way to tell
    /// which one the message is about) echoes its own copy.
    package struct Failure: Sendable {
      package let index: Int
      package let message: String
    }

    /// Projects the successes, keeping the failures as they are. The handler serializes;
    /// the interface does not know what a wire shape is.
    package func map<Other: Sendable>(_ transform: (Value) -> Other) -> BatchOutcome<Other> {
      BatchOutcome<Other>(
        succeeded: succeeded.map(transform),
        failures: failures.map { .init(index: $0.index, message: $0.message) }
      )
    }
  }
}
