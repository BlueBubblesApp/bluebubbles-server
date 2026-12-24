//  ContactReader
//  Every read of the contact index: listings, search, lookups by address and id, names, and
//  the pictures a read can carry.
//
//  Two shapes of list. The v1 list carries every picture inline as base64 and has no way to
//  say "nothing changed", so a client pays for the whole address book and its images on
//  every connect. The v2 list carries no images and a revision to compare, and a picture is
//  read one at a time, each with a tag to revalidate against. Both read here, so a contact a
//  person switched off is left out of both by the same lookups.
//
//  Every serving read asks the Contacts switch first (`ContactsSwitch`); the two reads the
//  Contacts page administers the index by (`accountLabels`, `clientContactCount`) do not,
//  for the reason `ContactWriter.setEnabled(_:ids:)` gives.

import BBContacts
import BBCore
import BBSerialization
import Foundation
import Logging

package struct ContactReader: Sendable {

  private let index: ContactIndex
  private let ingestor: @Sendable () async -> ContactsIngestor?
  private let avatars: ContactAvatarStore
  private let gate: ContactsSwitch
  private let logger: Logger

  init(
    index: ContactIndex, ingestor: @escaping @Sendable () async -> ContactsIngestor?,
    avatars: ContactAvatarStore, gate: ContactsSwitch, logger: Logger
  ) {
    self.index = index
    self.ingestor = ingestor
    self.avatars = avatars
    self.gate = gate
    self.logger = logger
  }

  // MARK: - Listing

  /// - Parameters are clamped for the same reason every other paged read here clamps: the
  ///   value reaches `LIMIT ?`, and SQLite reads a negative LIMIT as no limit at all, so
  ///   `?limit=-1` returned the entire address book in one response.
  package func list(limit: Int = 1000, offset: Int = 0) async throws -> [ContactRecord] {
    try await gate.require()
    let page = Page(limit: limit, offset: offset)
    return try await index.page(limit: page.limit, offset: page.offset)
  }

  /// One page of contacts matching a query, with how many match in total.
  ///
  /// Separate from `list` rather than growing it: `list` backs `GET /api/v1/contact`, whose
  /// shape is frozen, and this exists for a reader that pages: the app's Contacts screen.
  /// Reading the whole address book and filtering it in memory is the memory cost, and
  /// asking `list` for five thousand when it clamps to a thousand silently drops contacts
  /// from a larger address book, with the row that says the list is capped disagreeing with
  /// the read that capped it.
  ///
  /// Clamped for the same reason `list` is: the value reaches `LIMIT ?`, and SQLite reads a
  /// negative LIMIT as no limit at all.
  package func search(
    query: String = "",
    order: ContactIndex.ContactOrder = .name,
    direction: SortDirection = .ascending,
    limit: Int = 100,
    offset: Int = 0,
    including inclusion: ContactIndex.ContactInclusion = .enabledOnly
  ) async throws -> ContactIndex.ContactPage {
    try await gate.require()
    let page = Page(limit: limit, offset: offset)
    return try await index.search(
      query: query, order: order, direction: direction,
      limit: page.limit, offset: page.offset,
      including: inclusion
    )
  }

  package func count() async throws -> Int {
    try await gate.require()
    return try await index.count()
  }

  /// How many contacts clients have uploaded, switched off or not. Not gated: it is the
  /// Contacts page's, which administers the index rather than serving it.
  package func clientContactCount() async throws -> Int {
    try await index.count(source: .local)
  }

  /// The Account labels in the index, with their counts, for the bulk control. Not gated,
  /// for the reason `clientContactCount` gives.
  package func accountLabels() async throws -> [(label: String, count: Int)] {
    try await index.accountLabels()
  }

  // MARK: - Lookups

  /// Contacts for specific addresses.
  ///
  /// Batched through `findContacts` rather than looped: this backs the client's initial
  /// sync, which asks about every participant in every chat at once, and one query per
  /// address there is the difference between a fast start and a visibly slow one.
  ///
  /// Addresses with no match are OMITTED rather than returned as null entries: the
  /// current server does the same, and a client reads absence as "no contact".
  package func find(addresses: [String]) async throws -> [ContactRecord] {
    try await gate.require()
    let matches = try await index.findContacts(addresses: addresses)
    // Deduplicated by contact id: two addresses belonging to one person would otherwise
    // return that person twice.
    var seen = Set<String>()
    var results: [ContactRecord] = []
    for address in addresses {
      guard let record = matches[address], !seen.contains(record.id) else { continue }
      seen.insert(record.id)
      results.append(record)
    }
    return results
  }

  package func contact(id: String) async throws -> ContactRecord? {
    try await gate.require()
    return try await index.contact(id: id)
  }

  /// The contact a client stored under its own identifier, or nil for none.
  package func contact(externalID: String) async throws -> ContactRecord? {
    try await gate.require()
    return try await index.contact(externalID: externalID)
  }

  /// Display names for addresses, for UI that shows who a conversation is with.
  ///
  /// Keyed by the address as it was ASKED FOR, not as the contact stores it: the caller
  /// has the raw address in hand and needs to look the answer back up by it.
  ///
  /// An address with no contact is OMITTED, and that is the whole fallback story: a server
  /// that was never granted contact access has no address-book rows to match, so every
  /// lookup misses, the map comes back empty, and a caller that falls back to the raw
  /// address is already doing the right thing. There is no separate permission check to
  /// make here, and adding one would only be a second way to get the same answer wrong.
  package func displayNames(for addresses: [String]) async throws -> [String: String] {
    try await gate.require()
    return try await index.findContacts(addresses: addresses)
      .compactMapValues { ContactInterface.displayName(for: $0) }
      .filter { !$0.value.isEmpty }
  }

  // MARK: - The v1 page, with its pictures inline

  /// A page of contacts on the wire, with their pictures when `extraProperties` asks.
  ///
  /// **Fetched on demand, and only when asked.** The ingest deliberately does not request
  /// `CNContactImageDataKey` (see `ContactsIngest.indexKeys`: bulk-loading every avatar is
  /// the memory pathology it avoids) so the index has no image data to hand back. This is
  /// the on-demand path for the one page a client asked about; without it a client falls
  /// back to one HTTP request per contact.
  ///
  /// A contact whose image cannot be read is simply absent from the result: the wire field
  /// defaults to `""`, which is what the reference sends for an avatar-less contact, so a
  /// failure here costs a picture and never the request.
  ///
  /// **A contact a client created answers with the picture that client uploaded**, read from
  /// `ContactAvatarStore` by the digest on its row. The reference stores an uploaded `avatar`
  /// and returns it, base64, on these reads; a server that returns `""` for one loses the
  /// picture for every other device on the account, which only ever had this copy.
  ///
  /// - Parameter extraProperties: the request's raw value, comma-separated. Matched on a
  ///   contained substring like every other relation list on this API.
  package func serialize(page records: [ContactRecord], extraProperties: String?) async
    -> [JSONValue]
  {
    let request = ContactInterface.avatarRequest(extraProperties)
    guard request.uploaded || request.addressBook else {
      return records.map { ContactInterface.serialize($0) }
    }
    let images = await avatars(for: records, request: request)
    return records.map { ContactInterface.serialize($0, avatar: images[$0.id]) }
  }

  /// The pictures for a page, base64, keyed by contact id. A contact with none is absent.
  ///
  /// **What is alive at once is the encoded page and at most a hundred pictures' bytes.**
  /// The response needs every picture as base64 text, so that much is the floor; the bytes
  /// they were encoded from are not needed past the encoding, and holding them until the
  /// page is done makes the peak the page twice over. An uploaded picture is read, encoded
  /// and released one at a time, and the address book's are encoded inside the chunk that
  /// read them.
  ///
  /// Internal rather than private for the test that holds a shared picture to one read.
  func avatars(
    for records: [ContactRecord], request: ContactInterface.AvatarRequest
  ) async -> [String: String] {
    var result: [String: String] = [:]

    if request.uploaded {
      // By digest, so contacts sharing a picture share one read and one string.
      var encodedByHash: [String: String] = [:]
      for record in records {
        guard let hash = record.avatarHash else { continue }
        if let encoded = encodedByHash[hash] {
          result[record.id] = encoded
        } else if let data = avatars.data(hash: hash) {
          let encoded = data.base64EncodedString()
          encodedByHash[hash] = encoded
          result[record.id] = encoded
        }
      }
    }

    guard request.addressBook, let ingestor = await ingestor() else { return result }
    let candidates = Self.addressBookPictureCandidates(
      records, unknown: await unknownAvatarState(among: records))
    let identifiers = candidates.compactMap(\.externalID)
    let images = ingestor.thumbnailData(identifiers: identifiers) {
      $0.base64EncodedString()
    }
    for record in candidates {
      guard let identifier = record.externalID, let encoded = images[identifier] else { continue }
      result[record.id] = encoded
    }
    return result
  }

  /// The contacts on a page that Contacts is asked for a picture.
  ///
  /// **Only address-book contacts the index does not know to have none.** Asking Contacts
  /// is the expensive half of this read: a fetch by identifier per contact, on a disk that
  /// may be spinning. Most of an address book has no picture, and the index pass records
  /// which (`hasAvatar`, from Contacts' own image-available flag), so a page of a thousand
  /// asks about the few dozen that have one.
  ///
  /// A contact a client created is never asked about. Its `externalID` is the CLIENT's
  /// identifier for it, which names nothing in this Mac's address book, and a sync uploads
  /// thousands of them.
  ///
  /// - Parameter unknown: the ids whose `hasAvatar` no index pass has decided; see
  ///   `ContactIndex.idsWithUnknownAvatarState(among:)`. Those are asked about regardless.
  static func addressBookPictureCandidates(
    _ records: [ContactRecord], unknown: Set<String>
  ) -> [ContactRecord] {
    records.filter { record in
      record.source == .macOS && record.externalID != nil
        && (record.hasAvatar || unknown.contains(record.id))
    }
  }

  /// The address-book contacts on a page whose "no picture" is the column's default and
  /// not a finding.
  private func unknownAvatarState(among records: [ContactRecord]) async -> Set<String> {
    let undecided = records.filter { $0.source == .macOS && !$0.hasAvatar }.map(\.id)
    guard !undecided.isEmpty else { return [] }
    do {
      return try await index.idsWithUnknownAvatarState(among: undecided)
    } catch {
      // Every one of them is asked about instead: a failed read here costs time, and
      // treating them as known would cost their pictures.
      logger.debug(
        "Could not tell which contacts have an undecided picture state; asking for all",
        metadata: ["contacts": .stringConvertible(undecided.count)])
      return Set(undecided)
    }
  }

  // MARK: - The v2 list

  /// The revision of the served list, for answering "is my copy current" without the list.
  package func listRevision() async throws -> String {
    try await gate.require()
    return try await index.listRevision()
  }

  /// One page of the served list, with the revision and total it was read under.
  ///
  /// Clamped for the reason `list(limit:offset:)` is: the value reaches `LIMIT ?`, and
  /// SQLite reads a negative LIMIT as no limit at all.
  package func listing(limit: Int = 1000, offset: Int = 0) async throws -> ContactIndex.ServedPage {
    try await gate.require()
    let page = Page(limit: limit, offset: offset)
    return try await index.servedPage(limit: page.limit, offset: page.offset)
  }

  // MARK: - One picture

  /// Resolves `identifier` to a served contact and says where its picture is.
  ///
  /// A contact id first, as stored or as serialized, because that is what a client holding
  /// the list has. A phone number or email after that, for a client that has a handle and
  /// no contact. Both lookups leave out a contact the person switched off, so its picture is
  /// served no more than its name is.
  package func avatarSource(for identifier: String) async throws -> ContactInterface.AvatarSource {
    try await gate.require()
    var record = try await index.servedContact(id: identifier)
    if record == nil { record = try await index.findContact(address: identifier) }
    guard let record else {
      throw InterfaceError.notFound("no contact matches that id or address")
    }
    switch record.source {
    case .local:
      guard let hash = record.avatarHash else {
        throw InterfaceError.notFound("that contact has no avatar")
      }
      return .uploaded(hash: hash)
    case .macOS:
      guard let identifier = record.externalID else {
        throw InterfaceError.notFound("that contact has no avatar")
      }
      return .addressBook(identifier: identifier)
    }
  }

  /// The picture `source` names.
  ///
  /// The address book's is read from `CNContactStore` per contact, never during the index
  /// pass: loading every picture there is the memory cost the index avoids by holding none.
  package func avatar(from source: ContactInterface.AvatarSource) async throws
    -> ContactInterface.Avatar
  {
    switch source {
    case .uploaded(let hash):
      guard let data = avatars.data(hash: hash) else {
        throw InterfaceError.notFound("that contact has no avatar")
      }
      return ContactInterface.Avatar(data: data, tag: hash)
    case .addressBook(let identifier):
      guard let ingestor = await ingestor() else { throw ContactsServiceUnavailable.error }
      guard let data = try ingestor.thumbnailData(identifier: identifier) else {
        throw InterfaceError.notFound("that contact has no avatar")
      }
      return ContactInterface.Avatar(data: data)
    }
  }
}

extension ContactInterface {

  /// Where a contact's picture is read from, decided before any image bytes are.
  package enum AvatarSource: Sendable, Equatable {
    /// A picture a client uploaded, by its digest: the name of its file.
    case uploaded(hash: String)
    /// The address book's thumbnail, by the contact's identifier in Contacts.
    case addressBook(identifier: String)

    /// The entity tag when it is known without reading the picture.
    ///
    /// An uploaded picture's digest is on the contact's row, so a client holding a current
    /// copy is answered with no file read. The address book has no such digest: its tag is
    /// a digest of the thumbnail's bytes, which costs the one image read.
    package var knownTag: String? {
      switch self {
      case .uploaded(let hash): hash
      case .addressBook: nil
      }
    }
  }

  /// A contact's picture, with what a response says about it.
  package struct Avatar: Sendable, Equatable {
    package let data: Data
    /// From the bytes; see `ContactAvatarStore.contentType(of:)`.
    package let contentType: String
    /// The lowercase hex SHA-256 of `data`.
    package let tag: String

    /// Describes `data` from its own bytes. JPEG is the fallback because it is what
    /// Contacts hands back for a thumbnail, and the only source that reaches here with
    /// bytes the store would not recognize.
    init(data: Data, tag: String? = nil) {
      self.data = data
      self.contentType = ContactAvatarStore.contentType(of: data) ?? "image/jpeg"
      self.tag = tag ?? ContactAvatarStore.hash(of: data)
    }
  }
}
