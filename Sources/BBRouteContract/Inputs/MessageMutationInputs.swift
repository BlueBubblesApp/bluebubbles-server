//  MessageMutationInputs
//  What the routes that change an existing message read: reactions, stickers placed on a
//  message, edits, unsends, Notify Anyway and the media an app balloon generated.

/// `POST message/react`.
package enum MessageReactInput {

  /// Every reaction the reference accepts; anything else is its 400. The leading-minus
  /// spellings are removals and are part of the same list.
  package static let reactions = [
    "love", "like", "dislike", "laugh", "emphasize", "question",
    "-love", "-like", "-dislike", "-laugh", "-emphasize", "-question",
  ]

  /// The emoji tapback and its removal, which this server sends and the reference does not.
  ///
  /// Kept apart from `reactions` so that list stays exactly the reference's, and accepted by
  /// `message/react` beside it. Without these the handler's `emoji` field (see
  /// `docs/api/README.md`) was unreachable: the rule refused `reaction: "emoji"` with a 400
  /// before the handler ever read the request, so receiving emoji tapbacks worked and
  /// sending them never did. Looser than the reference, which is the one direction a
  /// validator may diverge without breaking a client; declared in
  /// `ValidationRuleParityTests.knowinglyDivergent`.
  package static let additiveReactions = ["emoji", "-emoji"]

  /// One sentence for all three required fields. The validation stage refuses an absent or
  /// empty one first, in validatorjs's wording, so this is a backstop.
  static let required = "`chatGuid`, `selectedMessageGuid` and `reaction` are required"

  package static let chatGuid = InputField.string("chatGuid")
    .rules(.required, .string)
    .required()
    .described("The conversation the target message is in.")
    .refusing(required)
  package static let selectedMessageGuid = InputField.string("selectedMessageGuid")
    .rules(.required, .string)
    .required()
    .described("The message being reacted to.")
    .refusing(required)
  package static let reaction = InputField.string("reaction")
    .rules(.required, .string, .inList(reactions + additiveReactions))
    .required()
    .described(
      "`love`, `like`, `dislike`, `laugh`, `emphasize`, `question` or `emoji`, each with "
        + "a `-` prefix to remove it (`-love`, `-emoji`)."
    )
    .refusing(required)
  package static let emoji = InputField.string("emoji")
    .described(
      "The emoji, required for `emoji` and `-emoji` and ignored otherwise. macOS 15 and "
        + "newer.")
  package static let partIndex = InputField.integer("partIndex", .deliverable)
    .rules(.numeric, .min(0))
    .described("Which part of the target message. Defaults to 0.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Sends a tapback, including an emoji one.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("selectedMessageGuid", .string("4D50CFE4-87A5-49D6-9687-4A5D6C94A29B")),
        ("reaction", .string("emoji")),
        ("emoji", .string("🔥")),
      ])),
    [chatGuid, selectedMessageGuid, reaction, emoji, partIndex])
}

/// `POST message/:guid/edit`.
package enum MessageEditInput {
  package static let editedMessage = InputField.string("editedMessage")
    .rules(.required, .string)
    .required()
    .described("The replacement text.")
  /// `backwardsCompatibilityMessage` is the wire name. `backwardsCompatMessage` is accepted
  /// too, for a client or script written against this server rather than the reference.
  package static let backwardsCompatibilityMessage = InputField.string(
    "backwardsCompatibilityMessage"
  )
  .aliased("backwardsCompatMessage")
  .rules(.required, .string)
  .required()
  .described(
    "What a recipient on an OS that cannot render an edit receives in place of it. "
      + "Required, because the reference's validator requires it — and worth writing "
      + "deliberately: this is the sentence half the recipients actually see.")
  package static let partIndex = InputField.integer("partIndex", .deliverable)
    .rules(.numeric, .min(0))
    .described(
      "Which part of the message to rewrite. Defaults to 0, which is the whole of an "
        + "ordinary text message.")
  /// Ours: the reference's edit takes text alone. No rule, for the same reason; a value
  /// `TextFormattingBody` cannot apply is refused there.
  package static let textFormatting = SendFields.textFormatting
    .described(
      SendFields.textFormattingProperty.description
        + " This is all the formatting the edited text has: without it the message "
        + "becomes plain, whatever it was before.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Rewrites a message this account sent. Private API only, and the message must be "
        + "recent enough that Messages still allows an edit. The path's `:guid` is the "
        + "message; the body is what it becomes.",
      example: .obj([
        ("editedMessage", .string("Dinner at 8, not 7")),
        ("backwardsCompatibilityMessage", .string("Edited to \u{201C}Dinner at 8, not 7\u{201D}")),
        ("partIndex", .int(0)),
      ])),
    [editedMessage, backwardsCompatibilityMessage, partIndex, textFormatting])
}

/// `POST message/:guid/unsend`.
package enum MessageUnsendInput {
  package static let partIndex = InputField.integer("partIndex", .deliverable)
    .rules(.numeric, .min(0))
    .described(
      "Which part to retract. Defaults to 0, which is the whole of an ordinary text "
        + "message; a multipart message retracts one part at a time.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Unsends a message this account sent, which removes it from every device in the "
        + "conversation. Private API only, and subject to the same recency limit Messages "
        + "applies to its own Undo Send.",
      example: .obj([("partIndex", .int(0))]), required: false),
    [partIndex])
}

/// `POST message/:guid/notify`.
package enum MessageNotifyInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The message is the path. Asks Messages to notify the recipient about it again, which "
        + "is what the app's Notify Anyway does."),
    [])
}

/// `GET message/:guid/embedded-media`.
package enum MessageEmbeddedMediaInput {
  package static let guid = InputField.string("guid", in: .path).rules(.required, .string)

  package static let input = RouteInput(Self.self, validates: .path, [guid])
}

/// `POST message/sticker`. A file upload (`BodyDocumentation.form`), and these are its text
/// fields. Every one arrives as a string in a form, and is coerced as its declaration says.
package enum MessageSendStickerInput {
  package static let chatGuid = InputField.string("chatGuid")
    .described("Conversation the target message is in.")
    .required()
  package static let selectedMessageGuid = InputField.string("selectedMessageGuid")
    .described("Message the sticker is placed on.")
    .required()
  package static let partIndex = InputField.integer("partIndex", .deliverable)
    .described("Which part of that message. Defaults to 0.")
  package static let tempGuid = InputField.string("tempGuid")
    .described(
      "Client-generated id echoed back on the sticker's message and on the "
        + "`new-message` event that matches it, so a client can swap its placeholder "
        + "for the real row. Also the deduplication key: the same request again waits "
        + "for the send under it and is given its answer, or its error, without sending "
        + "twice; a different send under a `tempGuid` still in flight is refused.")
  package static let xScalar = InputField.number("xScalar")
    .described("Horizontal center, as a fraction of the parent's preview width.")
  package static let yScalar = InputField.number("yScalar")
    .described("Vertical center, same unit.")
  package static let scale = InputField.number("scale")
    .described("Sticker width relative to the parent's preview width.")
  package static let rotation = InputField.number("rotation")
    .described("Radians, clockwise.")
  package static let parentPreviewWidth = InputField.number("parentPreviewWidth")
    .described("Width in points the sender rendered the parent balloon at.")
  package static let tapback = InputField.boolean("tapback")
    .described(
      "Truthy sends the sticker as a TAPBACK instead of a placed sticker: it snaps to "
        + "the tapback spot and replaces this account's previous one, so the placement "
        + "fields do nothing.")
  package static let remove = InputField.boolean("remove")
    .described("Truthy takes a sticker tapback back. Send it with `tapback` to undo one.")

  package static let input = RouteInput(
    Self.self,
    body: .form(
      FormDocumentation(
        "Places a sticker on a message, where the sender put it. The placement fields are "
          + "FRACTIONS of the parent balloon's preview width, not points, which is what lets "
          + "the same placement render on a phone and on a Mac; send none of them for a "
          + "centered sticker. A JSON body naming a staged `filePath` is accepted in place of "
          + "the form.",
        files: [FilePart("attachment", "The sticker image to place.")],
        example: .obj([
          ("chatGuid", .string("iMessage;-;+15551234567")),
          ("selectedMessageGuid", .string("4D50CFE4-87A5-49D6-9687-4A5D6C94A29B")),
          ("partIndex", .string("0")),
          ("xScalar", .string("0.5")),
          ("yScalar", .string("0.5")),
          ("scale", .string("0.3")),
          ("rotation", .string("0")),
          ("parentPreviewWidth", .string("300")),
        ]))),
    [
      chatGuid, selectedMessageGuid, partIndex, tempGuid, xScalar, yScalar, scale, rotation,
      parentPreviewWidth, tapback, remove,
    ])
}
