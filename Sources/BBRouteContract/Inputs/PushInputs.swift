//  PushInputs
//  What `POST fcm/device` reads: a device's name and its registration token, and optionally
//  which notification payload codecs it can read.

/// `POST fcm/device`. Both fields are required by the reference's validator, so neither
/// has a fallback: a token under any other key is a 400 before the handler runs.
package enum FcmRegisterDeviceInput {
  package static let name = InputField.string("name")
    .rules(.required, .string)
    .described("What to call the device in the server's device list.")
    .required()
  package static let identifier = InputField.string("identifier")
    .rules(.required, .string)
    .described("The FCM registration token.")
    .required()

  /// Raw: `TargetCapabilities.declared` is the one parser of it, shared with enrollment and
  /// the socket handshake.
  package static let supportedCodecs = InputField.value("supportedCodecs")
    .described(
      "The notification payload codecs this device can read. The server sends each device "
        + "the strongest one both sides allow, and `legacy-v1` when this is absent, which is "
        + "what every existing client gets. A registration that carries neither this nor "
        + "`publicKey` leaves an earlier declaration in place."
    )
    .documented(as: .array(of: .string))
  /// Not refused when malformed: the reference ignores the field, so a 400 here would be a
  /// client break. A key that is not 32 bytes reads as no key.
  package static let publicKey = InputField.string("publicKey")
    .described(
      "The device's X25519 public key, base64, which `sealed-v2` needs. A key that does not "
        + "decode to exactly 32 bytes is treated as absent, so the device gets `reference-v2` "
        + "at most.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Registers a device for push notifications, or refreshes the token of one already "
        + "registered: the row is keyed by the token, so re-posting updates the name and the "
        + "last-seen time rather than adding a second entry.",
      example: .obj([
        ("name", .string("Pixel 9")),
        ("identifier", .string("fcm-registration-token-goes-here")),
      ])),
    [name, identifier, supportedCodecs, publicKey])
}
