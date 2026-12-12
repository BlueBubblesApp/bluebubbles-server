//  SecurityInputs
//  What the blocklist and allowlist routes read: an entry to allow, and the three removals,
//  whose entry is the path.

/// `POST /api/v2/server/security/allowlist`.
///
/// The range arrives as `cidr` or as `address`, and `cidr` is read first. Both are declared,
/// because both are documented.
package enum SecurityAllowInput {
  package static let cidr = InputField.string("cidr")
    .described("A single address or a CIDR block. `address` is accepted as an alias; send one.")
    .required()
  package static let address = InputField.string("address")
    .described("The same value under the other name. Either is read.")
  package static let note = InputField.string("note")
    .described(
      "Why the entry exists, shown beside it on the Security page. Worth writing: the list "
        + "outlives the reason.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Adds an address or a range to the permanent allowlist, so failed-authentication "
        + "lockouts never apply to it. An entry that could never match anything is REFUSED "
        + "rather than stored: the person who added it would otherwise believe they were "
        + "covered.",
      example: .obj([
        ("cidr", .string("192.168.1.0/24")),
        ("note", .string("Home network")),
      ])),
    [cidr, address, note])
}

/// `DELETE /api/v2/server/security/blocklist`.
package enum SecurityClearBlockedInput {
  package static let input = RouteInput(
    Self.self, body: .none("Clears the whole blocklist. That is the entire request."), [])
}

/// `DELETE /api/v2/server/security/blocklist/:id`.
package enum SecurityUnblockInput {
  package static let input = RouteInput(
    Self.self, body: .none("The entry is `:id` in the path."), [])
}

/// `DELETE /api/v2/server/security/allowlist/:id`.
package enum SecurityDisallowInput {
  package static let input = RouteInput(
    Self.self, body: .none("The entry is `:id` in the path."), [])
}
