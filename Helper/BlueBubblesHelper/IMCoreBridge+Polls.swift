//  IMCoreBridge+Polls
//  Polls, the newest and least settled of these surfaces. `PollControl`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  /// NEW. See `IMPolls`. One synchronous block, as every ChatKit send.
  package func createPoll(_ request: PollCreateRequest) async throws -> SentMessage {
    try translating {
      let conversation = try requireConversation(forSending: request.chat)
      try IMChatRegistry.requireChat(forSending: request.chat).require(.polls)
      let composition = try IMPolls.composition(title: request.title, options: request.options)
      guard conversation.canSend(composition) else {
        throw PrivateAPIError.rejectedByMessages(
          reason: "ChatKit will not send this poll")
      }
      let messages = try conversation.messages(from: composition)
      for message in messages { try conversation.send(message) }
      return try sent(messages, to: request.chat, sending: "poll")
    }
  }

  /// NEW. See `IMPolls.updateComposition`: the same send as a create, in the poll's session.
  package func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage {
    try translating {
      let conversation = try requireConversation(forSending: request.chat)
      try IMChatRegistry.requireChat(forSending: request.chat).require(.polls)
      let message = try IMPolls.updateMessage(request)
      try conversation.send(message, newComposition: false)
      return try sent([message], to: request.chat, sending: "poll update")
    }
  }

  /// NEW. See `IMPolls.voteMessage`.
  package func votePoll(_ request: PollVoteRequest) async throws -> SentMessage {
    try translating {
      let chat = try IMChatRegistry.requireChat(forSending: request.chat)
      let message = try IMPolls.voteMessage(request)
      // Built by a class factory, so the GUID is read or given before the send rather
      // than passed to an initializer; see `IMMessageBuilder.assignedGUID(of:)`.
      let guid = try IMMessageBuilder.assignedGUID(of: message)
      try chat.send(message)
      return try sent([message], to: request.chat, assignedGUID: guid, sending: "vote")
    }
  }
}
