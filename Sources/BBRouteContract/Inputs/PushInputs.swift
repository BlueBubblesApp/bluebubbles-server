//  PushInputs
//  What `POST fcm/device` reads: a device's name and its registration token.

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
    [name, identifier])
}
