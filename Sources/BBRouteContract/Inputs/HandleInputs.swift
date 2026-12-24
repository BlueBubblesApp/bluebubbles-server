//  HandleInputs
//  What the handle reads take: the paged query, one handle by address, its Focus status, and
//  the two availability checks.

import BBCore

/// The fields two or more handle routes share, declared once as the reference shares one
/// rule set between them.
package enum HandleFields {
  /// The `:guid` segment of `handle/:guid` and `handle/:guid/focus`. A handle has no GUID:
  /// the value is the address, under the name the route template has always used.
  package static let guid = InputField.string("guid", in: .path).rules(.required, .string)
  /// The address an availability check asks about. `string` before `required`, the reverse
  /// of every other rule set, so a value that is not a string is refused as "must be a
  /// string" rather than "is required".
  package static let address = InputField.string("address", in: .query)
    .rules(.string, .required)
    .described("The phone number or email to check. REQUIRED.")
}

/// `POST handle/query`.
package enum HandleQueryInput {
  package static let address = InputField.string("address")
    .rules(.string)
    .described(
      "One address to look up, matched exactly. Applied to `metadata.total` as well as "
        + "to the page, so a client asking about one correspondent is not handed an "
        + "unfiltered page.")
  package static let with = InputField.value("with")
    .rules(.array)
    .documented(as: .array(of: .string))
    .described(
      "Relations to load. Any entry containing `chat` loads the conversations the handle "
        + "is in, so `chat`, `chats` and `chat.participants` all select it.")
  package static let offset = InputField.integer("offset", .parseInt)
    .rules(.numeric, .min(0))
    .described("Handles to skip before the page. Defaults to 0.")
  package static let limit = InputField.integer("limit", .parseInt)
    .rules(.numeric, .min(1), .max(1000))
    .described("Page size, 1 to 1000 inclusive. Defaults to 100.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Pages the handle table: the addresses this Mac has messaged or been messaged by. "
        + "Every field is optional. `metadata` carries `total` (handles matching `address`, "
        + "not the size of the table), `count`, `limit` and `offset`.",
      example: .obj([
        ("address", .string("+15551234567")),
        ("with", .array([.string("chat")])),
        ("limit", .int(100)),
        ("offset", .int(0)),
      ]),
      required: false),
    [address, with, offset, limit])
}

/// `GET handle/:guid`.
package enum HandleFindInput {
  package static let guid = HandleFields.guid
  package static let with = RelationListInput.with("`chat`/`chats`")

  package static let input = RouteInput(Self.self, validates: .path, [guid, with])
}

/// `GET handle/:guid/focus`.
package enum HandleFocusStatusInput {
  package static let guid = HandleFields.guid

  package static let input = RouteInput(Self.self, validates: .path, [guid])
}

/// `GET handle/availability/imessage`.
package enum HandleIMessageAvailabilityInput {
  package static let address = HandleFields.address

  package static let input = RouteInput(Self.self, validates: .query, [address])
}

/// `GET handle/availability/facetime`.
package enum HandleFaceTimeAvailabilityInput {
  package static let address = HandleFields.address

  package static let input = RouteInput(Self.self, validates: .query, [address])
}
