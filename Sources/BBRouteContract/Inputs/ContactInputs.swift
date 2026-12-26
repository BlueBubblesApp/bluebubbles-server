//  ContactInputs
//  What the contact write routes, the external-id lookup, and the v2 contact list and avatar
//  routes read.
//
//  THE THREE WRITE ROUTES TAKE AN ARRAY. Each entry is one contact, committed or reported in
//  `metadata.errors` on its own, and a bare object is a one-entry batch. The fields below are
//  an ENTRY's, read from each entry in turn (`ContactHandlers.createdDraft` and
//  `ContactHandlers.updatedDraft`), never from the top of the body.

import BBCore

// MARK: - Writes

/// The address-list reading both writes share: an element is a string, an `{"address": …}`
/// object, or a number kept as its digits, so each list is read as its raw elements.
private enum ContactEntryFields {
  static let phoneNumbers = InputField.array("phoneNumbers").documented(as: .array(of: .string))
  static let emails = InputField.array("emails").documented(as: .array(of: .string))
  static let emailAddresses = InputField.array("emailAddresses")
    .documented(as: .array(of: .string))
  static let externalId = InputField.string("externalId").aliased("externalID")
}

/// `POST contact`.
package enum ContactCreateInput {
  package static let firstName = InputField.string("firstName").described("Given name.")
  package static let lastName = InputField.string("lastName").described("Family name.")
  package static let displayName = InputField.string("displayName")
    .described(
      "The name to show. Sent on its own where a contact has no separable parts, such as a "
        + "business.")
  package static let nickname = InputField.string("nickname")
    .described("What the user calls this person.")
  package static let birthday = InputField.string("birthday")
    .described("Stored and handed back verbatim; no format is imposed.")
  package static let phoneNumbers = ContactEntryFields.phoneNumbers
    .described(
      "Phone numbers, as strings. An array of `{\"address\": …}` objects is read too, which "
        + "is the shape a contact read back from this API has.")
  package static let emails = ContactEntryFields.emails
    .described(
      "Email addresses. `emailAddresses` is accepted under the same rules and the two are "
        + "merged, so a client round-tripping a contact does not lose either.")
  package static let emailAddresses = ContactEntryFields.emailAddresses
    .described("More email addresses, read as `emails` is and appended to them.")
  package static let externalId = ContactEntryFields.externalId
    .described(
      "The id this contact has in the client's own store, so a later sync can find it again "
        + "through `GET contact/external/{externalId}`. `externalID` is accepted as well.")
  package static let avatar = InputField.string("avatar")
    .described(
      "The contact's picture, base64-encoded: a JPEG, PNG, GIF, HEIC or WebP of at most 1 MB. "
        + "It is stored and handed back by a read that asks for it with "
        + "`extraProperties=avatar`; the response to this request carries an empty `avatar`. "
        + "Leave the field out, or send null, to keep the picture a contact already has, "
        + "which is what a re-sent contact wants; send an empty string to remove it. A "
        + "picture that is too large or is not an image is dropped and the contact is still "
        + "written.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Creates contacts in the server's own address book — not in the Mac's. A BATCH: send "
        + "an array, and each entry is committed or reported in `metadata.errors` "
        + "independently. A bare object is accepted and treated as a one-entry batch. An "
        + "entry needs at least one of `firstName`, `lastName` or `displayName`, and at "
        + "least one phone number or email address.",
      example: .array([
        .obj([
          ("firstName", .string("Sam")),
          ("lastName", .string("Rivera")),
          ("displayName", .string("Sam Rivera")),
          ("phoneNumbers", .array([.string("+15551234567")])),
          ("emails", .array([.string("someone@example.com")])),
          ("externalId", .string("contacts-store-4182")),
        ]),
        .obj([
          ("displayName", .string("Corner Bakery")),
          ("phoneNumbers", .array([.string("+15557654321")])),
        ]),
      ]),
      batch: true),
    [
      firstName, lastName, displayName, nickname, birthday, phoneNumbers, emails,
      emailAddresses, externalId, avatar,
    ])
}

/// `PUT contact` and `PUT contact/:id`, one handler. The path's id, where there is one, wins
/// over an entry's.
package enum ContactUpdateInput {
  /// Raw, because a numeric id is accepted as a number.
  package static let id = InputField.value("id")
    .described(
      "The contact to update, as returned by a read. On `PUT /contact`, where there is no "
        + "path to carry it, an entry without one is found by its `externalId`; ignored on "
        + "`PUT /contact/{id}`. A numeric id is accepted as a number."
    )
    .documented(as: .string)
  package static let firstName = InputField.string("firstName").described("Given name.")
  package static let lastName = InputField.string("lastName").described("Family name.")
  package static let displayName = InputField.string("displayName")
    .described("The name to show.")
  package static let nickname = InputField.string("nickname")
    .described("What the user calls this person.")
  package static let birthday = InputField.string("birthday")
    .described("Stored and handed back verbatim.")
  package static let phoneNumbers = ContactEntryFields.phoneNumbers
    .described(
      "Phone numbers to ADD to the ones stored. An update never removes a number; delete the "
        + "contact and create it again to drop one.")
  package static let emails = ContactEntryFields.emails
    .described(
      "Email addresses to add to the ones stored, as with `phoneNumbers`. `emailAddresses` "
        + "is read too.")
  package static let emailAddresses = ContactEntryFields.emailAddresses
    .described("More email addresses to add, read as `emails` is and appended to them.")
  package static let externalId = ContactEntryFields.externalId
    .described("The client's own id for this contact.")
  package static let avatar = InputField.string("avatar")
    .described(
      "The contact's picture, base64-encoded, under the same limits as on a create. The one "
        + "field an update does not replace by omission: leave it out, or send null, and the "
        + "stored picture stays; send an empty string to remove it.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Updates contacts the server holds. Two routes share this: `PUT /contact` takes an "
        + "array with an `id` or an `externalId` per entry, and `PUT /contact/{id}` takes one "
        + "entry under the path's id. An entry is MERGED into the stored contact: a field it "
        + "leaves out keeps its stored value, so send only what changed. An entry that names "
        + "no stored contact is reported in `metadata.errors` and the rest are still applied.",
      example: .array([
        .obj([
          ("id", .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13")),
          ("firstName", .string("Sam")),
          ("lastName", .string("Rivera")),
          ("displayName", .string("Sam Rivera")),
          ("phoneNumbers", .array([.string("+15551234567"), .string("+15557654321")])),
          ("emails", .array([.string("someone@example.com")])),
        ])
      ]),
      batch: true),
    [
      id, firstName, lastName, displayName, nickname, birthday, phoneNumbers, emails,
      emailAddresses, externalId, avatar,
    ])
}

/// `DELETE contact` and `DELETE contact/:id`, one handler. An entry may also be a bare id.
package enum ContactDeleteInput {
  /// Raw, because a numeric id is accepted as a number.
  package static let id = InputField.value("id")
    .described(
      "The contact to delete. An id that names no contact is reported in `metadata.errors` "
        + "and the rest of the batch still commits."
    )
    .documented(as: .string)
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Deletes contacts from the server's address book. `DELETE /contact` takes an array and "
        + "answers with the ids it removed; `DELETE /contact/{id}` takes no body at all and "
        + "answers with a message. An entry may be a bare id — a string or a number — instead "
        + "of an object.",
      example: .array([
        .obj([("id", .string("9E3C0B77-1A44-4D2E-8F51-7C2B9D6E0A13"))]),
        .obj([("id", .string("F2A7C1D0-93B4-4E6A-8C15-0D7E2B9A4F38"))]),
      ]),
      batch: true),
    [id])
}

// MARK: - Reads

/// `GET contact/external/:externalId`.
package enum ContactFindByExternalIDInput {
  package static let extraProperties = InputField.string("extraProperties", in: .query)
    .described(
      "Comma-separated extra fields to include. `avatar` is the one the Flutter client asks "
        + "for, and it is expensive: the address-book index deliberately holds no image data, "
        + "so this fetches one for each contact on the page that has a picture. A contact a "
        + "client created answers with the picture that client uploaded. `contactImage` and "
        + "`contactThumbnailImage` are read as the same request.")

  package static let input = RouteInput(Self.self, [extraProperties])
}

/// `GET /api/v2/contact`.
package enum ContactListV2Input {
  package static let limit = InputField.integer("limit", .parseInt, in: .query)
    .described("Maximum contacts to return, 1 to 1000.", default: "1000")
  package static let offset = PagingInput.offset
  /// Read only to be refused: this list carries no pictures.
  package static let extraProperties = InputField.string("extraProperties", in: .query)
    .described(
      "Not accepted here: any value is a 400. This list carries no inline pictures; read "
        + "`hasAvatar` and `avatarHash` on each contact and fetch a picture from "
        + "`GET /api/v2/contact/:id/avatar`.")

  package static let input = RouteInput(Self.self, [limit, offset, extraProperties])
}

/// `POST contact/import/vcf`: the file is the whole form.
package enum ContactImportVCFInput {
  package static let input = RouteInput(
    Self.self,
    body: .form(
      FormDocumentation(
        "Imports a vCard file into the server's own address book. Every card in the file is "
          + "imported, and the response carries the contacts themselves rather than a count.",
        files: [FilePart("vcf", "A vCard file. Every card in it is imported.")])),
    [])
}

/// `PUT /api/v2/contact/:id/avatar`: the body is the picture's own bytes.
package enum ContactAvatarUploadInput {
  package static let input = RouteInput(
    Self.self,
    body: .raw(
      RawBodyDocumentation(
        "The picture's own bytes as the whole body: a JPEG, PNG, GIF, HEIC or WebP of at most "
          + "one megabyte. Not JSON, not base64 and not a form, and stored exactly as sent, so "
          + "the SHA-256 a client computes over its file is the `avatarHash` the response "
          + "carries. The type is read from the bytes; the `Content-Type` header is not "
          + "consulted.",
        contentType: "image/*")),
    [])
}

/// `DELETE /api/v2/contact/:id/avatar`.
package enum ContactAvatarDeleteInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The contact is `:id` in the path. Removes the picture a client uploaded for it."),
    [])
}
