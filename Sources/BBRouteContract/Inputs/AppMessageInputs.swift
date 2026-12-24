//  AppMessageInputs
//  What the iMessage app routes read: app balloons, Game Pigeon and polls, all under
//  `/api/v2/message`.
//
//  The fields every one of these sends shares (`tempGuid`, and the balloon's image and
//  live-layout marker on both balloon routes) are declared once in `AppMessageFields` and
//  adopted per route, so each route's field still has its own name to be read under.

import BBCore

/// Fields more than one app route declares, described once.
package enum AppMessageFields {
  /// The conversation, with the sentence a route gives it.
  package static func chatGuid(_ note: String = "The conversation to send to.")
    -> InputField<String>
  {
    InputField.string("chatGuid").described(note).required()
  }

  /// The same correlation token, and the same deduplication, as `message/multipart`.
  package static let tempGuid = InputField.string("tempGuid")
    .described(
      "Client-generated id echoed back on the sent message and on the `new-message` event "
        + "that matches it, so a client can swap its placeholder for the real row. Also the "
        + "deduplication key: the same request again waits for the send under it and is "
        + "given its answer, or its error, without sending twice; a different send under a "
        + "`tempGuid` still in flight is refused.")

  /// The balloon's image, on both balloon routes.
  package static let image = InputField.string("image")
    .described(
      "The balloon's image, base64 (a `data:image/…;base64,` prefix is accepted): the "
        + "picture the layout shows, such as the game board. JPEG, PNG or HEIC, at most 4 MB; "
        + "send a thumbnail. It travels as a hidden attachment on the balloon message, as a "
        + "genuine one does. Not the app icon, which the server supplies.")

  /// The live-layout marker, on both balloon routes.
  package static let liveLayout = InputField.boolean("liveLayout")
    .described(
      "Mark the balloon LIVE, so the recipient's extension draws its own view in the "
        + "transcript rather than the caption and icon. Every message a current Game Pigeon "
        + "sends carries it; without it a Game Pigeon turn arrives as a template balloon. "
        + "Default false.")

  /// The payload as name and value pairs, taken apart by the route's own mapper.
  package static let fields = InputField.value("fields")
    .described(
      "The payload as a query string, in order. A plain object is accepted too when order "
        + "does not matter."
    )
    .documented(
      as: .array(
        of: .object(properties: [
          InputProperty("name", .string, "The field's name.", required: true),
          InputProperty(
            "value", .string, "Its value. An empty string is a real value.", required: true),
        ])))

  /// One `fields` entry of an example: the name and value pair every entry is.
  static func field(_ name: String, _ value: String) -> OrderedJSON {
    .obj([("name", .string(name)), ("value", .string(value))])
  }
}

// MARK: - Polls

/// `POST message/poll`.
package enum MessageCreatePollInput {
  package static let chatGuid = AppMessageFields.chatGuid()
  package static let tempGuid = AppMessageFields.tempGuid
  package static let options = InputField.strings("options")
    .described("The choices, in order. At least two, none empty.")
    .required()
  package static let title = InputField.string("title")
    .described(
      "Accepted and sent, but Messages 26 neither shows a poll title nor keeps one; its "
        + "own updates clear the field. Do not build UI on it.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Sends a new poll. macOS 26 and newer.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("options", .array([.string("Pizza"), .string("Sushi"), .string("Either")])),
      ])),
    [chatGuid, tempGuid, options, title])
}

/// `POST message/poll/:guid/vote`.
package enum MessageVotePollInput {
  package static let chatGuid = AppMessageFields.chatGuid("The conversation the poll is in.")
  package static let tempGuid = AppMessageFields.tempGuid
  package static let optionIds = InputField.strings("optionIds")
    .described(
      "Every option this account is voting for. An empty array retracts every vote. Each "
        + "id must be an option on the poll."
    )
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Casts this account's vote. The selection is complete, not a delta.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("optionIds", .array([.string("16D8D418-28B5-4606-8A71-98C28D556B9C")])),
      ])),
    [chatGuid, tempGuid, optionIds])
}

/// `POST message/poll/:guid/option`.
package enum MessageAddPollOptionInput {
  package static let chatGuid = AppMessageFields.chatGuid("The conversation the poll is in.")
  package static let tempGuid = AppMessageFields.tempGuid
  package static let text = InputField.string("text")
    .described("The choice to add.")
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Adds a choice, which re-sends the poll in its new state.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")), ("text", .string("Thai")),
      ])),
    [chatGuid, tempGuid, text])
}

// MARK: - iMessage app balloons

/// `POST message/app`.
package enum MessageSendAppInput {
  package static let chatGuid = AppMessageFields.chatGuid()
  package static let tempGuid = AppMessageFields.tempGuid
  package static let balloonBundleId = InputField.string("balloonBundleId")
    .described(
      "The app's full balloon bundle id, including the "
        + "`com.apple.messages.MSMessageExtensionBalloonPlugin:<team>:` prefix."
    )
    .required()
  package static let json = InputField.value("json")
    .described(
      "The payload as JSON, sent as a `data:,<base64>` URL. One of `json`, `fields` or "
        + "`url` is required.")
  package static let fields = AppMessageFields.fields
  package static let url = InputField.string("url")
    .described(
      "The payload URL verbatim, for an app whose format is neither of the above; an "
        + "https link, or a `data:` URL with a media type.")
  package static let sessionId = InputField.string("sessionId")
    .described(
      "The `MSSession` UUID. Omit to start a new one; pass the session of the message "
        + "being answered to continue a conversation.")
  package static let appName = InputField.string("appName")
    .described("The app's display name, shown on the balloon.")
  package static let appId = InputField.integer("appId", .wholeJSON)
    .described("The app's App Store id.")
  package static let caption = InputField.string("caption")
    .described("The line shown where the balloon cannot be drawn.")
  package static let image = AppMessageFields.image
  package static let liveLayout = AppMessageFields.liveLayout
  package static let summary = InputField.string("summary")
    .described("The message's fallback summary text.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Sends an iMessage app's balloon. Supply the payload in whichever shape fits. A "
        + "`sessionId` the chat already holds a balloon for makes this a turn in that "
        + "session, linked to its first message so Messages threads them into one balloon. "
        + "The Polls balloon is REFUSED here, because a poll sent this way does not render as "
        + "one; use POST message/poll.",
      // A THIRD-PARTY app, deliberately. The obvious example to reach for is Polls, and
      // Polls is the one balloon this route refuses: an example the server would reject
      // is worse than no example.
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        (
          "balloonBundleId",
          .string(
            "com.apple.messages.MSMessageExtensionBalloonPlugin:QPU8QS3E62"
              + ":com.contextoptional.OpenTable.Messages"
          )
        ),
        ("appName", .string("OpenTable")),
        ("caption", .string("Table for two, 7pm")),
        (
          "fields",
          .array([
            AppMessageFields.field("restaurant", "12345"),
            AppMessageFields.field("time", "19:00"),
          ])
        ),
      ])),
    [
      chatGuid, tempGuid, balloonBundleId, json, fields, url, sessionId, appName, appId,
      caption, image, liveLayout, summary,
    ])
}

/// `POST message/game-pigeon`.
package enum MessageSendGamePigeonInput {
  package static let chatGuid = AppMessageFields.chatGuid()
  package static let tempGuid = AppMessageFields.tempGuid
  package static let fields = AppMessageFields.fields
  package static let version = InputField.integer("version", .wholeJSON)
    .described(
      "Game Pigeon's own payload version, the `ver=` on the payload URL. Echo back the "
        + "one you received; defaults to 52. Genuine invites carry 45 through 50 "
        + "depending on the game and how old the sending app is.")
  package static let sessionId = InputField.string("sessionId")
    .described(
      "The `MSSession` UUID of the game being continued. Omit only for a new invite. A "
        + "move is then sent as a turn in the game, linked to the invite, and the "
        + "transcript shows one balloon rather than one per move.")
  package static let caption = InputField.string("caption")
    .described("The line shown on the balloon, e.g. `Your move.`")
  package static let image = AppMessageFields.image
  package static let liveLayout = AppMessageFields.liveLayout
  package static let teamId = InputField.string("teamId")
    .described(
      "The developer team id in the balloon bundle id. Defaults to Game Pigeon's own.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Sends a Game Pigeon message, doing its payload scramble for you. `sender`, "
        + "`version`, `tver` and `ios` are filled in when absent; everything else is yours, "
        + "and a SHORT field set arrives, renders, and then tells the recipient to update "
        + "GamePigeon. Capture a real invite with GET message/app/:guid and vary it.",
      // A COMPLETE field set, modeled on an invite that was actually opened and played. A
      // three-field example makes a recipient's app say "You need to update to the latest
      // version of GamePigeon".
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("version", .int(45)),
        ("sessionId", .string("2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22")),
        ("caption", .string("Let's play Cup Pong!")),
        (
          "fields",
          .array([
            AppMessageFields.field("sender", "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"),
            AppMessageFields.field("version", "5"),
            AppMessageFields.field("tver", "5"),
            AppMessageFields.field("ios", "26.5.2"),
            AppMessageFields.field("start", ""),
            AppMessageFields.field("caption", "Let's play Cup Pong!"),
            AppMessageFields.field("id", "frWzzfHEQ8COyfyp"),
            AppMessageFields.field("player", "2"),
            AppMessageFields.field("player2", "0A1B2C3D-4E5F-4A6B-8C7D-9E0F1A2B3C4D"),
            AppMessageFields.field("game", "beer"),
            AppMessageFields.field("game_name", "Cup Pong"),
            AppMessageFields.field("seed", "947177914"),
            AppMessageFields.field("mode", "n"),
            AppMessageFields.field("style2", "0"),
            AppMessageFields.field("num", "1"),
          ])
        ),
      ])),
    [chatGuid, tempGuid, fields, version, sessionId, caption, image, liveLayout, teamId])
}
