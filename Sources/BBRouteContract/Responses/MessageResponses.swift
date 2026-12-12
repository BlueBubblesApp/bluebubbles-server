//  MessageResponses
//  What the v2 message routes answer with: an iMessage app's balloon, a poll, and the
//  message rows every v2 send and listing shares with v1.
//
//  The app balloon LEAVES OUT what it has no decoding for (`payload_json`, `payload_fields`,
//  `game_pigeon`): at most one of the three is present, and which one says how the payload
//  was read. Its other fields are `null` when the balloon does not carry them.

import BBCore

/// A name and a value, in the order the payload listed them.
package struct NamedValueResponse: ResponseShape {
  package let name: String
  package let value: String

  package init(name: String, value: String) {
    self.name = name
    self.value = value
  }

  package static let example = Self(name: "game", value: "8ball")

  package static let fieldDescriptions = [
    "name": "The field's name, exactly as the payload spelled it.",
    "value": "Its value, percent-decoded.",
  ]
}

/// A Game Pigeon balloon's fields, decoded from its scrambled payload.
package struct GamePigeonResponse: ResponseShape {
  package let version: Int
  package let game: String?
  package let gameId: String?
  package let fields: [NamedValueResponse]

  package init(version: Int, game: String?, gameId: String?, fields: [NamedValueResponse]) {
    self.version = version
    self.game = game
    self.gameId = gameId
    self.fields = fields
  }

  package static let example = Self(
    version: 52, game: "8ball", gameId: "G1",
    fields: [NamedValueResponse.example, NamedValueResponse(name: "id", value: "G1")])

  package static let fieldDescriptions = [
    "version": "Game Pigeon's own format version (`ver`).",
    "game": "The game, when the payload names one. An invite often does not.",
    "game_id": "Game Pigeon's own session id, distinct from `session_id`.",
    "fields":
      "Every field, in order: an ordered list rather than a map, because a name may repeat "
      + "and some games rely on the order.",
  ]
}

/// An iMessage app balloon: `GET message/app/:guid`'s `data`, and the `appPayload` a message
/// row carries under `?with=appPayload`.
package struct AppMessageResponse: ResponseShape {
  package let guid: String
  package let balloonBundleId: String?
  package let appName: String?
  package let appId: Int?
  package let sessionId: String?
  package let summary: String?
  package let caption: String?
  package let url: String?
  @OmittedWhenNil package var payloadJson: FreeFormJSON?
  @OmittedWhenNil package var payloadFields: [NamedValueResponse]?
  @OmittedWhenNil package var gamePigeon: GamePigeonResponse?

  package init(
    guid: String, balloonBundleId: String?, appName: String?, appId: Int?, sessionId: String?,
    summary: String?, caption: String?, url: String?, payloadJson: FreeFormJSON?,
    payloadFields: [NamedValueResponse]?, gamePigeon: GamePigeonResponse?
  ) {
    self.guid = guid
    self.balloonBundleId = balloonBundleId
    self.appName = appName
    self.appId = appId
    self.sessionId = sessionId
    self.summary = summary
    self.caption = caption
    self.url = url
    self.payloadJson = payloadJson
    self.payloadFields = payloadFields
    self.gamePigeon = gamePigeon
  }

  package static let example = Self(
    guid: "B0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F",
    balloonBundleId: "com.apple.messages.MSMessageExtensionBalloonPlugin:0000000000:com.example",
    appName: "BB Test App", appId: 1_234, sessionId: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF",
    summary: "BB test summary", caption: "BB test", url: "data:,eyJtb3ZlIjozfQ==",
    payloadJson: FreeFormJSON(.object(["move": .int(3)])),
    payloadFields: [NamedValueResponse(name: "a", value: "1")],
    gamePigeon: GamePigeonResponse.example)

  package static let fieldDescriptions = [
    "guid": "The message's GUID.",
    "balloon_bundle_id": "The balloon's bundle id, which names the app.",
    "app_name": "The app's name, as the balloon carries it.",
    "app_id": "The App Store id of the app. Null when the balloon carries none.",
    "session_id":
      "The `MSSession` this message belongs to: send it back to continue the thread.",
    "summary": "The balloon's summary text.",
    "caption": "The caption Messages shows under the balloon.",
    "url": "The app's own payload, exactly as it was sent.",
    "payload_json":
      "The payload decoded, when it is a `data:,` URL holding base64 JSON: the app's own "
      + "document, passed through whole. Absent otherwise.",
    "payload_fields":
      "The payload's query string, in order, when it is one rather than JSON. Absent "
      + "otherwise.",
    "game_pigeon":
      "The decoded fields, when this is a Game Pigeon balloon, whose own payload is "
      + "scrambled. Absent otherwise, and the other two decodings are then absent too.",
  ]
}

/// One choice in a poll.
package struct PollOptionResponse: ResponseShape {
  package let id: String
  package let text: String
  package let creatorHandle: String?
  package let canBeEdited: Bool

  package init(id: String, text: String, creatorHandle: String?, canBeEdited: Bool) {
    self.id = id
    self.text = text
    self.creatorHandle = creatorHandle
    self.canBeEdited = canBeEdited
  }

  package static let example = Self(
    id: "8F3A6C1E-2B4D-4E5F-9A70-1C2D3E4F5A6B", text: "Tuesday",
    creatorHandle: "someone@example.com", canBeEdited: true)

  package static let fieldDescriptions = [
    "id": "The choice's id: what a vote names in `optionIds`.",
    "text": "The choice as written.",
    "creator_handle": "Who added it. Null when the poll does not say.",
    "can_be_edited": "Whether its author can still edit it.",
  ]
}

/// One participant's newest vote.
package struct PollVoteResponse: ResponseShape {
  package let guid: String
  package let handle: String?
  package let optionIds: [String]
  package let date: Int64?

  package init(guid: String, handle: String?, optionIds: [String], date: Int64?) {
    self.guid = guid
    self.handle = handle
    self.optionIds = optionIds
    self.date = date
  }

  package static let example = Self(
    guid: "D0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", handle: "someone@example.com",
    optionIds: ["8F3A6C1E-2B4D-4E5F-9A70-1C2D3E4F5A6B"], date: 1_788_396_119_000)

  package static let fieldDescriptions = [
    "guid": "The vote message's GUID.",
    "handle": "Who voted. Null when neither the vote nor its row names them.",
    "option_ids": "The voter's complete selection. Empty when they retracted every vote.",
    "date": "When they voted, in epoch milliseconds. Null when the row has no date.",
  ]
}

/// A poll, as its thread reads now.
package struct PollResponse: ResponseShape {
  package let guid: String
  package let title: String
  package let creatorHandle: String?
  package let sessionId: String?
  package let latestStateGuid: String
  package let options: [PollOptionResponse]
  package let votes: [PollVoteResponse]

  package init(
    guid: String, title: String, creatorHandle: String?, sessionId: String?,
    latestStateGuid: String, options: [PollOptionResponse], votes: [PollVoteResponse]
  ) {
    self.guid = guid
    self.title = title
    self.creatorHandle = creatorHandle
    self.sessionId = sessionId
    self.latestStateGuid = latestStateGuid
    self.options = options
    self.votes = votes
  }

  package static let example = Self(
    guid: "C0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F", title: "Which day?",
    creatorHandle: "someone@example.com", sessionId: "5D1E2F30-4152-4637-8899-AABBCCDDEEFF",
    latestStateGuid: "E0A1C2D3-E4F5-4607-8819-2A3B4C5D6E7F",
    options: [PollOptionResponse.example], votes: [PollVoteResponse.example])

  package static let fieldDescriptions = [
    "guid": "The poll's root message GUID.",
    "title": "The poll's question. Empty when it has none.",
    "creator_handle": "Who created it. Null when the poll does not say.",
    "session_id": "The `MSSession` the poll's thread belongs to.",
    "latest_state_guid":
      "The newest update's GUID, or the root's: what a new vote is associated with.",
    "options": "The choices, in the poll's own order.",
    "votes": "Each participant's newest vote, oldest first.",
  ]
}

extension ResponseDeclaration {
  /// What `GET message/app/:guid` answers with.
  package static let messageAppPayload = Self.object(
    AppMessageResponse.self,
    summary:
      "An iMessage app balloon's payload, decoded where this server can read it. The same "
      + "object a message row carries as `appPayload`.")

  /// What `POST message/app` answers with.
  package static let messageSendApp = Self.entity(
    .message, summary: "The app balloon's message row.")

  /// What `POST message/game-pigeon` answers with.
  package static let messageSendGamePigeon = Self.entity(
    .message, summary: "The Game Pigeon message's row.")

  /// What `POST message/poll` answers with.
  package static let messageCreatePoll = Self.entity(
    .message, summary: "The poll's own message row.")

  /// What `GET message/poll/:guid` answers with.
  package static let messagePoll = Self.object(
    PollResponse.self,
    summary:
      "The poll behind any message of its thread (the root, an update or a vote): its "
      + "choices and each participant's newest vote.")

  /// What `POST message/poll/:guid/vote` answers with.
  package static let messageVotePoll = Self.entity(
    .message,
    summary:
      "The VOTE's message row, not the poll's. A vote is its own message associated with "
      + "the poll's latest state.")

  /// What `POST message/poll/:guid/option` answers with.
  package static let messageAddPollOption = Self.entity(
    .message,
    summary:
      "The update's message row. Adding a choice re-sends the poll in its new state, so "
      + "this is that new state's message.")

  /// What `POST message/sticker` answers with.
  package static let messageSendSticker = Self.entity(
    .message, summary: "The sticker's own message row: a sticker is an associated message.")

  /// What `POST message/send-later` answers with.
  package static let messageSendLater = Self.entity(
    .message,
    summary:
      "The scheduled message's row. `scheduleType` 2 and `scheduleState` 1 or 2 mark it as "
      + "pending; it is not delivered yet, so `dateDelivered` is null.")

  /// What `GET message/send-later` answers with.
  package static let messagePendingScheduled = Self.entityList(
    .message,
    summary:
      "The messages still waiting to be sent, soonest first, as ordinary message rows. "
      + "`dateCreated` is the delivery time.")

  /// What `PUT message/send-later/:guid` answers with.
  package static let messageReschedule = Self.empty(
    summary: "Nothing. Read the message back if you need its new delivery time.")

  /// What `POST message/send-later/:guid/send-now` answers with.
  package static let messageSendScheduledNow = Self.empty(
    summary: "Nothing. The message is delivered and is no longer pending.")

  /// What `DELETE message/send-later/:guid` answers with.
  package static let messageCancelScheduled = Self.empty(
    summary:
      "Nothing. The pending message is deleted rather than marked canceled, so there is no "
      + "row left to answer with.")

  /// What `POST message/hydrate` answers with.
  package static let messageHydrate = Self.entityList(
    .message,
    summary:
      "The messages the GUIDs name, in full. A GUID that no longer resolves is left out "
      + "rather than failing the batch; `metadata.requested` and `metadata.returned` say how "
      + "many.")
}
