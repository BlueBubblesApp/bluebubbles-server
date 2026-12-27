//  ScheduleInputs
//  What `/message/schedule` reads: a message for this server to send later, a change to one
//  still pending, and the list and the delete.
//
//  Both routes share the reference's one rule object, so the four fields and their rules are
//  declared once, in `ScheduleFields`, and each route's input copies them with its own
//  sentence for the document. `ScheduleInterface.NewMessage(v1:)` and
//  `ScheduleInterface.Change(v1:)` read each route through its own fields.
//
//  `payload` and `schedule` are kept as sent, because they are stored verbatim and read back
//  verbatim (`ScheduleInterface.Payload`), so each is read as the raw value and documented as
//  the object a client sends.

import BBCore
import Foundation

/// The four fields both schedule routes take, with the reference's rules in its order.
package enum ScheduleFields {
  // `type: "string|in:send-message|required"` splits on `|` into three rules, so the `in`
  // list holds one entry and `required` runs last. Transcribed with that order.
  package static let type = InputField.string("type")
    .rules(.string, .inList(["send-message"]), .required)
  package static let payload = InputField.value("payload").rules(.jsonObject, .required)
  /// Read as the validator's `numeric` reads it: a string of digits passes there, and is a
  /// date here.
  package static let scheduledFor = InputField.date("scheduledFor").rules(
    .numeric, .min(1), .required)
  package static let schedule = InputField.value("schedule").rules(.jsonObject, .required)

  static func payloadSchema(method: String) -> InputSchema {
    .object(properties: [
      InputProperty("chatGuid", .string, "The conversation to send to.", required: true),
      InputProperty("message", .string, "The text to send.", required: true),
      InputProperty("method", .string, method, required: true),
    ])
  }

  static func scheduleSchema(
    interval: String, intervalType: String, endsAt: String
  ) -> InputSchema {
    .object(properties: [
      InputProperty("type", .string, "`once` or `recurring`.", required: true),
      InputProperty("interval", .integer, interval),
      InputProperty("intervalType", .string, intervalType),
      InputProperty("endsAt", .integer, endsAt),
    ])
  }
}

/// `POST message/schedule`.
package enum ScheduleCreateInput {
  package static let type = ScheduleFields.type
    .described("What the entry does. `send-message` is the only kind that exists.")
  package static let payload = ScheduleFields.payload
    .documented(
      as: ScheduleFields.payloadSchema(
        method: "`apple-script` or `private-api`, chosen when the message is scheduled rather "
          + "than when it is sent.")
    )
    .described(
      "What to send when the time comes. All three fields are required, and an empty string "
        + "counts as missing.")
  package static let scheduledFor = ScheduleFields.scheduledFor
    .described(
      "When to send it, epoch MILLISECONDS. A time in the past is refused rather than sent "
        + "immediately: a client with a wrong clock would otherwise fire off a message meant "
        + "for next week, and there is no recalling it.")
  package static let schedule = ScheduleFields.schedule
    .documented(
      as: ScheduleFields.scheduleSchema(
        interval:
          "How many `intervalType` units between sends. At least 1. Required for `recurring`.",
        intervalType:
          "One of `hourly`, `daily`, `weekly`, `monthly`, `yearly`. Required for "
          + "`recurring`, and a value outside that list is refused — a typo used to be "
          + "stored, send once, and go on reporting itself as recurring forever.",
        endsAt:
          "When the series ends, epoch MILLISECONDS. A send that would fall after it is not "
          + "made, and the entry is then finished. Only on `recurring`, and not before "
          + "`scheduledFor`. Left out, the series has no end.")
    )
    .described("How often it repeats. Required even for a one-off.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      JSONBodyDocumentation(
        summary:
          "Schedules a message for this server to send later. The Mac has to be awake and the "
          + "server running when the time comes — hand the message to Apple with "
          + "`POST message/send-later` instead if it has to go out regardless. All four fields "
          + "are required, `schedule` included: a one-off is `{\"type\": \"once\"}`.",
        examples: [
          BodyExample(
            "one-off",
            "One message, at one time.",
            "`schedule` is still required; `{\"type\": \"once\"}` is what a one-off sends, "
              + "and is what the app sends from its conversation view.",
            .obj([
              ("type", .string("send-message")),
              (
                "payload",
                .obj([
                  ("chatGuid", .string("iMessage;-;+15551234567")),
                  ("message", .string("Happy birthday!")),
                  ("method", .string("private-api")),
                ])
              ),
              ("scheduledFor", .int(1_788_440_082_220)),
              ("schedule", .obj([("type", .string("once"))])),
            ])),
          BodyExample(
            "every-week",
            "A message that repeats.",
            "The series counts from `scheduledFor`, and rescheduling moves the whole series "
              + "to the new date rather than keeping it on the original one.",
            .obj([
              ("type", .string("send-message")),
              (
                "payload",
                .obj([
                  ("chatGuid", .string("iMessage;+;chat000000000000000001")),
                  ("message", .string("Standup in 10")),
                  ("method", .string("private-api")),
                ])
              ),
              ("scheduledFor", .int(1_788_440_082_220)),
              (
                "schedule",
                .obj([
                  ("type", .string("recurring")), ("interval", .int(1)),
                  ("intervalType", .string("weekly")),
                ])
              ),
            ])),
        ])),
    [type, payload, scheduledFor, schedule])
}

/// `PUT message/schedule/:id`. The same rules as the create, the reference's one object.
package enum ScheduleUpdateInput {
  package static let type = ScheduleFields.type.described("`send-message`, as on the create.")
    .inert(
      "`send-message` is the only kind, and the rule already refuses any other, so the "
        + "stored entry's kind cannot change: the update reads nothing from it.")
  package static let payload = ScheduleFields.payload
    .documented(as: ScheduleFields.payloadSchema(method: "`apple-script` or `private-api`."))
    .described("The replacement payload, validated exactly as the create's is.")
  package static let scheduledFor = ScheduleFields.scheduledFor
    .described(
      "The new send time, epoch MILLISECONDS, and it must be in the future. Moving it "
        + "restarts a recurring series from the new date.")
  package static let schedule = ScheduleFields.schedule
    .documented(
      as: ScheduleFields.scheduleSchema(
        interval: "Units between sends. At least 1.",
        intervalType: "One of `hourly`, `daily`, `weekly`, `monthly`, `yearly`.",
        endsAt:
          "When the series ends, as on the create. Left out of a `recurring` schedule, the "
          + "end it already has is KEPT, so a client that does not know the field cannot "
          + "remove it; `null` removes it.")
    )
    .described("The replacement recurrence.")

  package static let input = RouteInput(
    Self.self, validates: .body,
    body: .json(
      "Reschedules a PENDING message. One already sent, or failed, is refused rather than "
        + "silently accepted, because a client showing a future send that will never happen "
        + "is worse than an error. Send the whole entry: the same four fields the create "
        + "takes, with the changes in them.",
      example: .obj([
        ("type", .string("send-message")),
        (
          "payload",
          .obj([
            ("chatGuid", .string("iMessage;-;+15551234567")),
            ("message", .string("Actually, happy anniversary!")),
            ("method", .string("private-api")),
          ])
        ),
        ("scheduledFor", .int(1_788_443_682_220)),
        ("schedule", .obj([("type", .string("once"))])),
      ])),
    [type, payload, scheduledFor, schedule])
}

/// `GET message/schedule`. A status outside the three reads as no filter.
package enum ScheduleListInput {
  package static let status = InputField.string("status", in: .query)
    .described(
      "Return only messages in this state.", allowed: ["pending", "sent", "error"])

  package static let input = RouteInput(Self.self, [status])
}

/// `DELETE message/schedule/:id`.
package enum ScheduleDeleteInput {
  package static let input = RouteInput(
    Self.self, body: .none("The scheduled message is `:id` in the path."), [])
}
