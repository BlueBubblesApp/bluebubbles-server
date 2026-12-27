//  WriteHandlers+Scheduling
//  Send Later: queueing a message, and changing or releasing one before it goes out.
//
//  One slice of `WriteHandlers`; the entry point that registers every slice is in
//  `WriteHandlers.swift`.

import BBDiagnostics
import BBHTTPAPI
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension WriteHandlers {
  static func registerScheduling(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & SendDeduplicating
  ) {
    // Claimed like every other send. A Send Later request waits for its row as `message/text`
    // does, so a client that times out and retries would otherwise schedule the message
    // twice, and echoed so the client can match the reply to what it drew.
    registry.register(.messageSendLater, reading: context) { request, interfaces in
      let values = try request.values()
      let tempGUID = try values.read(MessageSendLaterInput.tempGuid)
      return try await Self.send(
        claiming: SendClaim(tempGUID, for: request, fields: values), on: context,
        interfaces: interfaces,
        reply: .echoingTempGUID
      ) {
        // The text send's fields and a delivery time; see `SendTextRequest.sendLater(v1:)`.
        try await interfaces.sender.sendText(
          try MessageSender.SendTextRequest.sendLater(v1: values))
      }
    }

    registry.register(.messagePendingScheduled, reading: context) { request, interfaces in
      // `chatGuid` scopes to one conversation; without it, every pending message.
      // `dateCreated` is the delivery time. `with` is read for `chat` and `attachment` only,
      // not the blob columns `message/query` also honors.
      let relations = request.relations()
      let query = MessageReader.Query(
        withChats: relations.chats,
        withAttachments: relations.attachments,
        withHandle: true
      )
      let messages = try await interfaces.sendLater.pendingScheduledMessages(
        chatGUID: try request.read(MessagePendingScheduledInput.chatGuid), query: query)
      return .page(interfaces.message.serialize(messages, query: query))
    }

    registry.register(.messageReschedule, reading: context) { request, interfaces in
      try await reschedule(request, interfaces: interfaces)
    }

    registry.register(.messageSendScheduledNow, reading: context) { request, interfaces in
      let values = try request.values()
      try await interfaces.sendLater.sendScheduledMessageNow(
        chatGUID: try values.require(MessageSendScheduledNowInput.chatGuid),
        messageGUID: try request.requirePathParameter("guid")
      )
      return .data(nil)
    }

    registry.register(.messageCancelScheduled, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let values = try request.values()
      try await interfaces.sendLater.cancelScheduledMessage(
        chatGUID: try values.require(MessageCancelScheduledInput.chatGuid), messageGUID: guid
      )
      // No body: there is no row to answer with once it is canceled.
      return .data(nil)
    }
  }

  /// One PUT for both things a pending message can have changed: its text, its delivery time,
  /// or both in a single call. Either field alone is a complete request.
  private static func reschedule(
    _ request: APIRequestContext, interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let values = try request.values()
    let chatGUID = try values.require(MessageRescheduleInput.chatGuid)
    let guid = try request.requirePathParameter("guid")
    let newText = try values.read(MessageRescheduleInput.message)
    let milliseconds = try values.read(MessageRescheduleInput.scheduledFor)
    guard newText != nil || milliseconds != nil else {
      throw BadRequest("`message` or `scheduledFor` is required")
    }
    let formatting = try TextFormattingBody.parse(
      try values.read(MessageRescheduleInput.textFormatting))
    // Refused rather than ignored: it styles the replacement text, and there is none.
    guard newText != nil || formatting.isEmpty else {
      throw BadRequest("`textFormatting` needs `message`, the text it styles")
    }
    // Text first: it is the one that can be refused, and a rejected edit should not
    // leave the message already moved.
    if let newText {
      try await interfaces.sendLater.editScheduledMessage(
        chatGUID: chatGUID, messageGUID: guid,
        partIndex: try values.read(MessageRescheduleInput.partIndex) ?? 0, newText: newText,
        formatting: formatting)
    }
    if let milliseconds {
      try await interfaces.sendLater.rescheduleMessage(
        chatGUID: chatGUID, messageGUID: guid,
        to: Date(epochMilliseconds: milliseconds))
    }
    return .data(nil)
  }
}
