//  HydrationInputs
//  What `POST /api/v2/message/hydrate` reads: the message GUIDs a push notification carried.

/// `POST /api/v2/message/hydrate`.
package enum MessageHydrateInput {
  package static let guids = InputField.strings("guids")
    .described(
      "The messages to fetch, at most 100. Deduplicated in order, so a burst of notifications "
        + "for the same message costs one lookup. An empty list is a 400."
    )
    .required()
  package static let withAttachments = InputField.boolean("withAttachments")
    .described(
      "Load each message's attachments. Off by default, which keeps the response small on "
        + "the radio a notification just woke up.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Turns the message GUIDs a push notification carries into the message rows themselves, "
        + "in one request rather than one per message. A GUID that no longer resolves is "
        + "omitted rather than failing the batch, so `metadata.requested` and "
        + "`metadata.returned` are worth comparing.",
      example: .obj([
        (
          "guids",
          .array([
            .string("4D50CFE4-87A5-49D6-9687-4A5D6C94A29B"),
            .string("B1F0A7C2-5E3D-4A19-9C48-7D2E6B0F3A51"),
          ])
        ),
        ("withAttachments", .bool(true)),
      ])),
    [guids, withAttachments])
}
