//  IMCoreBridge+Presence
//  Typing indicators and read state: what the other end can see about you.
//  `ChatPresence`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  package func startTyping(chat: ChatIdentifier) async throws {
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).setLocalUserIsTyping(true)
    }
  }

  package func stopTyping(chat: ChatIdentifier) async throws {
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).setLocalUserIsTyping(false)
    }
  }

  /// Derived from the last incoming message rather than read directly: IMCore has no "is
  /// the other person typing" property, only a message that *is* a typing indicator.
  package func checkTypingStatus(chat: ChatIdentifier) async throws -> Bool {
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).isRemoteTyping()
    }
  }

  /// Read state lives on the CONVERSATION. Calling it on IMChat (which the previous pass
  /// did) reaches a different object graph.
  package func markRead(chat: ChatIdentifier) async throws {
    try translating {
      try requireConversation(chat).markAllMessagesAsRead()
    }
  }

  package func markUnread(chat: ChatIdentifier) async throws {
    try translating {
      try requireConversation(chat).markLastMessageAsUnread()
    }
  }
}
