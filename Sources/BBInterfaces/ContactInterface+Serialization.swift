//  ContactInterface+Serialization
//  A contact on the wire: the v1 card, the v2 list entry, a picture write's answer, and a
//  re-index's counts.
//
//  The v1 card and the v2 entry describe one contact, so each v1 field is read the same way
//  in both (`wireID`, `displayName(for:)`, the conditional `nickname` and `birthday`), and
//  `V2ResponsePinTests` holds the two to each other key for key.

import BBContacts
import BBCore
import BBRouteContract
import BBSerialization
import Foundation

extension ContactInterface {

  // MARK: - v1

  /// The wire shape of the reference's ContactInterface.mapContacts, which is eleven keys with two
  /// conditional ones.
  ///
  /// Measured against a live Electron server. The parity harness stops at a length
  /// mismatch and never reaches the elements, and two machines' address books never have
  /// the same count, so this shape has to be checked by hand or by `ContactWireShapeTests`.
  ///
  /// The conditional keys are a JavaScript artifact worth naming, because reproducing it
  /// deliberately looks like a bug: `mapContacts` assigns `nickname: contact?.nickname` and
  /// `birthday: contact?.birthday`, and `JSON.stringify` DROPS a key whose value is
  /// `undefined`. So a contact with no nickname has no `nickname` key at all, while
  /// `externalId` (which reads a real database column and is therefore `null` rather than
  /// undefined) keeps its key. Emitting `"nickname": null` unconditionally is an added key
  /// to a strict parser.
  package static func serialize(_ record: ContactRecord, avatar: String? = nil) -> JSONValue {
    var object = JSONObjectBuilder()

    // `{ address, id }`, not a bare string. The `id` is the source's own identifier for
    // that number and is null for our local records.
    object.set(
      "phoneNumbers",
      .array(
        record.phoneNumbers.map {
          .object(["address": .string($0), "id": .null])
        }))
    object.set(
      "emails",
      .array(
        record.emailAddresses.map {
          .object(["address": .string($0), "id": .null])
        }))
    object.setOrNull("firstName", record.firstName.map(JSONValue.string))
    object.setOrNull("lastName", record.lastName.map(JSONValue.string))
    // DERIVED when the record has none, as the reference does: a contact stored as
    // first/last with no display name comes back named, not `"displayName": null`. Clients
    // render this field directly, so a null here is a contact list of blanks.
    object.setOrNull("displayName", Self.displayName(for: record).map(JSONValue.string))
    // Absent, not null, when unset; see above.
    if let nickname = record.nickname { object.set("nickname", .string(nickname)) }
    if let birthday = record.birthday { object.set("birthday", .string(birthday)) }
    // ALWAYS present, and an empty string rather than null when there is no image: the
    // reference defaults it with `isNotEmpty(avatar) ? base64(avatar) : ""`, and a client
    // rendering an avatar expects the key.
    object.set("avatar", .string(avatar ?? ""))
    object.set("sourceType", .string(record.source.wireName))
    // The BARE identifier. An address-book record is keyed `macos:<identifier>` in storage,
    // because one table holds both sources and the keys must not collide, but the reference
    // has two stores and sends the identifier as Contacts gives it. The prefix is a storage
    // decision and stays off the wire. `ContactIndex.contact(id:)` accepts either form, so
    // an id read from here still round-trips to `PUT`, `DELETE` and `/contact/:id/avatar`.
    //
    // A STRING for every contact, and that is the one value on v1 that deliberately differs
    // from the reference: it sends its integer primary key for a contact created through
    // `POST /contact`. Accepted because the client was confirmed to read the string; see
    // `docs/agents/decisions/compatibility.md`, "Messages are ours to word".
    object.set("id", .string(record.wireID))
    object.setOrNull("externalId", record.externalID.map(JSONValue.string))
    return object.build()
  }

  /// The reference's fallback chain, in its order: an explicit display name, then the name
  /// parts, then the nickname.
  ///
  /// Transcribed rather than improved. `mapContacts` writes the first-name-only case and the
  /// both-names case as two separate unguarded `if`s, so both run and the second wins: the
  /// same result as an else-if here, but worth knowing it is not a fallthrough bug being
  /// copied. Nickname is checked last and only if nothing above produced anything.
  ///
  /// **The server's one rule for what a contact is called**, and public so nothing beside it
  /// writes a second. It is a v1 wire value (`displayName` on every contact route, and the
  /// name `ContactReader.displayNames(for:)` gives a FindMy `title`), so it stays the
  /// transcription: a record with only a family name has NO display name, here as on the
  /// reference. The MCP tools name a contact by it too, so `find_contact` and a chat's
  /// participants agree.
  package static func displayName(for record: ContactRecord) -> String? {
    if let existing = record.displayName, !existing.isEmpty { return existing }

    switch (record.firstName?.isEmpty == false, record.lastName?.isEmpty == false) {
    case (true, true): return "\(record.firstName!) \(record.lastName!)"
    case (true, false): return record.firstName
    default: break
    }
    if let nickname = record.nickname, !nickname.isEmpty { return nickname }
    return nil
  }

  /// The wire shape of a re-index.
  package static func serialize(_ result: ContactsIngestResult) -> JSONValue {
    .object([
      "indexed": .int(result.indexed),
      "skipped": .int(result.skipped),
      "durationMs": .int(Int(result.duration.components.seconds * 1000)),
    ])
  }

  // MARK: - v2

  /// A contact as the v2 list carries it: every v1 field but `avatar`, and three of its own.
  ///
  /// Each v1 field is read the way the v1 projection reads it (`serialize(_:avatar:)`): the
  /// bare `wireID`, the derived display name, `nickname` and `birthday` left out when unset.
  /// `V2ResponsePinTests` holds the two to each other key for key, so a field added to one
  /// and not the other fails the build rather than making the two lists describe one contact
  /// differently. `avatar` is not carried: an empty string there reads as "this contact has no
  /// picture", and `hasAvatar` is what says whether one exists.
  ///
  /// The three additions keep the contact's own casing, because they are fields of the
  /// entity v1 already serializes. `avatarHash` is null for an address-book contact, whose
  /// picture lives in Contacts and has no digest until it is read.
  package static func serialize(listed record: ContactRecord) -> ContactListEntryResponse {
    ContactListEntryResponse(
      id: record.wireID,
      sourceType: record.source.wireName,
      firstName: record.firstName,
      lastName: record.lastName,
      displayName: displayName(for: record),
      nickname: record.nickname,
      birthday: record.birthday,
      externalId: record.externalID,
      phoneNumbers: record.phoneNumbers,
      emails: record.emailAddresses,
      updatedAt: record.updatedAt?.epochMilliseconds,
      hasAvatar: record.hasAvatar,
      avatarHash: record.avatarHash)
  }

  /// What a picture write answers with: the contact's id and its three picture fields, as
  /// the list entry spells them, so a client updates its copy of that entry in place.
  package static func serialize(avatarOf record: ContactRecord) -> ContactAvatarStateResponse {
    ContactAvatarStateResponse(
      id: record.wireID, hasAvatar: record.hasAvatar, avatarHash: record.avatarHash,
      updatedAt: record.updatedAt?.epochMilliseconds)
  }
}

extension ContactSource {
  /// The `sourceType` string clients read. Frozen: "api" rather than "local" is what the
  /// current server emits for a client-created contact.
  var wireName: String {
    switch self {
    case .macOS: "api"
    case .local: "db"
    }
  }
}
