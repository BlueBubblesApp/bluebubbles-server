//  MCPSendTarget
//  What the sending tools ask of the server: which chat a `chat_id` names, and the send.
//
//  The tools never reach Messages. They ask this protocol, whose one implementation the
//  server runs is `InterfaceDataSource`, over the same send interface the REST routes use.
//  The seam is here so the sending rules (`MCPSendGate`) are tested against a target that
//  records what it was asked to send and sends nothing.
//
//  **Nothing here takes an address.** A send names a chat by the identifier a read returned,
//  and `chat(_:)` refuses one that names no row, so there is no path from a tool to a chat
//  that does not exist yet or to a person who is not already in a conversation.

import BBCore
import Foundation

/// A chat a `chat_id` resolved to.
package struct MCPChatReference: Sendable, Equatable {
  /// The chat's row. Two identifiers name one chat when they resolve to one row, which is
  /// how an allowlist entry is matched: the identifiers themselves are never compared.
  package let row: Int64
  /// What a person would call the chat: its name, or the people in it. Shown in the
  /// notification a send raises, and never logged or recorded.
  package let name: String

  package init(row: Int64, name: String) {
    self.row = row
    self.name = name
  }
}

/// What a send produced.
package struct MCPSentMessage: Sendable, Equatable {
  /// The new message's identifier, when Messages reported one.
  package let id: String?
  package let sentAt: Date?

  package init(id: String?, sentAt: Date?) {
    self.id = id
    self.sentAt = sentAt
  }
}

/// The tapbacks an assistant may add. Removing one, and the emoji reaction, are left out:
/// the tool takes a name from a closed list, never free text.
package enum MCPReaction: String, Sendable, CaseIterable {
  case love, like, dislike, laugh, emphasize, question
}

package protocol MCPSendTarget: Sendable {
  /// The chat `chatID` names.
  ///
  /// - Throws: `MCPDataError.unknownChat` when it names no chat.
  func chat(_ chatID: String) async throws -> MCPChatReference

  /// Whether the message `messageID` exists and is in `chat`.
  func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool

  /// Whether a reaction can be sent right now, which needs the Private API helper.
  func reactionsAvailable() async -> Bool

  /// Sends plain text to an existing chat: no subject, effect, attachment or link preview.
  func sendText(_ text: String, toChat chatID: String) async throws -> MCPSentMessage

  func react(
    _ reaction: MCPReaction, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage
}

/// The target of an endpoint that was given none: every chat is unknown and nothing is sent.
struct NoSendTarget: MCPSendTarget {
  func chat(_ chatID: String) async throws -> MCPChatReference { throw MCPDataError.unknownChat }
  func isMessage(_ messageID: String, in chat: MCPChatReference) async throws -> Bool { false }
  func reactionsAvailable() async -> Bool { false }

  func sendText(_ text: String, toChat chatID: String) async throws -> MCPSentMessage {
    throw MCPDataError.messagesUnavailable
  }

  func react(
    _ reaction: MCPReaction, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    throw MCPDataError.messagesUnavailable
  }
}
