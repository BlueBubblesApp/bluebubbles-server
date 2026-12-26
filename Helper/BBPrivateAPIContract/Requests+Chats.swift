//  BBPrivateAPIContract: Requests+Chats
//  Requests about one message or one chat: edits, schedules, membership, muting, filters.
//
//  One part of `Requests.swift`, which holds the rules every request follows and the
//  shapes several share.

import Foundation

// MARK: - Scheduling and messages

extension MessagesHelper {
  package struct EditScheduledMessage: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.editScheduledMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package let partIndex: Int
    package let newText: String
    package let formatting: [FormattedRange]

    package init(
      _ message: MessageGUID, chat: ChatIdentifier, partIndex: Int, newText: String,
      formatting: [FormattedRange]
    ) {
      self.message = message
      self.chat = chat
      self.partIndex = partIndex
      self.newText = newText
      self.formatting = formatting
    }

    package var wire: WireObject {
      [
        .chatGuid: chat.rawValue, .messageGuid: message.rawValue, .partIndex: partIndex,
        .editedMessage: newText, .textFormatting: formatting.wireList,
      ]
    }

    package init(wire: WireReader) throws {
      self.init(
        try wire.message(), chat: try wire.chat(), partIndex: try wire.int(.partIndex),
        newText: try wire.string(.editedMessage), formatting: try wire.formatting())
    }
  }

  package struct RescheduleMessage: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.rescheduleMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package let date: Date

    package init(_ message: MessageGUID, chat: ChatIdentifier, to date: Date) {
      self.message = message
      self.chat = chat
      self.date = date
    }

    package var wire: WireObject {
      [
        .chatGuid: chat.rawValue, .messageGuid: message.rawValue,
        .scheduledFor: date.wireMilliseconds,
      ]
    }

    package init(wire: WireReader) throws {
      self.init(try wire.message(), chat: try wire.chat(), to: try wire.date(.scheduledFor))
    }
  }

  package struct SendScheduledNow: MessagesHelperRequest, MessageInChatRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.sendScheduledNow
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package init(_ message: MessageGUID, chat: ChatIdentifier) {
      self.message = message
      self.chat = chat
    }
  }

  package struct CancelScheduledMessage: MessagesHelperRequest, MessageInChatRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.cancelScheduledMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package init(_ message: MessageGUID, chat: ChatIdentifier) {
      self.message = message
      self.chat = chat
    }
  }

  package struct EditMessage: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.editMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package let partIndex: Int
    package let newText: String
    package let formatting: [FormattedRange]
    package let backwardCompatibilityText: String

    package init(
      _ message: MessageGUID, chat: ChatIdentifier, partIndex: Int, newText: String,
      formatting: [FormattedRange], backwardCompatibilityText: String
    ) {
      self.message = message
      self.chat = chat
      self.partIndex = partIndex
      self.newText = newText
      self.formatting = formatting
      self.backwardCompatibilityText = backwardCompatibilityText
    }

    package var wire: WireObject {
      [
        .chatGuid: chat.rawValue,
        .messageGuid: message.rawValue,
        .editedMessage: newText,
        .textFormatting: formatting.wireList,
        .backwardsCompatibilityMessage: backwardCompatibilityText,
        .partIndex: partIndex,
      ]
    }

    package init(wire: WireReader) throws {
      self.init(
        try wire.message(), chat: try wire.chat(), partIndex: try wire.int(.partIndex),
        newText: try wire.string(.editedMessage), formatting: try wire.formatting(),
        backwardCompatibilityText: try wire.string(.backwardsCompatibilityMessage))
    }
  }

  package struct UnsendMessage: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.unsendMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package let partIndex: Int

    package init(_ message: MessageGUID, chat: ChatIdentifier, partIndex: Int) {
      self.message = message
      self.chat = chat
      self.partIndex = partIndex
    }

    package var wire: WireObject {
      [.chatGuid: chat.rawValue, .messageGuid: message.rawValue, .partIndex: partIndex]
    }

    package init(wire: WireReader) throws {
      self.init(try wire.message(), chat: try wire.chat(), partIndex: try wire.int(.partIndex))
    }
  }

  package struct DeleteMessage: MessagesHelperRequest, MessageInChatRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.deleteMessage
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package init(_ message: MessageGUID, chat: ChatIdentifier) {
      self.message = message
      self.chat = chat
    }
  }

  package struct NotifyAnyways: MessagesHelperRequest, MessageInChatRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.notifyAnyways
    package static let budget = HelperActionBudget.change
    package let message: MessageGUID
    package let chat: ChatIdentifier
    package init(_ message: MessageGUID, chat: ChatIdentifier) {
      self.message = message
      self.chat = chat
    }
  }

  package struct BalloonBundleMediaPath: MessagesHelperRequest {
    package typealias Reply = BalloonMediaPath
    package static let action = MessagesHelperAction.balloonBundleMediaPath
    package static let budget = HelperActionBudget.query
    package let message: MessageGUID

    package init(_ message: MessageGUID) { self.message = message }
    package var wire: WireObject { [.messageGuid: message.rawValue] }
    package init(wire: WireReader) throws { self.init(try wire.message()) }
  }
}

// MARK: - Chats

extension MessagesHelper {
  package struct CreateChat: MessagesHelperRequest {
    package typealias Reply = NewChat
    package static let action = MessagesHelperAction.createChat
    package static let budget = HelperActionBudget.change
    package let addresses: [String]
    package let service: String
    package let message: String?

    package init(addresses: [String], service: String, message: String?) {
      self.addresses = addresses
      self.service = service
      self.message = message
    }

    package var wire: WireObject { [.addresses: addresses, .service: service, .message: message] }

    package init(wire: WireReader) throws {
      self.init(
        addresses: try wire.strings(.addresses), service: try wire.string(.service),
        message: try wire.optionalString(.message))
    }
  }

  package struct DeleteChat: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.deleteChat
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct LeaveChat: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.leaveChat
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct SetDisplayName: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.setDisplayName
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let name: String

    package init(_ chat: ChatIdentifier, name: String) {
      self.chat = chat
      self.name = name
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .newName: name] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), name: try wire.string(.newName))
    }
  }

  package struct UpdateGroupPhoto: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.updateGroupPhoto
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let imagePath: String

    package init(_ chat: ChatIdentifier, imagePath: String) {
      self.chat = chat
      self.imagePath = imagePath
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .filePath: imagePath] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), imagePath: try wire.string(.filePath))
    }
  }

  package struct AddParticipant: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.addParticipant
    package static let budget = HelperActionBudget.change
    package let address: String
    package let chat: ChatIdentifier

    package init(_ address: String, chat: ChatIdentifier) {
      self.address = address
      self.chat = chat
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .address: address] }
    package init(wire: WireReader) throws {
      self.init(try wire.string(.address), chat: try wire.chat())
    }
  }

  package struct RemoveParticipant: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.removeParticipant
    package static let budget = HelperActionBudget.change
    package let address: String
    package let chat: ChatIdentifier

    package init(_ address: String, chat: ChatIdentifier) {
      self.address = address
      self.chat = chat
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .address: address] }
    package init(wire: WireReader) throws {
      self.init(try wire.string(.address), chat: try wire.chat())
    }
  }

  package struct UpdateChatPinned: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.updateChatPinned
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let pinned: Bool

    package init(_ chat: ChatIdentifier, pinned: Bool) {
      self.chat = chat
      self.pinned = pinned
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .pinned: pinned] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), pinned: try wire.bool(.pinned))
    }
  }

  package struct GetPinnedChats: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = PinnedChats
    package static let action = MessagesHelperAction.getPinnedChats
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct RefetchChatBackground: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.refetchChatBackground
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }
}

// MARK: - Muting

extension MessagesHelper {
  package struct GetChatMute: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = ChatMuteState
    package static let action = MessagesHelperAction.getChatMute
    package static let budget = HelperActionBudget.read
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct UnmuteChat: MessagesHelperRequest {
    package typealias Reply = ChatMuteState
    package static let action = MessagesHelperAction.unmuteChat
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let syncToPairedDevice: Bool

    package init(_ chat: ChatIdentifier, syncToPairedDevice: Bool) {
      self.chat = chat
      self.syncToPairedDevice = syncToPairedDevice
    }

    package var wire: WireObject {
      [.chatGuid: chat.rawValue, .syncToPairedDevice: syncToPairedDevice]
    }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), syncToPairedDevice: try wire.bool(.syncToPairedDevice))
    }
  }
}

extension ChatMuteRequest: MessagesHelperRequest {
  package typealias Reply = ChatMuteState
  package static let action = MessagesHelperAction.setChatMute
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      // OMITTED for an indefinite mute: the absence is the contract.
      .mutedUntil: until?.wireMilliseconds,
      .syncToPairedDevice: syncToPairedDevice,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      // Absent is an indefinite mute.
      until: try wire.optionalDate(.mutedUntil),
      syncToPairedDevice: try wire.bool(.syncToPairedDevice))
  }
}

// MARK: - Filtering

extension MessagesHelper {
  package struct ClearChatHistory: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = HistoryCleared
    package static let action = MessagesHelperAction.clearChatHistory
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct GetChatFilter: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = ChatFilterState
    package static let action = MessagesHelperAction.getChatFilter
    package static let budget = HelperActionBudget.read
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct GetChatPresentation: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = ChatPresentationState
    package static let action = MessagesHelperAction.getChatPresentation
    package static let budget = HelperActionBudget.read
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct MarkSenderKnown: MessagesHelperRequest {
    package typealias Reply = ChatFilterState
    package static let action = MessagesHelperAction.markSenderKnown
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let saveInContacts: Bool

    package init(_ chat: ChatIdentifier, saveInContacts: Bool) {
      self.chat = chat
      self.saveInContacts = saveInContacts
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .saveInContacts: saveInContacts] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), saveInContacts: try wire.bool(.saveInContacts))
    }
  }

  package struct MarkChatSpam: MessagesHelperRequest, SpamReportRequest {
    package typealias Reply = ChatSpamResult
    package static let action = MessagesHelperAction.markChatSpam
    package static let budget = HelperActionBudget.change
    package let request: ChatSpamRequest
    package init(_ request: ChatSpamRequest) { self.request = request }
  }

  package struct ReportChatJunk: MessagesHelperRequest, SpamReportRequest {
    package typealias Reply = ChatSpamResult
    package static let action = MessagesHelperAction.reportChatJunk
    package static let budget = HelperActionBudget.change
    package let request: ChatSpamRequest
    package init(_ request: ChatSpamRequest) { self.request = request }
  }

  package struct SetChatFilter: MessagesHelperRequest {
    package typealias Reply = ChatFilterState
    package static let action = MessagesHelperAction.setChatFilter
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let category: Int

    package init(_ chat: ChatIdentifier, category: Int) {
      self.chat = chat
      self.category = category
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .category: category] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), category: try wire.int(.category))
    }
  }
}

// MARK: - Presence

extension MessagesHelper {
  package struct StartTyping: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.startTyping
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct StopTyping: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.stopTyping
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct CheckTypingStatus: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = TypingStatus
    package static let action = MessagesHelperAction.checkTypingStatus
    package static let budget = HelperActionBudget.read
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct MarkChatRead: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.markChatRead
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct MarkChatUnread: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.markChatUnread
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }
}
