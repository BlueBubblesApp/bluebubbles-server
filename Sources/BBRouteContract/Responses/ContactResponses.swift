//  ContactResponses
//  What the v2 contact routes answer with: the list a client keeps a copy of, and what a
//  picture write answers with.
//
//  `keyCasing` `.asDeclared`: an entry IS the v1 contact (without its inline `avatar`) plus
//  three fields of the same entity, and the v1 contact's keys are `camelCase` on the wire a
//  shipped client reads. `nickname` and `birthday` are LEFT OUT when unset, as v1 leaves them
//  out; everything else is `null`. `ContactInterface.serialize(listed:)` builds an entry, and
//  `V2ResponsePinTests` holds it to the v1 projection key for key, so the two lists cannot
//  describe one contact differently.

/// One phone number or email address of a contact.
package struct ContactAddressResponse: ResponseShape {
  package let address: String
  /// The source's own identifier for the address; this server has none to give.
  package let id = DocumentedNull(.string)

  package init(address: String) { self.address = address }

  package static let example = Self(address: "+12025550143")
  package static let keyCasing = ResponseKeyCasing.asDeclared

  package static let fieldDescriptions = [
    "address": "The address as it was entered.",
    "id": "Always null on this server.",
  ]
}

/// One contact in `GET /api/v2/contact`.
package struct ContactListEntryResponse: ResponseShape {
  package let id: String
  package let sourceType: String
  package let firstName: String?
  package let lastName: String?
  package let displayName: String?
  @OmittedWhenNil package var nickname: String?
  @OmittedWhenNil package var birthday: String?
  package let externalId: String?
  package let phoneNumbers: [ContactAddressResponse]
  package let emails: [ContactAddressResponse]
  package let updatedAt: Int64?
  package let hasAvatar: Bool
  package let avatarHash: String?

  package init(
    id: String, sourceType: String, firstName: String?, lastName: String?,
    displayName: String?, nickname: String?, birthday: String?, externalId: String?,
    phoneNumbers: [String], emails: [String], updatedAt: Int64?, hasAvatar: Bool,
    avatarHash: String?
  ) {
    self.id = id
    self.sourceType = sourceType
    self.firstName = firstName
    self.lastName = lastName
    self.displayName = displayName
    self.nickname = nickname
    self.birthday = birthday
    self.externalId = externalId
    self.phoneNumbers = phoneNumbers.map(ContactAddressResponse.init(address:))
    self.emails = emails.map(ContactAddressResponse.init(address:))
    self.updatedAt = updatedAt
    self.hasAvatar = hasAvatar
    self.avatarHash = avatarHash
  }

  package static let example = Self(
    id: "5E2A1C0D-7B3F-4A6E-9D21-0C8B7A6F5E4D", sourceType: "db", firstName: "Sam",
    lastName: "Example", displayName: "Sam Example", nickname: "Sammy",
    birthday: "1990-01-01", externalId: "contacts-store-4182", phoneNumbers: ["+12025550143"],
    emails: ["someone@example.com"], updatedAt: 1_794_145_008_891, hasAvatar: true,
    avatarHash: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08")
  package static let keyCasing = ResponseKeyCasing.asDeclared

  package static let fieldDescriptions = [
    "id": "The contact's id: what `GET`, `PUT` and `DELETE contact/:id/avatar` take.",
    "sourceType":
      "`api` for a contact from the Mac's address book, `db` for one a client created.",
    "firstName": "The given name, or null.",
    "lastName": "The family name, or null.",
    "displayName":
      "The name to show: the stored one, or one derived from the name parts and then the "
      + "nickname. Null when the contact has none of them.",
    "nickname": "The nickname. Absent, not null, when there is none.",
    "birthday": "The birthday. Absent, not null, when there is none.",
    "externalId": "The contact's identifier in the store it came from, or null.",
    "phoneNumbers": "The contact's phone numbers.",
    "emails": "The contact's email addresses.",
    "updatedAt":
      "When anything in this entry last changed, in epoch milliseconds. It does not move "
      + "when the address book is merely read again.",
    "hasAvatar": "Whether `GET contact/:id/avatar` has a picture to serve for this contact.",
    "avatarHash":
      "The lowercase hex SHA-256 of the picture a client uploaded for this contact, which is "
      + "also that picture's `ETag`: a client holding bytes with this digest has the current "
      + "picture. Null for an address-book contact, and for a client-created one with no "
      + "picture.",
  ]
}

/// What a picture write answers with: the contact's id and its three picture fields, as the
/// list entry spells them, so a client updates its copy of that entry in place.
package struct ContactAvatarStateResponse: ResponseShape {
  package let id: String
  package let hasAvatar: Bool
  package let avatarHash: String?
  package let updatedAt: Int64?

  package init(id: String, hasAvatar: Bool, avatarHash: String?, updatedAt: Int64?) {
    self.id = id
    self.hasAvatar = hasAvatar
    self.avatarHash = avatarHash
    self.updatedAt = updatedAt
  }

  package static let example = Self(
    id: "5E2A1C0D-7B3F-4A6E-9D21-0C8B7A6F5E4D", hasAvatar: true,
    avatarHash: "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
    updatedAt: 1_794_145_008_891)
  package static let keyCasing = ResponseKeyCasing.asDeclared

  package static let fieldDescriptions = [
    "id": "The contact's id, as the list carries it.",
    "hasAvatar": "Whether the contact now has a picture.",
    "avatarHash":
      "The lowercase hex SHA-256 of the picture now stored, or null when there is none.",
    "updatedAt":
      "When the contact last changed, in epoch milliseconds. Moves only when the picture did.",
  ]
}

extension ResponseDeclaration {
  /// What `GET /api/v2/contact` answers with.
  package static let contactListV2 = Self.list(
    ContactListEntryResponse.self,
    summary:
      "The contacts this server serves, in id order, with no images: the list a client keeps "
      + "a copy of. Each entry is the v1 contact without its inline `avatar`, plus "
      + "`updatedAt`, `hasAvatar` and `avatarHash`; a picture is `GET contact/:id/avatar`. "
      + "`metadata` carries `offset`, `limit`, `count`, the `total` served, and `revision`, "
      + "which changes whenever a contact is added, changed, removed or switched on or off and "
      + "at no other time. The response carries the revision and the window as a weak `ETag` "
      + "with `Cache-Control: private, no-cache`: send it back in `If-None-Match` and an "
      + "unchanged list is a 304 with no body. A `revision` that differs between two pages "
      + "means the list moved mid-walk, and the walk starts again.")

  /// What `PUT /api/v2/contact/:id/avatar` answers with.
  package static let contactAvatarUpload = Self.object(
    ContactAvatarStateResponse.self,
    summary:
      "The contact's picture fields after the upload, as its list entry now carries them. "
      + "`avatarHash` is the SHA-256 of the bytes exactly as they were sent. Uploading the "
      + "picture the contact already has changes nothing and answers the same way. A contact "
      + "from the Mac's address book is a 400: this server never writes to Contacts. A body "
      + "that is empty, not an image, or over one megabyte is refused with a 400 or a 413.")

  /// What `DELETE /api/v2/contact/:id/avatar` answers with.
  package static let contactAvatarDelete = Self.object(
    ContactAvatarStateResponse.self,
    summary:
      "The contact's picture fields after its picture is removed. Removing one from a contact "
      + "that has none changes nothing and answers the same way. A contact from the Mac's "
      + "address book is a 400: this server never writes to Contacts.")
}
