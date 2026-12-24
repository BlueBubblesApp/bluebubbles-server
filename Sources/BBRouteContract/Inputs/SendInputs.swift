//  SendInputs
//  What the v1 send routes read: text, an attachment whole or a slice at a time, several parts
//  in one balloon, and the upload that stages a file for them.
//
//  The text route and Send Later take the same text fields and read them the same way, so
//  each field's READING is declared once, in `SendFields`, and each route's input copies it
//  with its own rules and its own sentence for the document. The mapper reads each route
//  through that route's own fields (`MessageSender.SendTextRequest`'s `TextFields`), so the
//  parity suites find `MessageSendTextInput.subject` where the text route is served and
//  `MessageSendLaterInput.subject` where Send Later is.
//
//  The attachment and chunk routes take a multipart form (`BodyDocumentation.form`): its file
//  part is declared with the body, and its text parts are the fields, read and validated as
//  declared.

import BBCore

/// The readings every send route shares. A route declares its own copy with its rules and
/// its description; nothing reads these directly.
package enum SendFields {
  package static let chatGuid = InputField.string("chatGuid")
  package static let message = InputField.string("message")
  package static let tempGuid = InputField.string("tempGuid")
  package static let subject = InputField.string("subject")
  package static let effectId = InputField.string("effectId")
  package static let selectedMessageGuid = InputField.string("selectedMessageGuid")
  /// Refused when present and not a whole number the helper can be handed.
  package static let partIndex = InputField.integer("partIndex", .deliverable)
  package static let ddScan = InputField.boolean("ddScan")
  /// Parsed by `TextFormattingBody`, which refuses a range it cannot apply.
  package static let textFormatting = InputField.value("textFormatting")
    .documented(as: textFormattingProperty.schema)
    .described(textFormattingProperty.description)

  /// `textFormatting` as the document describes it, on its own and inside each part of a
  /// multipart send.
  package static let textFormattingProperty = InputProperty(
    "textFormatting",
    .array(
      of: .object(properties: [
        InputProperty("start", .integer, "Offset in UTF-16 code units.", required: true),
        InputProperty("length", .integer, "Length in UTF-16 code units.", required: true),
        InputProperty(
          "styles", .array(of: .string),
          "Any of `bold`, `italic`, `underline`, `strikethrough`."),
        InputProperty(
          "effect", .string,
          "One of `big`, `small`, `shake`, `nod`, `explode`, `ripple`, `bloom`, `jitter`."),
      ])),
    "Inline styles and animated effects, by range. A range needs a style or an effect. "
      + "Private API only, macOS 15 and newer.")

  /// The backend a client forces, on the text and attachment sends.
  static let method = InputField.string("method")
    .rules(.string, .inList(["apple-script", "private-api"]))
}

/// `POST message/text`.
package enum MessageSendTextInput {
  // `.required()` on the fields the rules require, for the body declaration; the document's
  // `required` list is decided by the rules.
  package static let chatGuid = SendFields.chatGuid.rules(.required, .string)
    .described("The conversation to send to.").required()
  // Not required unconditionally, which is all `required` can say: the send-method check
  // demands `tempGuid` only for an AppleScript send.
  package static let tempGuid = SendFields.tempGuid.rules(.string)
    .described(
      "Client-generated id echoed back on the sent message, so a client can match the "
        + "response to the row it inserted optimistically. Required for AppleScript.")
  // `present|string`, not `required`: an explicit null message is accepted here and refused
  // later by the send-method check, which is a different 400 with a different sentence.
  // Omitting the key entirely is what this refuses.
  package static let message = SendFields.message.rules(.present, .string)
    .described("The text to send.").required()
  package static let method = SendFields.method
    .described(
      "`apple-script` or `private-api`. AppleScript needs no helper; the Private API is "
        + "required for subjects, effects, replies and formatting.")
  package static let effectId = SendFields.effectId.rules(.string)
    .described(
      "A send effect, e.g. `com.apple.MobileSMS.expressivesend.impact`. Private API only.")
  package static let subject = SendFields.subject.rules(.string)
    .described("Subject line. Private API only.")
  package static let selectedMessageGuid = SendFields.selectedMessageGuid.rules(.string)
    .described("The message this one replies to, threading it. Private API only.")
  package static let partIndex = SendFields.partIndex.rules(.numeric, .min(0))
    .described("Which part of the replied-to message. Defaults to 0.")
  package static let ddScan = SendFields.ddScan.rules(.boolean)
    .described("Scan the text for links and data detectors.")
  package static let textFormatting = SendFields.textFormatting.rules(.array)
  /// Read for its PRESENCE, which judges the send as a Private API one, and for nothing
  /// else. The reference hands the value to its helper, which never reads it, so applying it
  /// here would be a feature the reference never had; the Flutter client sends mentions and
  /// formatting through `POST message/multipart` and never puts this on a text send. The
  /// reference validates nothing here.
  package static let attributedBody = InputField.value("attributedBody")
    .documented(as: .object(properties: []))
    .described(
      "An attributed string, as Messages stores one. Sending this key at all makes the send "
        + "a Private API one, so an empty `message` is refused with the Private API's "
        + "sentence. Its value is not applied, here or by the reference's helper: send "
        + "styles and effects in `textFormatting`, and mentions through "
        + "`POST message/multipart`.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Sends a text message.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("tempGuid", .string("6E2C1A2B-0F2E-4E77-9B6C-2E5A3D9F1A44")),
        ("message", .string("bold and shaking")),
        ("method", .string("private-api")),
        (
          "textFormatting",
          .array([
            .obj([
              ("start", .int(0)), ("length", .int(4)), ("styles", .array([.string("bold")])),
            ]),
            .obj([("start", .int(9)), ("length", .int(8)), ("effect", .string("shake"))]),
          ])
        ),
      ])),
    [
      chatGuid, tempGuid, message, method, effectId, subject, selectedMessageGuid, partIndex,
      ddScan, textFormatting, attributedBody,
    ])
}

/// `POST message/attachment`: a form, or a JSON body naming a staged `filePath`.
package enum MessageSendAttachmentInput {
  package static let chatGuid = SendFields.chatGuid.rules(.required, .string)
    .described("Conversation to send it to.")
  package static let tempGuid = SendFields.tempGuid.rules(.string)
    .described(
      "Client-generated id echoed back on the sent message, so a client can match the "
        + "response to the row it optimistically inserted.")
  /// Read by `UploadedFileBody`, which names the staged file after it.
  package static let name = InputField.string("name").rules(.required, .string)
    .described("Filename as the recipient should see it.")
  package static let isAudioMessage = InputField.boolean("isAudioMessage").rules(.boolean)
    .described("Send as a voice memo. Converted to CAF if needed.")
  /// Read by `MessageSender.SendAttachmentRequest(v1:filePath:)`.
  package static let method = SendFields.method
    .described(
      "`apple-script` or `private-api`: which way to send the file. Without it the file goes "
        + "through the Private API when the helper is connected and through AppleScript "
        + "otherwise. A `subject`, `effectId` or `selectedMessageGuid` sends it through the "
        + "Private API whatever this says.")
  package static let effectId = SendFields.effectId.rules(.string)
    .described("Send effect, for example `com.apple.MobileSMS.expressivesend.impact`.")
  package static let subject = SendFields.subject.rules(.string)
    .described("Subject line. Private API only.")
  package static let selectedMessageGuid = SendFields.selectedMessageGuid.rules(.string)
    .described("Message being replied to. Private API only.")
  package static let partIndex = SendFields.partIndex.rules(.numeric, .min(0))
    .described("Which part of the replied-to message. Private API only.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .form(
      FormDocumentation(
        "Sends a file as a message. The whole request is one form: the bytes in `attachment`, "
          + "everything else beside it as text. `method` chooses AppleScript or the Private "
          + "API; without it the file goes through the Private API whenever the helper is "
          + "connected. `subject`, `effectId`, `selectedMessageGuid` and `partIndex` need the "
          + "Private API, and send through it whatever `method` says. A JSON "
          + "body naming a `filePath` already staged by `POST attachment/upload` is accepted in "
          + "place of the form, with the same text fields as JSON values.",
        files: [FilePart("attachment", "The file to send.")],
        example: .obj([
          ("chatGuid", .string("iMessage;-;+15551234567")),
          ("tempGuid", .string("6E2C1A2B-0F2E-4E77-9B6C-2E5A3D9F1A44")),
          ("name", .string("sunset.heic")),
          ("subject", .string("From the roof")),
        ]))),
    [
      chatGuid, tempGuid, method, name, isAudioMessage, effectId, subject,
      selectedMessageGuid, partIndex,
    ])
}

/// `POST message/attachment/chunk`: one slice of a file, as a form.
package enum MessageSendAttachmentChunkInput {
  /// Required by the rules; read only on the request that completes the transfer.
  package static let chatGuid = SendFields.chatGuid.rules(.required, .string)
    .described("Conversation to send to.")
  package static let attachmentGuid = InputField.string("attachmentGuid").rules(.required, .string)
    .described("Groups the slices of one upload.")
  package static let name = InputField.string("name").rules(.required, .string)
    .described("Filename as the recipient should see it.")
  /// A whole number, or failing that a number truncated toward zero, as `parseInt` reads
  /// one that the `numeric` rule has passed: `"2.5"` is 2.
  package static let chunkIndex = InputField.integer("chunkIndex", .wholeJSON)
    .rules(.required, .numeric, .min(0))
    .described(
      "Zero-based index of this slice. Slices may arrive in any order, and a slice sent "
        + "again replaces the earlier copy.")
  package static let totalChunks = InputField.integer("totalChunks", .wholeJSON)
    .rules(.required, .numeric, .min(1))
    .described("How many slices the file was split into.")
  package static let isComplete = InputField.boolean("isComplete", .truthy).rules(.boolean)
    .described(
      "Truthy on the request that completes the transfer. Assembly and sending happen only "
        + "then, and refuse if any slice is missing; a completing request whose send fails "
        + "can be sent again.")
  package static let isAudioMessage = InputField.boolean("isAudioMessage", .truthy)
    .rules(.boolean)
    .described("Truthy to send the file as a voice memo.")
  /// Read by `MessageSender.SendAttachmentRequest.chunk(v1:chatGUID:filePath:transferID:)`.
  package static let method = SendFields.method
    .described(
      "`apple-script` or `private-api`: which way the assembled file is sent. Without it "
        + "the file goes through the Private API when the helper is connected and through "
        + "AppleScript otherwise. A `subject`, `effectId` or `selectedMessageGuid` sends it through the "
        + "Private API whatever this says.")
  package static let effectId = SendFields.effectId.rules(.string)
    .described("Message effect. Private API only.")
  package static let subject = SendFields.subject.rules(.string)
    .described("Subject line. Private API only.")
  package static let selectedMessageGuid = SendFields.selectedMessageGuid.rules(.string)
    .described("Message to reply to. Private API only.")
  package static let partIndex = SendFields.partIndex.rules(.numeric, .min(0))
    .described("Part of the replied-to message the reply threads on.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .form(
      FormDocumentation(
        "Sends a large file a slice at a time. One request per slice, all carrying the same "
          + "`attachmentGuid`; nothing is assembled or sent until the request with "
          + "`isComplete` arrives, so the last slice is the one that can fail the send. "
          + "`method`, read from the completing request, chooses the backend as on "
          + "`POST message/attachment`.",
        files: [FilePart("chunk", "This slice of the file.")],
        example: .obj([
          ("attachmentGuid", .string("B1F0A7C2-5E3D-4A19-9C48-7D2E6B0F3A51")),
          ("chatGuid", .string("iMessage;-;+15551234567")),
          ("name", .string("clip.mp4")),
          ("chunkIndex", .string("0")),
          ("totalChunks", .string("4")),
          ("isComplete", .string("false")),
        ]))),
    [
      chatGuid, attachmentGuid, name, chunkIndex, totalChunks, isComplete, method,
      isAudioMessage, effectId, subject, selectedMessageGuid, partIndex,
    ])
}

/// `POST message/multipart`.
package enum MessageSendMultipartInput {
  package static let chatGuid = SendFields.chatGuid.rules(.required, .string)
    .described("The conversation to send to.").required()
  package static let tempGuid = SendFields.tempGuid.rules(.string)
    .described(
      "Client-generated id echoed back on the sent message. Also the deduplication key: "
        + "the same request again waits for the send under it and is given its answer, or "
        + "its error, without sending twice; a different send under a `tempGuid` still in "
        + "flight is refused.")
  package static let effectId = SendFields.effectId.rules(.string)
    .described("A send effect, applied to the whole message.")
  package static let subject = SendFields.subject.rules(.string)
    .described("Subject line.")
  package static let selectedMessageGuid = SendFields.selectedMessageGuid.rules(.string)
    .described("The message this one replies to, threading it.")
  package static let partIndex = SendFields.partIndex.rules(.numeric, .min(0))
    .described("Which part of the replied-to message. Defaults to 0.")
  /// Each element is taken apart by the mapper, in order.
  package static let parts = InputField.array("parts").rules(.required, .array)
    .documented(
      as: .array(
        of: .object(properties: [
          InputProperty(
            "text", .string,
            "This part's text. A part needs `text` or `filePath`."),
          InputProperty(
            "mention", .string,
            "The address this run mentions, which is what turns it into a mention rather "
              + "than into text that looks like one. `text` is the name the recipient "
              + "sees; this is who it resolves to."),
          InputProperty(
            "filePath", .string,
            "A file already on this Mac, staged by `POST attachment/upload`, to send as "
              + "this part: the `<uuid>/<file>` path that route answered with. "
              + "`attachment` (the v1 name) and `attachmentPath` are accepted as well. "
              + "Paths are confined to the upload store, so an arbitrary path on the Mac "
              + "is refused."),
          InputProperty(
            "name", .string,
            "The filename the recipient sees for this part's file. Outranks the name it "
              + "was uploaded under; without it, that name is kept."),
          SendFields.textFormattingProperty,
          InputProperty(
            "partIndex", .integer,
            "Sent by the app and not read: position in the array is the index. "
              + "Documented because clients send it, not because it does anything."),
        ]))
    )
    .described("The message, in order. One entry per run of text, mention or attachment.")
    .required()
  package static let ddScan = SendFields.ddScan.rules(.boolean)
    .described(
      "Scan the text for links and data detectors. The app sends it only to a server "
        + "older than macOS 14, and only when the text contains a URL.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Sends one message assembled from ORDERED parts: text runs, mentions and attachments "
          + "in a single balloon. Private API only. The parts are applied in the order they "
          + "arrive, and a part carrying neither `text` nor `filePath` is refused rather than "
          + "skipped, because dropping one would renumber every part after it.",
        examples: [
          BodyExample(
            "mention-in-a-group",
            "A message that mentions someone.",
            "Three runs, and only the middle one carries `mention`. The mention is a property "
              + "of the run, so the name a recipient reads and the address it resolves to are "
              + "set in the same place.",
            .obj([
              ("chatGuid", .string("iMessage;+;chat000000000000000001")),
              ("tempGuid", .string("6E2C1A2B-0F2E-4E77-9B6C-2E5A3D9F1A44")),
              (
                "parts",
                .array([
                  .obj([("text", .string("Morning "))]),
                  .obj([
                    ("text", .string("Sam")), ("mention", .string("+15551234567")),
                  ]),
                  .obj([("text", .string(", are we still on for 7?"))]),
                ])
              ),
            ])),
          BodyExample(
            "text-and-a-photo",
            "Text and an attachment in one balloon.",
            "The file is staged first with `POST attachment/upload`, whose response carries "
              + "the path to put here. Sending it as a part is what keeps it in the same "
              + "balloon as the text instead of arriving as a second message.",
            .obj([
              ("chatGuid", .string("iMessage;-;+15551234567")),
              ("tempGuid", .string("B1F0A7C2-5E3D-4A19-9C48-7D2E6B0F3A51")),
              (
                "parts",
                .array([
                  .obj([("text", .string("Here it is"))]),
                  .obj([
                    ("filePath", .string("8c7d9e0f-1a2b-3c4d-5e6f-708192a3b4c5/IMG_0001.heic")),
                    ("name", .string("Beach.heic")),
                  ]),
                ])
              ),
            ])),
          BodyExample(
            "formatted-reply",
            "A styled reply in a thread.",
            "`selectedMessageGuid` threads the message; `textFormatting` styles a range of one "
              + "part, in UTF-16 code units, so an emoji earlier in the run shifts the offsets.",
            .obj([
              ("chatGuid", .string("iMessage;-;+15551234567")),
              ("tempGuid", .string("4D50CFE4-87A5-49D6-9687-4A5D6C94A29B")),
              ("selectedMessageGuid", .string("F2A7C1D0-93B4-4E6A-8C15-0D7E2B9A4F38")),
              ("partIndex", .int(0)),
              (
                "parts",
                .array([
                  .obj([
                    ("text", .string("Booked it")),
                    (
                      "textFormatting",
                      .array([
                        .obj([
                          ("start", .int(0)), ("length", .int(6)),
                          ("styles", .array([.string("bold")])),
                        ])
                      ])
                    ),
                  ])
                ])
              ),
            ])),
        ])),
    [chatGuid, tempGuid, effectId, subject, selectedMessageGuid, partIndex, parts, ddScan])
}

/// `POST attachment/upload`: the file is the whole form, and no text field is read.
package enum AttachmentUploadInput {
  package static let input = RouteInput(
    Self.self,
    body: .form(
      FormDocumentation(
        "Stages a file on the server and answers with the path to send it by. The path is "
          + "what `POST message/multipart`'s `filePath` and `POST chat/{guid}/icon`'s take: "
          + "nothing else on this API accepts a path from a client, and this store is the only "
          + "place one is allowed to point.",
        files: [FilePart("attachment", "The file to stage on the server.")])),
    [])
}
