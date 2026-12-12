//  AuthInputs
//  What the four token-auth routes read: enrolling, exchanging a credential for a token,
//  rotating the secret, and revoking a device.
//
//  The wire names are snake_case, OAuth's own, so the Swift names are too.

import BBCore

/// `POST auth/register`.
package enum AuthRegisterInput {
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let device_name = InputField.string("device_name")
    .described("What to call this client in the server's device list.")
    .required()
    .refusing("device_name is required")
  package static let platform = InputField.string("platform")
    .described("The client's platform, for the same list. Defaults to `unknown`.")
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let enrollment_code = InputField.string("enrollment_code")
    .described(
      "A one-time code, for a user who would rather not type the server password into a "
        + "client. The alternative to authenticating this request with the password.")
  package static let publicKey = InputField.string("publicKey")
    .described(
      "The client's X25519 public key, base64. Exactly 32 bytes decoded: a wrong length is "
        + "rejected here rather than at the first send, where it would look like a delivery "
        + "problem.")
  /// Raw: `TargetCapabilities.declared` is the one parser of it, shared with the socket
  /// handshake.
  package static let supportedCodecs = InputField.value("supportedCodecs")
    .described(
      "The notification payload codecs this client can read, so the server can pick one it "
        + "understands rather than assuming."
    )
    .documented(as: .array(of: .string))

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Enrolls a client and answers with a `client_id` and `client_secret`. The secret is "
        + "returned ONCE and stored hashed, so the server cannot reissue it; a client that "
        + "loses it enrolls again. Registered only when `auth_mode` is not `password` — under "
        + "the default this path does not exist and answers 404.",
      example: .obj([
        ("device_name", .string("Pixel 9")),
        ("platform", .string("android")),
      ])),
    [device_name, platform, enrollment_code, publicKey, supportedCodecs])
}

/// `POST auth/token`. Both credentials are refused together, in one sentence.
package enum AuthTokenInput {
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let grant_type = InputField.string("grant_type")
    .described(
      "`client_credentials`, the only supported grant. Defaults to it; anything else is "
        + "refused rather than quietly answered with a token.")
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let client_id = InputField.string("client_id")
    .described("From enrollment.")
    .required()
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let client_secret = InputField.string("client_secret")
    .described("From enrollment.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Exchanges the credentials enrollment handed back for an access token. A rejected "
        + "exchange is counted against the same lockout as every other credential on this "
        + "server, and answers one sentence for every failure: naming which half was wrong "
        + "would enumerate valid client ids.",
      example: .obj([
        ("grant_type", .string("client_credentials")),
        ("client_id", .string("F2A7C1D0-93B4-4E6A-8C15-0D7E2B9A4F38")),
        ("client_secret", .string("the-secret-enrollment-returned")),
      ])),
    [grant_type, client_id, client_secret])
}

/// `POST auth/rotate`.
package enum AuthRotateInput {
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let client_id = InputField.string("client_id")
    .described("The client to rotate.")
    .required()
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let client_secret = InputField.string("client_secret")
    .described(
      "The secret being replaced. This is the credential the request is authenticated with, "
        + "so a wrong one is a 401 rather than a 400."
    )
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Replaces a client's secret, authenticated with the CURRENT one, and answers with the "
        + "new pair. The old secret stops working, so rotate and store before the next token "
        + "exchange.",
      example: .obj([
        ("client_id", .string("F2A7C1D0-93B4-4E6A-8C15-0D7E2B9A4F38")),
        ("client_secret", .string("the-secret-being-replaced")),
      ])),
    [client_id, client_secret])
}

/// `POST auth/revoke`.
package enum AuthRevokeInput {
  // swift-format-ignore: AlwaysUseLowerCamelCase
  package static let device_id = InputField.string("device_id")
    .described("The device to revoke, as returned by enrollment.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Revokes a device's token, so its client has to enroll again.",
      example: .obj([("device_id", .string("F2A7C1D0-93B4-4E6A-8C15-0D7E2B9A4F38"))])),
    [device_id])
}
