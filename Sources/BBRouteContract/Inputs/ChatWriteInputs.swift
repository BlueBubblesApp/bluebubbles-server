//  ChatWriteInputs
//  What the conversation administration routes read: renaming, membership, read state,
//  typing, leaving, deleting, the group photo and pinning.
//
//  Most of these take nothing but the path, and say so in a `.none` body so the document
//  answers "what do I send here?" rather than leaving a reader to infer it.

/// `PUT chat/:guid`.
package enum ChatUpdateInput {
  // No numeric rule, so `min:1` measures CHARACTERS and the message says so.
  package static let displayName = InputField.string("displayName")
    .rules(.string, .min(1))
    .described(
      "The new group name, at least one character. An empty string is a 400: omit the "
        + "field to change nothing, rather than sending one.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Renames a GROUP conversation. A body with no `displayName` answers 200 and changes "
        + "nothing, as the reference does; renaming a one-to-one chat is refused, because "
        + "Messages accepts that request, reports success and does nothing.",
      example: .obj([("displayName", .string("Weekend plans"))]), required: false),
    [displayName])
}

/// `POST chat/:guid/participant` and `POST chat/:guid/participant/add`.
///
/// The address arrives in the body or, failing that, in the query string, so it is declared
/// in both places; the reference validates the body's.
package enum ChatAddParticipantInput {
  package static let address = InputField.string("address")
    .rules(.required, .string)
    .required()
    .described(
      "The phone number or email address to add. Accepted as a query parameter too, "
        + "which is what makes the DELETE spelling of the removal route usable.")

  /// The query-string spelling, read when the body has none.
  package enum Query {
    package static let address = InputField.string("address", in: .query)
      .described("Participant to add. May also be sent in the body.")
  }

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Adds someone to a group conversation. Two routes share this: `POST :guid/participant` "
        + "is the older spelling and `POST :guid/participant/add` the newer, and both ship.",
      example: .obj([("address", .string("+15551234567"))])),
    [Query.address, address])
}

/// `DELETE chat/:guid/participant` and `POST chat/:guid/participant/remove`.
package enum ChatRemoveParticipantInput {
  package static let address = InputField.string("address")
    .rules(.required, .string)
    .required()
    .described(
      "The participant to remove, as it appears in the chat's `participants`. Accepted "
        + "as a query parameter too, for clients whose HTTP layer will not put a body on "
        + "a DELETE.")

  /// The query-string spelling, read when the body has none.
  package enum Query {
    package static let address = InputField.string("address", in: .query)
      .described("Participant to remove. May also be sent in the body.")
  }

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Removes someone from a group conversation. Two routes share this: "
        + "`DELETE :guid/participant` is the older spelling and "
        + "`POST :guid/participant/remove` the newer, and both ship.",
      example: .obj([("address", .string("+15551234567"))])),
    [Query.address, address])
}

/// `POST chat/:guid/icon`. A file upload under `icon`, with no text fields.
package enum ChatSetGroupIconInput {
  package static let input = RouteInput(
    Self.self,
    body: .form(
      FormDocumentation(
        "Sets a group's photo. A JSON body of `{\"filePath\": …}` is accepted in place of the "
          + "form, for a file already staged by `POST attachment/upload`; the path is confined "
          + "to that store, so an arbitrary path on the Mac is refused.",
        files: [FilePart("icon", "Image to use as the group photo.")])),
    [])
}

// MARK: - Routes that take only the path

/// `DELETE chat/:guid`.
package enum ChatDeleteInput {
  package static let input = RouteInput(
    Self.self,
    body: .none("The conversation is the path. It is deleted on every device on this account."),
    [])
}

/// `POST chat/:guid/leave`.
package enum ChatLeaveInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path; leaving takes no options."), [])
}

/// `POST chat/:guid/read`.
package enum ChatMarkReadInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path. Marks everything in it read."), [])
}

/// `POST chat/:guid/unread`.
package enum ChatMarkUnreadInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path. Marks it unread."), [])
}

/// `POST chat/:guid/typing`.
package enum ChatStartTypingInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path. Starts the typing indicator."), [])
}

/// `DELETE chat/:guid/typing`.
package enum ChatStopTypingInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path. Stops the typing indicator."), [])
}

/// `DELETE chat/:guid/:messageGuid`.
package enum ChatDeleteMessageInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "Both identifiers are in the path: the conversation, then the message inside it."),
    [])
}

/// `POST chat/:guid/pin`.
package enum ChatPinInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path; pinning takes no options."), [])
}

/// `POST chat/:guid/share/contact/decline`.
package enum ChatDeclineContactSharingInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path; declining takes no options."), [])
}

/// `DELETE chat/:guid/pin`.
package enum ChatUnpinInput {
  package static let input = RouteInput(
    Self.self, body: .none("The conversation is the path; unpinning takes no options."), [])
}

/// `POST chat/new`.
package enum ChatCreateInput {
  // `strings`, which refuses an element that is not a string rather than dropping it:
  // `["+12025550143", 12025550144]` would otherwise create the chat without the second person,
  // answered 200. The reference cannot create that chat either, so no working client sends it.
  package static let addresses = InputField.strings("addresses")
    .rules(.required, .array)
    .described(
      "Who the conversation is with. One address makes a one-to-one chat, two or more a group.")
  package static let message = InputField.string("message")
    .rules(.string)
    .described(
      "The first message. Optional with the Private API, REQUIRED without it: there is no "
        + "other way to bring a chat into existence, so a create with no message is refused "
        + "with that as the reason.")
  package static let method = InputField.string("method")
    .rules(.string, .inList(["apple-script", "private-api"]))
    .described(
      "`apple-script` or `private-api`. Accepted, and NOT acted on: this server chooses the "
        + "backend from what it has, so naming one cannot force it. Documented because "
        + "clients send it and the reference validates it."
    )
    .inert("the backend is chosen from what this server has; naming one cannot force it")
  package static let service = InputField.string("service")
    .rules(.string, .inList(["iMessage", "SMS"]))
    .described("`iMessage` or `SMS`. Defaults to `iMessage`.")
  package static let tempGuid = InputField.string("tempGuid")
    .rules(.string)
    .described(
      "Client-generated id echoed back on the message the create sent, so a client can match "
        + "it to the row it inserted optimistically.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Creates a conversation and answers with the whole chat: its participants, and the "
          + "message the create sent. What is possible depends on the configuration — the "
          + "Private API creates either kind and needs no first message; without it a "
          + "ONE-TO-ONE chat is created by sending `message` through AppleScript, and a GROUP "
          + "needs the user-installed Shortcut.",
        examples: [
          BodyExample(
            "one-to-one",
            "A new chat with one person.",
            "Works on every configuration. Without the Private API the chat comes into "
              + "existence as a side effect of sending `message`, which is why it is here.",
            .obj([
              ("addresses", .array([.string("+15551234567")])),
              ("service", .string("iMessage")),
              ("message", .string("Hey!")),
              ("tempGuid", .string("6E2C1A2B-0F2E-4E77-9B6C-2E5A3D9F1A44")),
            ])),
          BodyExample(
            "group",
            "A new group chat.",
            "Needs the Private API or the installed Shortcut. A server with neither refuses "
              + "this and names the setting that fixes it rather than failing generically.",
            .obj([
              (
                "addresses",
                .array([
                  .string("+15551234567"), .string("+15557654321"),
                  .string("someone@example.com"),
                ])
              ),
              ("service", .string("iMessage")),
              ("message", .string("Making a group for the weekend")),
            ])),
        ])),
    [
      addresses, message, method, service, tempGuid,
      // Validated by the reference and read by nothing on either server: a chat is created
      // with no effect and no subject, so they are rules with no field behind them.
      InputDescriptor.rule("effectId", [.string]),
      InputDescriptor.rule("subject", [.string]),
    ])
}

/// `GET chat/pinned`.
package enum ChatPinnedInput {
  package static let with = RelationListInput.with("`participants`, `lastmessage`")

  package static let input = RouteInput(Self.self, [with])
}
