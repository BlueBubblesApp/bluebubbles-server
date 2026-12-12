//  MCPSendTools
//  The two tools that send: a text message, and a tapback on a message.
//
//  **Neither decides whether it may send.** Each reads its arguments and hands the send to
//  `MCPSendGate`, which applies the sending rules in their one order and is the only caller
//  of the send target. A rule written into a tool here would hold for that tool alone.
//
//  **Identifiers, and as little free text as a send can have.** Both take a `chat_id` a read
//  returned, never an address, so neither can start a conversation or reach a new person.
//  A message is text only, at most `textLimit` characters: no subject, effect, attachment or
//  link preview. A reaction is one of six names and a `message_id`, which has to be a
//  message in that chat, or a token confined to one chat could react in another.
//
//  Both are listed only while Allow Sending is on, and `react_to_message` only while the
//  Private API helper is connected, so a model is not shown a tool it cannot use. Called
//  anyway, each is refused by the same rule that hid it.

import BBCore
import Foundation

package enum MCPSendTools {

  /// The longest text one message may carry.
  package static let textLimit = 2_000
  static let identifierLimit = 1...200
  static let requestIdentifierLimit = 1...128

  private static let output = MCPSchema.object(
    [
      "message_id": MCPSchema.nullableString(
        "Identifies the message that was sent. Null when Messages has not reported it yet."),
      "sent_at": MCPSchema.nullableString("When it was sent, as an ISO 8601 timestamp."),
      "chat_id": MCPSchema.string("The chat it was sent to."),
      "duplicate": MCPSchema.boolean(
        "True when this call repeated an earlier client_request_id: nothing was sent again, "
          + "and this is the first call's result."),
    ], required: ["message_id", "sent_at", "chat_id", "duplicate"])

  private static let requestIdentifier = MCPSchema.string(
    "Your own identifier for this send. If a call times out, repeat it with the same value "
      + "and the message is not sent twice.",
    length: requestIdentifierLimit)

  // MARK: - send_message

  package static let sendMessage = MCPTool(
    name: "send_message",
    title: "Send Message",
    description: "Sends a text message to an existing chat in Messages, as the person whose "
      + "Mac this is. The message goes to real people and cannot be taken back, so send "
      + "only what you were asked to send. Takes a chat_id from list_chats; it cannot start "
      + "a new conversation or message an address. Text only, at most 2,000 characters.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat to send to, from list_chats."),
        "text": MCPSchema.string("The message's text.", length: 1...textLimit),
        "client_request_id": requestIdentifier,
      ], required: ["chat_id", "text"]),
    outputSchema: output,
    annotations: .send,
    grant: .send,
    reference: "Sends text to an existing chat. No subject, effect, attachment or link "
      + "preview. Answers the new message's `message_id` and `sent_at`. Listed only "
      + "while **Allow Sending** is on",
    admission: { await $0.sending.admission() },
    isListed: { await $0.sending.isSendingAllowed() },
    run: { arguments, context in
      let chatID = try arguments.requiredString("chat_id", length: identifierLimit)
      let requestID = try arguments.string("client_request_id", length: requestIdentifierLimit)
      let outcome = try await context.sending.perform(
        MCPSendGate.Request(
          tool: "send_message", chatID: chatID, requestID: requestID,
          content: { _ in try arguments.requiredString("text", length: 1...textLimit) },
          fingerprint: { text in fingerprint(["send_message", chatID, text]) },
          send: { text, target in try await target.sendText(text, toChat: chatID) }),
        caller: context.caller)
      return result(outcome, chatID: chatID)
    })

  // MARK: - react_to_message

  package static let reactToMessage = MCPTool(
    name: "react_to_message",
    title: "React to Message",
    description: "Adds a tapback to a message in a chat, as the person whose Mac this is. "
      + "The other people in the chat see it. Takes the chat_id and the message_id from "
      + "get_chat_messages, and one of: love, like, dislike, laugh, emphasize, question.",
    inputSchema: MCPSchema.object(
      [
        "chat_id": MCPSchema.string("The chat the message is in."),
        "message_id": MCPSchema.string("The message to react to, from get_chat_messages."),
        "reaction": .object([
          "type": .string("string"),
          "description": .string("Which tapback to add."),
          "enum": .array(MCPReaction.allCases.map { .string($0.rawValue) }),
        ]),
        "client_request_id": requestIdentifier,
      ], required: ["chat_id", "message_id", "reaction"]),
    outputSchema: output,
    annotations: .send,
    grant: .send,
    reference: "Adds a tapback to a message in that chat. Needs the Private API: listed only "
      + "while **Allow Sending** is on and the helper is connected",
    admission: { await $0.sending.admission() },
    isListed: { context in
      guard await context.sending.isSendingAllowed() else { return false }
      return await context.sending.target.reactionsAvailable()
    },
    run: { arguments, context in
      let chatID = try arguments.requiredString("chat_id", length: identifierLimit)
      let requestID = try arguments.string("client_request_id", length: requestIdentifierLimit)
      let target = context.sending.target
      let outcome = try await context.sending.perform(
        MCPSendGate.Request(
          tool: "react_to_message", chatID: chatID, requestID: requestID,
          content: { chat in
            let messageID = try arguments.requiredString("message_id", length: identifierLimit)
            let name = try arguments.requiredString("reaction", length: 1...32)
            guard let reaction = MCPReaction(rawValue: name) else {
              throw MCPToolFailure(
                "`reaction` must be one of: "
                  + MCPReaction.allCases.map(\.rawValue).joined(separator: ", ") + ".")
            }
            guard try await target.isMessage(messageID, in: chat) else {
              throw MCPToolFailure(
                "There is no message with that message_id in this chat. Use get_chat_messages "
                  + "to find the message's identifier.")
            }
            return Reaction(reaction: reaction, messageID: messageID)
          },
          fingerprint: {
            fingerprint(["react_to_message", chatID, $0.messageID, $0.reaction.rawValue])
          },
          send: { content, target in
            try await target.react(content.reaction, toMessage: content.messageID, inChat: chatID)
          }),
        caller: context.caller)
      return result(outcome, chatID: chatID)
    })

  private struct Reaction: Sendable {
    let reaction: MCPReaction
    let messageID: String
  }

  // MARK: - Shared

  /// A value that differs when what is to be sent does. Held for ten minutes in place of
  /// the content, in memory only, so it need not be stable across runs.
  private static func fingerprint(_ parts: [String]) -> Int {
    var hasher = Hasher()
    hasher.combine(parts)
    return hasher.finalize()
  }

  private static func result(_ outcome: MCPSendGate.Outcome, chatID: String) -> MCPToolOutput {
    MCPToolOutput(
      structured: .object([
        "message_id": outcome.message.id.map { .string($0) } ?? .null,
        "sent_at": outcome.message.sentAt.map { .string(ISO8601Timestamp.string(from: $0)) }
          ?? .null,
        "chat_id": .string(chatID),
        "duplicate": .bool(outcome.isRepeat),
      ]), resultCount: 1)
  }
}
