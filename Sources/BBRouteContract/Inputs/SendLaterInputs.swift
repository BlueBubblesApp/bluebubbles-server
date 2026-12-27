//  SendLaterInputs
//  What `/api/v2/message/send-later` reads: scheduling a message with Apple, listing what is
//  pending, and changing, releasing or canceling one before it goes out.
//
//  The schedule route takes the text send's fields, read the same way (`SendFields`), and a
//  delivery time. Times are epoch MILLISECONDS, read as a number and documented as the
//  integer every client sends.

import BBCore

/// `POST message/send-later`.
package enum MessageSendLaterInput {
  package static let chatGuid = SendFields.chatGuid
    .described("The conversation to send to.").required()
  package static let message = SendFields.message.described("The text to send.").required()
  package static let scheduledFor = InputField.number("scheduledFor")
    .documented(as: .integer)
    .described("When to deliver it, in epoch MILLISECONDS. Must be in the future.")
    .required()
  package static let tempGuid = SendFields.tempGuid.described("Echoed back on the sent message.")
  package static let subject = SendFields.subject.described("Subject line.")
  package static let effectId = SendFields.effectId.described("A send effect.")
  package static let selectedMessageGuid = SendFields.selectedMessageGuid
    .described("The message this one replies to.")
  package static let partIndex = SendFields.partIndex
    .described("Which part of the replied-to message.")
  package static let ddScan = SendFields.ddScan
    .described("Scan the text for links before it is scheduled, as on `message/text`.")
  package static let textFormatting = SendFields.textFormatting

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Schedules a message with Apple, so it sends whether or not this Mac is awake.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("message", .string("Happy birthday!")),
        ("scheduledFor", .int(1_788_440_082_220)),
      ])),
    [
      chatGuid, message, scheduledFor, tempGuid, subject, effectId, selectedMessageGuid,
      partIndex, ddScan, textFormatting,
    ])
}

/// `GET message/send-later`. `with` is a relation list, read as every listing reads it.
package enum MessagePendingScheduledInput {
  package static let chatGuid = InputField.string("chatGuid", in: .query)
    .described("Only the pending messages in this conversation. Without it, every one.")

  package static let input = RouteInput(Self.self, [chatGuid])
}

/// `PUT message/send-later/:guid`.
package enum MessageRescheduleInput {
  package static let chatGuid = SendFields.chatGuid
    .described("The conversation the scheduled message is in.").required()
  /// `editedMessage` is the edit route's name for the same thing, and is accepted for it.
  package static let message = SendFields.message.aliased("editedMessage")
    .described("Replacement text. Leaves the time alone if sent alone.")
  package static let scheduledFor = InputField.number("scheduledFor")
    .documented(as: .integer)
    .described("A new delivery time, epoch MILLISECONDS. Leaves the text alone if sent alone.")
  package static let partIndex = SendFields.partIndex
    .described("Which part to rewrite. Defaults to 0.")
  package static let textFormatting = SendFields.textFormatting
    .described(
      SendFields.textFormattingProperty.description
        + " Styles the replacement text, so it needs `message`; without it the new text is "
        + "plain.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Changes a pending message's text, its delivery time, or both.",
      example: .obj([
        ("chatGuid", .string("iMessage;-;+15551234567")),
        ("message", .string("Actually, happy anniversary!")),
        ("scheduledFor", .int(1_788_443_682_220)),
      ])),
    [chatGuid, message, scheduledFor, partIndex, textFormatting])
}

/// `POST message/send-later/:guid/send-now`.
package enum MessageSendScheduledNowInput {
  package static let chatGuid = SendFields.chatGuid
    .described("The conversation the scheduled message is in.").required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Delivers a pending message immediately.",
      example: .obj([("chatGuid", .string("iMessage;-;+15551234567"))])),
    [chatGuid])
}

/// `DELETE message/send-later/:guid`.
package enum MessageCancelScheduledInput {
  package static let chatGuid = SendFields.chatGuid
    .described("The conversation the scheduled message is in.").required()

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Cancels a pending message. Its row is deleted, not marked canceled.",
      example: .obj([("chatGuid", .string("iMessage;-;+15551234567"))])),
    [chatGuid])
}
