//  MCPMessageTools
//  Changing a message already sent: editing it and unsending it.
//
//  Both go through `MCPSendGate` like a send, because the other people in the chat see the
//  result. **Only the owner's own message, and only inside Messages' own time limits**, which
//  are checked here: past them the other devices ignore the change, and the assistant would
//  report as done something nobody else sees.
//
//  **Unsending is not held to the rate limit.** Messages allows it for two minutes, and the
//  gap after a send would refuse the correction of that very send. There is no more of it to
//  do than there were sends, which are limited.

import BBCore
import BBInterfaces
import Foundation

package enum MCPMessageTools {

  package static let editWindow: TimeInterval = 15 * 60
  package static let unsendWindow: TimeInterval = 2 * 60

  private static let ownMessage = MCPSchema.string(
    "The message, from get_chat_messages or the result of a send. It must be one this "
      + "person sent.")

  // MARK: - edit_message

  package static let editMessage = MCPSendingTool(
    name: "edit_message",
    title: "Edit Message",
    description: "Replaces the text of an iMessage this person sent in the last 15 minutes. "
      + "Everyone in the chat sees the new text, marked Edited, and can see the earlier "
      + "versions. Styled words become plain unless `formatting` names them again. Messages "
      + "allows five edits of one message, and none of an SMS message.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat the message is in."),
        "message_id": ownMessage,
        "text": MCPSchema.string("The whole new text.", length: 1...MCPSendTools.textLimit),
        "formatting": MCPOutgoingText.formattingSchema,
        "client_request_id": MCPSendTools.requestIdentifier,
      ], required: ["chat_id", "message_id", "text"]),
    annotations: .change,
    reference: "Replaces the text of an iMessage the server's owner sent in the last 15 "
      + "minutes. Needs the Private API",
    isAvailable: MCPSendTools.hasPrivateAPI,
    content: { call, chat in
      let text = try MCPSendTools.messageText(call.arguments)
      let id = try await changeable(
        call, in: chat, within: editWindow,
        limit: "Messages allows an edit for 15 minutes after a message is sent.")
      return Edit(
        messageID: id, text: text,
        formatting: try MCPOutgoingText.formatting(call.arguments, text: text))
    },
    send: { try await $0.target.edit($1.messageID, to: $1.text, formatting: $1.formatting) }
  ).tool

  private struct Edit: Sendable {
    let messageID: String
    let text: String
    let formatting: [PhraseFormatting]
  }

  // MARK: - unsend_message

  package static let unsendMessage = MCPSendingTool(
    name: "unsend_message",
    title: "Unsend Message",
    description: "Takes back an iMessage this person sent in the last two minutes. It "
      + "disappears for everyone in the chat, who see that a message was unsent. Someone may "
      + "already have read it. It cannot be undone, and does not work for an SMS message.",
    inputSchema: MCPSchema.object(
      ["chat_id": MCPSchema.string("The chat the message is in."), "message_id": ownMessage],
      required: ["chat_id", "message_id"]),
    annotations: .removal,
    reference: "Takes back an iMessage the server's owner sent in the last two minutes. Not "
      + "held to the rate limit. Needs the Private API",
    isMetered: false,
    isAvailable: MCPSendTools.hasPrivateAPI,
    content: { call, chat in
      try await changeable(
        call, in: chat, within: unsendWindow,
        limit: "Messages allows unsending for two minutes after a message is sent.")
    },
    send: { try await $0.target.unsend($1) }
  ).tool

  /// The `message_id` a call names, if it is the owner's own message and still changeable.
  private static func changeable(
    _ call: MCPSendCall, in chat: MCPChatReference, within window: TimeInterval, limit: String
  ) async throws -> String {
    try await MCPSendTools.requirePrivateAPI(call.target)
    let id = try call.arguments.requiredString("message_id", length: MCPSendTools.identifierLimit)
    let message = try await MCPSendTools.requireMessage(id, in: chat, target: call.target)
    guard message.isFromMe else {
      throw MCPToolFailure("Someone else sent that message, so it cannot be changed.")
    }
    guard !message.isUnsent else { throw MCPToolFailure("That message was already unsent.") }
    guard let sentAt = message.sentAt, call.now.timeIntervalSince(sentAt) <= window else {
      throw MCPToolFailure("That message is too old. \(limit) Nothing was changed.")
    }
    return id
  }
}
