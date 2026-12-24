//  PrivateAPIClient+Messages
//  The roles that act on a message already in a chat: `MessageMutation`,
//  `ScheduledMessaging` and `MessageQuerying`. A mutation or a scheduling call names its
//  message by GUID and its chat together, because the helper cannot derive the chat from
//  the message (see `editMessage`).
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: MessageMutation {

  /// Editing needs the chat, and the helper cannot derive it.
  ///
  /// MEASURED: an `IMMessageItem` retrieved by GUID reports `chatIdentifier = nil`, so
  /// there is nothing on the message to look a conversation up by. The chat-less form of
  /// this call is deliberately absent: it could only ever fail. The server resolves the
  /// chat from chat.db instead, which is authoritative and free.
  package func editMessage(
    _ guid: MessageGUID,
    in chat: ChatIdentifier,
    partIndex: Int,
    newText: String,
    formatting: [FormattedRange],
    backwardCompatibilityText: String
  ) async throws {
    try await perform(
      MessagesHelper.EditMessage(
        guid, chat: chat, partIndex: partIndex, newText: newText,
        formatting: formatting, backwardCompatibilityText: backwardCompatibilityText))
  }

  package func unsendMessage(_ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int)
    async throws
  {
    try await perform(MessagesHelper.UnsendMessage(guid, chat: chat, partIndex: partIndex))
  }

  package func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.DeleteMessage(guid, chat: chat))
  }

  package func notifyAnyways(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.NotifyAnyways(guid, chat: chat))
  }
}

extension PrivateAPIClient: ScheduledMessaging {

  package func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws {
    try await perform(
      MessagesHelper.EditScheduledMessage(
        guid, chat: chat, partIndex: partIndex, newText: newText, formatting: formatting))
  }

  package func rescheduleMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, to date: Date
  ) async throws {
    try await perform(MessagesHelper.RescheduleMessage(guid, chat: chat, to: date))
  }

  package func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.SendScheduledNow(guid, chat: chat))
  }

  package func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.CancelScheduledMessage(guid, chat: chat))
  }
}

extension PrivateAPIClient: MessageQuerying {

  package func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String? {
    // No `path`, or an empty one, is the helper saying the message has none.
    let path = try await perform(MessagesHelper.BalloonBundleMediaPath(guid)).path
    return path?.isEmpty == false ? path : nil
  }
}
