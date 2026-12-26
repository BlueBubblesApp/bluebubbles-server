//  ChatControlInputs
//  What the `/api/v2/chat` conversation controls read: muting, filtering, accepting a sender,
//  spam and junk, and clearing history.
//
//  Small bodies, but every field here changes what the request DOES (a spam report that
//  reaches a carrier cannot be withdrawn), so each is described rather than left to be
//  discovered by trial and error.

import BBCore

/// Fields more than one control declares, described once.
enum ChatControlFields {
  /// The push to the user's other devices, on both mute routes.
  static let syncToPairedDevice = InputField.boolean("syncToPairedDevice")
    .described(
      "Push the change to the user's other devices. Defaults to true, which is what "
        + "Messages' own toggle does.")

  /// The dry run, on both spam routes.
  static let dryRun = InputField.boolean("dryRun")
    .described("Answer with what would happen and change nothing. Defaults to false.")
}

/// `POST chat/:guid/mute`.
package enum ChatMuteInput {
  package static let mutedUntil = InputField.value("mutedUntil")
    .described(
      "When the mute lifts: epoch MILLISECONDS, or an ISO 8601 string. Absolute, so a "
        + "device with a skewed clock is computing the instant itself.")
  package static let durationSeconds = InputField.number("durationSeconds")
    .described(
      "How long to mute for, counted from the SERVER's clock. This is the one to send "
        + "from a phone: it is what keeps a one-hour mute from arriving already expired.")
  package static let indefinite = InputField.boolean("indefinite")
    .described(
      "`true` mutes until something unmutes it, and wins over the other two. The same as "
        + "sending none of them, for a client that would rather say so.")
  package static let syncToPairedDevice = ChatControlFields.syncToPairedDevice

  package static let input = RouteInput(
    Self.self,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Mutes a conversation and answers with the resulting state. THREE WAYS TO SAY "
          + "WHEN, and sending none of them mutes indefinitely, which is what Messages' own "
          + "Hide Alerts does and should not need a magic value.",
        examples: [
          BodyExample(
            "hide-alerts",
            "Mute until something unmutes it.",
            "The common case, and the one an empty body already does. Sending `indefinite` "
              + "says so out loud rather than relying on the absence of the other fields.",
            .obj([("indefinite", .bool(true)), ("syncToPairedDevice", .bool(true))])),
          BodyExample(
            "for-an-hour",
            "Mute for a fixed length of time.",
            "Relative, so the server does the arithmetic. A phone computing the instant "
              + "itself is how a one-hour mute becomes one that already lapsed.",
            .obj([("durationSeconds", .int(3600))])),
          BodyExample(
            "until-a-moment",
            "Mute until a particular time.",
            "Epoch milliseconds, matching every other timestamp on this API; an ISO 8601 "
              + "string is accepted too, because half the clients that reach this server "
              + "send those.",
            .obj([("mutedUntil", .int(1_788_440_082_220))])),
        ],
        required: false)),
    [mutedUntil, durationSeconds, indefinite, syncToPairedDevice])
}

/// `DELETE chat/:guid/mute`.
package enum ChatUnmuteInput {
  package static let syncToPairedDevice = ChatControlFields.syncToPairedDevice

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Unmutes a conversation and answers with the resulting state.",
      example: .obj([("syncToPairedDevice", .bool(true))]), required: false),
    [syncToPairedDevice])
}

/// `POST chat/:guid/known`.
package enum ChatMarkKnownInput {
  package static let saveInContacts = InputField.boolean("saveInContacts")
    .described(
      "Also write the sender to the address book. Defaults to FALSE: accepting a "
        + "sender is not the same as editing the user's contacts.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Accepts a sender, moving the conversation out of Unknown Senders.",
      example: .obj([("saveInContacts", .bool(false))]), required: false),
    [saveInContacts])
}

/// `POST chat/:guid/spam`.
package enum ChatMarkSpamInput {
  package static let reportToCarrier = InputField.boolean("reportToCarrier")
    .described(
      "Also report it to the carrier. Defaults to FALSE, and think before setting it: "
        + "the report is an SMS sent from the user's own number and cannot be undone.")
  package static let dryRun = ChatControlFields.dryRun

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Marks a conversation as spam.",
      example: .obj([("reportToCarrier", .bool(false)), ("dryRun", .bool(true))]),
      required: false),
    [reportToCarrier, dryRun])
}

/// `POST chat/:guid/junk`.
package enum ChatReportJunkInput {
  package static let reportToCarrier = InputField.boolean("reportToCarrier")
    .described(
      "Also report it to the carrier. Defaults to FALSE, and the report is an SMS from "
        + "the user's own number that cannot be withdrawn.")
  package static let dryRun = ChatControlFields.dryRun

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Reports a conversation as junk, which also deletes it locally.",
      example: .obj([("reportToCarrier", .bool(false)), ("dryRun", .bool(true))]),
      required: false),
    [reportToCarrier, dryRun])
}

/// `POST chat/:guid/filter`.
package enum ChatSetFilterInput {
  package static let category = InputField.integer("category", .wholeJSON)
    .described(
      "`0` inbox, `1` unknown senders, `2` junk. Anything else is refused, naming the "
        + "three."
    )
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Moves a conversation between the sidebar's filter buckets. Only the three buckets "
        + "this Mac has been observed to use are accepted: IMCore takes any number, and a "
        + "conversation put in a bucket Messages has no row for leaves the inbox and appears "
        + "nowhere, with a 200 saying it worked.",
      example: .obj([("category", .int(0))])),
    [category])
}

/// `DELETE chat/:guid/messages`.
package enum ChatClearHistoryInput {
  package static let confirm = InputField.boolean("confirm")
    .described(
      "Must be `true`. Anything else, the field absent included, is refused with the "
        + "reason."
    )
    .required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Deletes every message in a conversation, on every device on this account. NOT "
        + "reversible, and the confirmation is in the BODY on purpose: a query parameter "
        + "gets copied from one request to the next, and this is one typo away from emptying "
        + "a conversation nobody meant to touch.",
      example: .obj([("confirm", .bool(true))])),
    [confirm])
}
