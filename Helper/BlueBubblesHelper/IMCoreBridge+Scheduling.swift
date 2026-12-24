//  IMCoreBridge+Scheduling
//  Messages Messages will send later, and changing one before it goes.
//  `ScheduledMessaging`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  /// NEW. See `IMChat.editScheduledMessage(item:scheduleType:deliveryTime:)`.
  package func rescheduleMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, to date: Date
  ) async throws {
    try await editScheduled(guid, in: chat, scheduleType: ScheduledSend.type, deliveryTime: date)
  }

  /// Send now: schedule type 0 and no delivery time, which is what the transcript's own
  /// "Send Now" passes.
  package func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    try await editScheduled(guid, in: chat, scheduleType: 0, deliveryTime: nil)
  }

  /// NEW. See `IMChat.editScheduledMessageText(item:partIndex:text:)`.
  package func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws {
    let item = try await IMChatHistory.messageItem(guid: guid.rawValue)
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).editScheduledMessageText(
        item: item, partIndex: partIndex,
        text: CKCompositions.editedText(newText, formatting: formatting, partIndex: partIndex))
    }
  }

  private func editScheduled(
    _ guid: MessageGUID, in chat: ChatIdentifier, scheduleType: UInt, deliveryTime: Date?
  ) async throws {
    // The message ITEM, as canceling needs; see `cancelScheduledMessage`.
    let item = try await IMChatHistory.messageItem(guid: guid.rawValue)
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).editScheduledMessage(
        item: item, scheduleType: scheduleType, deliveryTime: deliveryTime)
    }
  }

  /// NEW: no Objective-C counterpart. See `IMChat.cancelScheduledMessage(guid:)`.
  package func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    let item = try await IMChatHistory.messageItem(guid: guid.rawValue)
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).cancelScheduledMessage(item: item)
    }
  }
}
