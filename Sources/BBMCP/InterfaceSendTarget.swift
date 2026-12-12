//  InterfaceSendTarget
//  The sending tools' target, over the send interface every other caller uses.
//
//  A send here is `MessageSender.sendText` or `MessageSender.react` and nothing else. Both
//  reach Messages through the interface's own door, so a refusal from Messages is the same
//  failure it is on a REST route, and this module names neither the helper nor AppleScript.
//
//  **The requested identifier is what is sent to, untouched.** A `chat_id` whose prefix names
//  SMS or RCS is an instruction about the service, and the interface honors it; rewriting
//  the identifier to the row's own spelling before the send would discard it. The row is
//  looked up only to answer "does this chat exist" and "is this the chat the allowlist
//  names", and both lookups are the interface's, by the chat match plan.
//
//  A text send asks for no link scan, so a URL in an assistant's text goes out as text and
//  Messages fetches no preview for it.

import BBCore
import BBIMessageModel
import BBInterfaces
import Foundation

extension InterfaceDataSource: MCPSendTarget {

  package func chat(_ chatID: String) async throws -> MCPChatReference {
    let interfaces = try await required()
    guard
      let projection = try await interfaces.chat.find(
        guid: chatID, query: ChatInterface.Query(withParticipants: true))
    else { throw MCPDataError.unknownChat }
    let addresses = projection.participants.map(\.id)
    let names = try await names(for: addresses)
    return MCPChatReference(
      row: projection.row.rowID,
      name: Self.chatName(
        displayName: projection.row.displayName,
        participants: addresses.map { names[$0] ?? $0 }))
  }

  package func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool {
    let interfaces = try await required()
    guard
      let message = try await interfaces.message.find(
        guid: messageID, query: MessageReader.Query(withChats: true, withHandle: false))
    else { return false }
    return message.relations.chats.contains { $0.rowID == chat.row }
  }

  package func reactionsAvailable() async -> Bool {
    await status().reactionsAvailable
  }

  package func sendText(_ text: String, toChat chatID: String) async throws -> MCPSentMessage {
    let interfaces = try await required()
    let outcome = try await interfaces.sender.sendText(
      MessageSender.SendTextRequest(chatGUID: chatID, text: text, scanForLinks: false))
    return Self.sent(outcome)
  }

  package func react(
    _ reaction: MCPReaction, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    let interfaces = try await required()
    let outcome = try await interfaces.sender.react(
      chatGUID: chatID, targetGUID: messageID, reaction: reaction.rawValue)
    return Self.sent(outcome)
  }

  private static func sent(_ outcome: MessageSender.SendOutcome) -> MCPSentMessage {
    MCPSentMessage(
      id: outcome.messageGUID ?? outcome.message?.row.guid,
      sentAt: outcome.message?.row.date?.date)
  }

  /// What a person would call a chat: its own name, else the people in it.
  static func chatName(displayName: String?, participants: [String]) -> String {
    if let displayName, !displayName.isEmpty { return displayName }
    guard !participants.isEmpty else { return "a chat" }
    let shown = participants.prefix(3).joined(separator: ", ")
    return participants.count > 3 ? "\(shown) and \(participants.count - 3) more" : shown
  }
}
