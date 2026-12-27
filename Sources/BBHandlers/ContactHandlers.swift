//  ContactHandlers
//  Controllers for the v1 contact routes: the reads, the batch writes and vCard import.
//
//  Each is handed the server's one `ContactInterface` (`register(_:contacts:_:)`), never the
//  message interfaces: contacts live in `app.db` and the address book, and nothing here reads
//  chat.db. The v1 group still declares `.chatDatabase` in the route table, so the router
//  answers these routes 503 without Full Disk Access as it did before; why it is kept is
//  written beside `RouteTable.contact`. The requirement is the table's, and nothing here
//  relies on it.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum ContactHandlers {

  package static func register(
    into registry: inout HandlerRegistry, context: some ContactInterfaceProviding
  ) {
    registerReads(into: &registry, context: context)
    registerWrites(into: &registry, context: context)
  }

  // MARK: - Reads

  private static func registerReads(
    into registry: inout HandlerRegistry, context: some ContactInterfaceProviding
  ) {
    // `extraProperties=avatar` is honored on all three contact reads, which is where the
    // reference reads it (query string on the two GETs, body on `POST /contact/query`).
    // Accepted and ignored, it would hand a client asking for photos contacts with an empty
    // `avatar`, and one more request per contact to fill them in.
    registry.register(.contactList, contacts: context) { request, contacts in
      let records = try await contacts.reader.list(
        limit: try request.read(ContactListInput.limit) ?? 1000,
        offset: try request.read(ContactListInput.offset) ?? 0
      )
      return .data(
        .array(
          await contacts.reader.serialize(
            page: records,
            extraProperties: try request.read(ContactListInput.extraProperties))))
    }

    /// Two shapes on one route: with `addresses`, it resolves them; without, it lists.
    /// That is what the reference does and clients rely on both.
    registry.register(.contactQuery, contacts: context) { request, contacts in
      let values = try request.values()
      // An `addresses` that is not an array is refused, not read as an empty one, which
      // means "list everything"; see `ContactInterface.addresses(v1:)`.
      let addresses = try ContactInterface.addresses(
        v1: try values.read(ContactQueryInput.addresses))
      let records =
        addresses.isEmpty
        ? try await contacts.reader.list(
          limit: try values.read(ContactQueryInput.limit) ?? 1000,
          offset: try values.read(ContactQueryInput.offset) ?? 0
        )
        : try await contacts.reader.find(addresses: addresses)
      // From the BODY here, and it may be a list or a comma-separated string: the reference
      // passes it through `parseWithQuery(body?.extraProperties ?? [], false)`, which takes
      // either.
      let extraProperties = try values.read(ContactQueryInput.extraProperties)
      let extra =
        extraProperties?.arrayValue?.compactMap(\.stringValue).joined(separator: ",")
        ?? extraProperties?.stringValue
      return .data(
        .array(await contacts.reader.serialize(page: records, extraProperties: extra)))
    }

    // 200 with `data: null` for a contact that is not there, NOT a 404. The reference
    // answers `new Success(ctx, { data: null })`, and a client that treats 404 as an error
    // would report a failure for a lookup that worked and found nothing.
    registry.register(.contactFindByExternalID, contacts: context) { request, contacts in
      let externalID = try request.requirePathParameter("externalId")
      guard let record = try await contacts.reader.contact(externalID: externalID) else {
        return .data(.null)
      }
      // `extraProperties` here too, as the reference reads it on this route: the avatar is
      // loaded on demand for the one contact being asked about. See `ContactReader`.
      let serialized = await contacts.reader.serialize(
        page: [record],
        extraProperties: try request.read(ContactFindByExternalIDInput.extraProperties))
      return .data(serialized[0])
    }
  }

  // MARK: - Writes

  private static func registerWrites(
    into registry: inout HandlerRegistry, context: some ContactInterfaceProviding
  ) {
    // Every route goes through `ContactInterface`, never the index directly: the
    // interface is where "the Contacts integration is switched off" is enforced, and a
    // route that reads the index itself keeps serving contacts the user turned off.
    // The three write routes are BATCH routes, and answer with an ARRAY.
    //
    // The reference wraps a bare object into a one-element array, commits every entry it
    // can, and reports the rest in `metadata.errors` rather than failing the request, so one
    // malformed contact in a sync of a hundred costs one, not a hundred. See
    // `ContactWriter`'s batch section.
    registry.register(.contactCreate, contacts: context) { request, contacts in
      let entries = Self.entries(in: try request.values().raw)
      let outcome = try await contacts.writer.create(
        batch: try entries.map(Self.createdDraft))
      return Self.result(
        outcome.map { ContactInterface.serialize($0) }, entries: entries,
        emptyMessage: "No contacts were created!"
      )
    }

    // One handler for two routes: `PUT /contact` takes a batch with an id per entry, `PUT
    // /contact/:id` a single body under the path's id. Both ship, and clients use both.
    registry.register(.contactUpdate, contacts: context) { request, contacts in
      let entries = Self.entries(in: try request.values().raw)
      let pathID = request.pathParameter("id")
      let outcome = try await contacts.writer.update(
        batch: try entries.map { entry in
          let id = try RequestValues(entry).read(ContactUpdateInput.id)
          return (
            id: pathID ?? id?.stringValue ?? id?.intValue.map(String.init),
            draft: try Self.updatedDraft(entry)
          )
        })
      return Self.result(
        outcome.map { ContactInterface.serialize($0) }, entries: entries,
        emptyMessage: "No contacts were updated!"
      )
    }

    // `DELETE /contact/:id` answers with a message and NO data; `DELETE /contact` answers
    // with the ids it removed and a count in the message. Two different envelopes on one
    // handler, because that is what the reference sends and what clients read.
    registry.register(.contactDelete, contacts: context) { request, contacts in
      if let id = request.pathParameter("id") {
        try await contacts.writer.delete(id: id)
        return .data(nil, message: "Contact with ID: \(id) deleted successfully")
      }

      let entries = Self.entries(in: try request.values().raw)
      // An id per entry: the entry itself (a bare string or number), or its `id`.
      let outcome = try await contacts.writer.delete(
        batch: try entries.map { entry in
          let id = try RequestValues(entry).read(ContactDeleteInput.id)
          return entry.stringValue ?? entry.intValue.map(String.init)
            ?? id?.stringValue ?? id?.intValue.map(String.init)
        })
      return .data(
        .array(outcome.succeeded.map { .object(["id": .string($0)]) }),
        metadata: Self.errorMetadata(outcome.failures, entries: entries),
        message: "\(outcome.succeeded.count) contacts deleted successfully"
      )
    }

    registry.register(.contactImportVCF, contacts: context) { request, contacts in
      guard let body = request.body, !body.isEmpty else {
        throw BadRequest("the request body is empty")
      }
      // The raw file, not JSON. A vCard export is not valid JSON and clients POST it
      // with `text/vcard`, so parsing the body as JSON first would reject every real
      // request.
      let records = try await contacts.writer.importVCardFile(body)
      // The imported contacts themselves, and a counted message, as the reference sends.
      return .data(
        .array(records.map { ContactInterface.serialize($0) }),
        message: records.isEmpty
          ? "No contacts were imported. The VCF file may be empty or invalid."
          : "\(records.count) contacts imported successfully"
      )
    }
  }

  /// The envelope a batch write produces: the records it wrote, the entries it could not,
  /// and the reference's own "nothing happened" message when there are none.
  private static func result(
    _ outcome: ContactInterface.BatchOutcome<JSONValue>, entries: [JSONValue],
    emptyMessage: String
  ) -> RouteResult {
    .data(
      .array(outcome.succeeded),
      metadata: errorMetadata(outcome.failures, entries: entries),
      message: outcome.succeeded.isEmpty ? emptyMessage : nil
    )
  }

  /// `metadata.errors`, or nothing at all. Absent rather than empty when every entry took:
  /// the reference adds the key only when there is something in it, and an empty array reads
  /// to a client as "the server checked and found none", which is a different claim.
  private static func errorMetadata<Value>(
    _ failures: [ContactInterface.BatchOutcome<Value>.Failure], entries: [JSONValue]
  ) -> JSONValue? {
    guard !failures.isEmpty else { return nil }
    return .object([
      "errors": .array(
        failures.map { .object(["entry": entries[$0.index], "error": .string($0.message)]) })
    ])
  }

  /// A `POST /contact` entry, each field read through the route's declaration, in the
  /// order `ContactInterface.ContactDraft.init(v1:)` reads a whole one.
  static func createdDraft(_ entry: JSONValue) throws -> ContactInterface.ContactDraft {
    let values = RequestValues(entry)
    return ContactInterface.ContactDraft(
      v1: try values.read(ContactCreateInput.firstName),
      lastName: try values.read(ContactCreateInput.lastName),
      displayName: try values.read(ContactCreateInput.displayName),
      nickname: try values.read(ContactCreateInput.nickname),
      birthday: try values.read(ContactCreateInput.birthday),
      externalID: try values.read(ContactCreateInput.externalId),
      phoneNumbers: try values.read(ContactCreateInput.phoneNumbers),
      emails: try values.read(ContactCreateInput.emails),
      emailAddresses: try values.read(ContactCreateInput.emailAddresses),
      avatar: try values.read(ContactCreateInput.avatar))
  }

  /// A `PUT /contact` entry, read as `createdDraft` reads one. Its `id` is read beside it.
  static func updatedDraft(_ entry: JSONValue) throws -> ContactInterface.ContactDraft {
    let values = RequestValues(entry)
    return ContactInterface.ContactDraft(
      v1: try values.read(ContactUpdateInput.firstName),
      lastName: try values.read(ContactUpdateInput.lastName),
      displayName: try values.read(ContactUpdateInput.displayName),
      nickname: try values.read(ContactUpdateInput.nickname),
      birthday: try values.read(ContactUpdateInput.birthday),
      externalID: try values.read(ContactUpdateInput.externalId),
      phoneNumbers: try values.read(ContactUpdateInput.phoneNumbers),
      emails: try values.read(ContactUpdateInput.emails),
      emailAddresses: try values.read(ContactUpdateInput.emailAddresses),
      avatar: try values.read(ContactUpdateInput.avatar))
  }

  /// One entry, or an array of them, as one array. The reference wraps a bare object the
  /// same way, so both request shapes reach the same code.
  static func entries(in body: JSONValue) -> [JSONValue] {
    body.arrayValue ?? [body]
  }
}

extension HandlerRegistry {

  /// Registers a contact handler, handing it the server's one contact interface.
  ///
  /// Requires nothing of the route: the contact interface needs no message database, so a
  /// handler registered here never relies on `.chatDatabase`. Whether a route still declares
  /// it is the route table's decision (the v1 group does, the v2 groups do not).
  mutating func register(
    _ id: HandlerID,
    contacts context: some ContactInterfaceProviding,
    _ handler:
      @escaping @Sendable (APIRequestContext, ContactInterface) async throws -> RouteResult
  ) {
    register(id) { request in try await handler(request, context.contactInterface) }
  }
}
