//  ContactReadInputs
//  What the v1 contact reads take: a page of the address book, and the lookup by address
//  that falls back to a page when given none.

import BBCore

/// `extraProperties`, on the contact reads that accept it, as a query parameter.
package enum ContactExtraProperties {
  package static let query = InputField.string("extraProperties", in: .query)
    .described(
      "Comma-separated extra fields to include. `avatar` is the one the Flutter client asks "
        + "for, and it is expensive: the address-book index deliberately holds no image data, "
        + "so this fetches one for each contact on the page that has a picture. A contact a "
        + "client created answers with the picture that client uploaded. `contactImage` and "
        + "`contactThumbnailImage` are read as the same request.")
}

/// `GET contact`.
package enum ContactListInput {
  /// A thousand, the whole of most address books in one page, as the handler defaults it.
  package static let limit = PagingInput.limit
    .described("Maximum contacts to return.", default: "1000")
  package static let offset = PagingInput.offset
  package static let extraProperties = ContactExtraProperties.query

  package static let input = RouteInput(Self.self, [limit, offset, extraProperties])
}

/// `POST contact/query`.
package enum ContactQueryInput {
  /// Taken apart by the handler, which refuses anything but a list of strings with the
  /// reference's own sentence.
  package static let addresses = InputField.value("addresses")
    .documented(as: .array(of: .string))
    .described(
      "Phone numbers or email addresses to resolve, normalized before matching. An empty "
        + "array or an absent field lists everything; a value that is not an array is "
        + "refused rather than read as empty, because an unfiltered page is not what a "
        + "client asking about one address wanted.")
  /// A list or a comma-separated string, both read as the same request.
  package static let extraProperties = InputField.value("extraProperties")
    .documented(as: .array(of: .string))
    .described(
      "Properties that cost extra work and are off by default. `avatar` is the one that "
        + "exists, and it base64-encodes each contact's photo into the response: the "
        + "address book's for a contact from Contacts, the uploaded one for a contact a "
        + "client created. `contactImage` and `contactThumbnailImage` are read as the "
        + "same request. A comma-separated string is accepted in place of the array.")
  package static let limit = InputField.integer("limit", .parseInt)
    .described("Page size when listing. Defaults to 1000.")
  package static let offset = InputField.integer("offset", .parseInt)
    .described("Contacts to skip when listing. Defaults to 0.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Looks up contacts by address, or pages the whole address book when `addresses` is "
          + "empty. Answers with the matching contacts and nothing else: there is no envelope "
          + "metadata on this route.",
        examples: [
          BodyExample(
            "resolve-addresses",
            "Names for the addresses in a chat.",
            "The request a client makes once per conversation it opens: hand it the "
              + "participants and it answers with whatever the address book knows about them.",
            .obj([
              (
                "addresses",
                .array([.string("+15551234567"), .string("someone@example.com")])
              )
            ])),
          BodyExample(
            "whole-book-with-avatars",
            "A page of the address book, with photos.",
            "`avatar` is opt-in because it base64-encodes an image per contact; ask for it on "
              + "the page a client is about to display, not on a background sync.",
            .obj([
              ("addresses", .array([])),
              ("extraProperties", .array([.string("avatar")])),
              ("limit", .int(200)),
              ("offset", .int(0)),
            ])),
        ],
        required: false)),
    [addresses, extraProperties, limit, offset])
}
