//  BBPrivateAPIContract: Requests+Account
//  Requests about an address, the account, FindMy, liveness and FaceTime.
//
//  One part of `Requests.swift`, which holds the rules every request follows and the
//  shapes several share.

import Foundation

// MARK: - Handles and the account

extension MessagesHelper {
  package struct CheckIMessageAvailability: MessagesHelperRequest, AddressOnlyRequest {
    package typealias Reply = Availability
    package static let action = MessagesHelperAction.checkIMessageAvailability
    package static let budget = HelperActionBudget.query
    package let address: String
    package init(address: String) { self.address = address }
  }

  package struct CheckFaceTimeAvailability: MessagesHelperRequest, AddressOnlyRequest {
    package typealias Reply = Availability
    package static let action = MessagesHelperAction.checkFaceTimeAvailability
    package static let budget = HelperActionBudget.query
    package let address: String
    package init(address: String) { self.address = address }
  }

  package struct CheckFocusStatus: MessagesHelperRequest, AddressOnlyRequest {
    package typealias Reply = FocusStatusReply
    package static let action = MessagesHelperAction.checkFocusStatus
    package static let budget = HelperActionBudget.query
    package let address: String
    package init(address: String) { self.address = address }
  }

  package struct GetAccountInfo: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = AccountInfo
    package static let action = MessagesHelperAction.getAccountInfo
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct GetNicknameInfo: MessagesHelperRequest {
    package typealias Reply = NicknameInfo
    package static let action = MessagesHelperAction.getNicknameInfo
    package static let budget = HelperActionBudget.read
    /// Nil asks for the local user's own card.
    package let address: String?

    package init(address: String?) { self.address = address }
    // OMITTED, not null, when there is no address: that is the local user's own card.
    package var wire: WireObject { [.address: address] }
    package init(wire: WireReader) throws { self.init(address: try wire.optionalString(.address)) }
  }

  package struct ShouldOfferNicknameSharing: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NicknameSharingOffer
    package static let action = MessagesHelperAction.shouldOfferNicknameSharing
    package static let budget = HelperActionBudget.read
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct ShareNickname: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.shareNickname
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct DenyNickname: MessagesHelperRequest, ChatOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.denyNickname
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package init(_ chat: ChatIdentifier) { self.chat = chat }
  }

  package struct ModifyActiveAlias: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.modifyActiveAlias
    package static let budget = HelperActionBudget.change
    package let alias: String

    package init(_ alias: String) { self.alias = alias }
    package var wire: WireObject { [.alias: alias] }
    package init(wire: WireReader) throws { self.init(try wire.string(.alias)) }
  }

  package struct GetCloudSyncState: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = CloudSyncState
    package static let action = MessagesHelperAction.getCloudSyncState
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct StartCloudSync: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = CloudSyncState
    package static let action = MessagesHelperAction.startCloudSync
    package static let budget = HelperActionBudget.change
    package init() {}
  }

  package struct DownloadPurgedAttachment: MessagesHelperRequest {
    package typealias Reply = AttachmentPath
    package static let action = MessagesHelperAction.downloadPurgedAttachment
    package static let budget = HelperActionBudget.change
    package let guid: String

    package init(guid: String) { self.guid = guid }
    package var wire: WireObject { [.attachmentGuid: guid] }
    package init(wire: WireReader) throws { self.init(guid: try wire.string(.attachmentGuid)) }
  }
}

// MARK: - FindMy

extension MessagesHelper {
  package struct GetFindMyStatus: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = FindMyStatus
    package static let action = MessagesHelperAction.findMyStatus
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct GetFindMyFriends: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = FindMyFriends
    package static let action = MessagesHelperAction.findMyFriends
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct RefreshFindMyFriends: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = FindMyFriends
    package static let action = MessagesHelperAction.refreshFindMyFriends
    package static let budget = HelperActionBudget.query
    package init() {}
  }

  package struct RefreshFindMyLocation: MessagesHelperRequest, AddressOnlyRequest {
    package typealias Reply = FindMyFriendReply
    package static let action = MessagesHelperAction.refreshFindMyLocation
    package static let budget = HelperActionBudget.query
    package let address: String
    package init(address: String) { self.address = address }
  }

  package struct RequestFindMyLocationShare: MessagesHelperRequest, AddressOnlyRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.requestFindMyLocationShare
    package static let budget = HelperActionBudget.change
    package let address: String
    package init(address: String) { self.address = address }
  }

  package struct StopSharingFindMyLocation: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.stopSharingFindMyLocation
    package static let budget = HelperActionBudget.change
    package let chat: ChatIdentifier
    package let address: String?

    package init(_ chat: ChatIdentifier, address: String?) {
      self.chat = chat
      self.address = address
    }

    package var wire: WireObject { [.chatGuid: chat.rawValue, .address: address] }
    package init(wire: WireReader) throws {
      self.init(try wire.chat(), address: try wire.optionalString(.address))
    }
  }
}

extension FindMyShareRequest: MessagesHelperRequest {
  package typealias Reply = NoReply
  package static let action = MessagesHelperAction.startSharingFindMyLocation
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [.chatGuid: chat.rawValue, .address: address, .duration: duration.rawValue]
  }

  package init(wire: WireReader) throws {
    let requested = try wire.string(.duration)
    guard let duration = FindMyShareDuration(rawValue: requested) else {
      throw PrivateAPIError.protocolMismatch(
        "unknown share duration '\(requested)'; expected one of "
          + FindMyShareDuration.allCases.map(\.rawValue).joined(separator: ", "))
    }
    self.init(chat: try wire.chat(), address: try wire.optionalString(.address), duration: duration)
  }
}

// MARK: - Liveness

extension MessagesHelper {
  /// Liveness, not a feature: answered on the main actor and nowhere else, so a reply says
  /// the helper's main thread is turning. See `HelperLiveness`.
  package struct Heartbeat: MessagesHelperRequest, FieldlessRequest {
    package typealias Reply = HelperHeartbeat
    package static let action = MessagesHelperAction.heartbeat
    package static let budget = HelperActionBudget.read
    package init() {}
  }
}

extension FaceTimeHelper {
  /// `MessagesHelper.Heartbeat`, asked of the FaceTime helper.
  package struct Heartbeat: FaceTimeHelperRequest, FieldlessRequest {
    package typealias Reply = HelperHeartbeat
    package static let action = FaceTimeHelperAction.heartbeat
    package static let budget = HelperActionBudget.read
    package init() {}
  }
}

// MARK: - FaceTime

extension FaceTimeHelper {
  package typealias DialFaceTime = FaceTimeStartRequest

  /// `generate-link` is two contract methods: with a call it mints a link for that call, and
  /// without one a link for a new conversation, inviting `invitedAddresses`.
  package struct GenerateLink: FaceTimeHelperRequest {
    package typealias Reply = FaceTimeLink
    package static let action = FaceTimeHelperAction.generateLink
    package static let budget = HelperActionBudget.change

    package enum Target: Sendable, Equatable {
      case newConversation(invitedAddresses: [String])
      case call(uuid: String)
    }
    package let target: Target

    package init(_ target: Target) { self.target = target }

    package var wire: WireObject {
      switch target {
      case .newConversation(let invited):
        // Omitted when nobody is invited.
        [.addresses: invited.isEmpty ? nil : invited]
      case .call(let uuid):
        [.callUUID: uuid]
      }
    }

    package init(wire: WireReader) throws {
      if let callUUID = try wire.optionalString(.callUUID) {
        self.init(.call(uuid: callUUID))
      } else {
        self.init(
          .newConversation(
            invitedAddresses: wire.contains(.addresses) ? try wire.strings(.addresses) : []))
      }
    }
  }

  package struct AnswerCall: FaceTimeHelperRequest, CallOnlyRequest {
    package typealias Reply = NoReply
    package static let action = FaceTimeHelperAction.answerCall
    package static let budget = HelperActionBudget.change
    package let callUUID: String
    package init(callUUID: String) { self.callUUID = callUUID }
  }

  package struct LeaveCall: FaceTimeHelperRequest, CallOnlyRequest {
    package typealias Reply = NoReply
    package static let action = FaceTimeHelperAction.leaveCall
    package static let budget = HelperActionBudget.change
    package let callUUID: String
    package init(callUUID: String) { self.callUUID = callUUID }
  }

  package struct AdmitPendingMember: FaceTimeHelperRequest {
    package typealias Reply = NoReply
    package static let action = FaceTimeHelperAction.admitPendingMember
    package static let budget = HelperActionBudget.change
    package let conversationUUID: String
    package let handle: String

    package init(conversationUUID: String, handle: String) {
      self.conversationUUID = conversationUUID
      self.handle = handle
    }

    package var wire: WireObject { [.conversationUUID: conversationUUID, .handleUUID: handle] }
    package init(wire: WireReader) throws {
      self.init(
        conversationUUID: try wire.string(.conversationUUID), handle: try wire.string(.handleUUID))
    }
  }

  package struct Members: FaceTimeHelperRequest, ConversationOnlyRequest {
    package typealias Reply = FaceTimeMembers
    package static let action = FaceTimeHelperAction.faceTimeMembers
    package static let budget = HelperActionBudget.query
    package let conversationUUID: String
    package init(conversationUUID: String) { self.conversationUUID = conversationUUID }
  }

  package struct SilenceCall: FaceTimeHelperRequest, CallOnlyRequest {
    package typealias Reply = FaceTimeSilenceState
    package static let action = FaceTimeHelperAction.silenceFaceTimeCall
    package static let budget = HelperActionBudget.change
    package let callUUID: String
    package init(callUUID: String) { self.callUUID = callUUID }
  }

  package struct ActiveCalls: FaceTimeHelperRequest, FieldlessRequest {
    package typealias Reply = FaceTimeCalls
    package static let action = FaceTimeHelperAction.faceTimeActiveCalls
    package static let budget = HelperActionBudget.query
    package init() {}
  }

  package struct CallStatus: FaceTimeHelperRequest, CallOnlyRequest {
    package typealias Reply = FaceTimeCallStatusReply
    package static let action = FaceTimeHelperAction.faceTimeCallStatus
    package static let budget = HelperActionBudget.query
    package let callUUID: String
    package init(callUUID: String) { self.callUUID = callUUID }
  }

  package struct Windows: FaceTimeHelperRequest, FieldlessRequest {
    package typealias Reply = FaceTimeWindows
    package static let action = FaceTimeHelperAction.faceTimeWindows
    package static let budget = HelperActionBudget.read
    package init() {}
  }

  package struct DismissAlert: FaceTimeHelperRequest, FieldlessRequest {
    package typealias Reply = DismissedAlerts
    package static let action = FaceTimeHelperAction.faceTimeDismissAlert
    package static let budget = HelperActionBudget.change
    package init() {}
  }

  package struct Debug: FaceTimeHelperRequest, ConversationOnlyRequest {
    package typealias Reply = FaceTimeDebugState
    package static let action = FaceTimeHelperAction.faceTimeDebug
    package static let budget = HelperActionBudget.query
    package let conversationUUID: String
    package init(conversationUUID: String) { self.conversationUUID = conversationUUID }
  }

  package struct InvalidateLinks: FaceTimeHelperRequest {
    package typealias Reply = InvalidatedLinks
    package static let action = FaceTimeHelperAction.invalidateFaceTimeLinks
    package static let budget = HelperActionBudget.change
    /// Nil invalidates every link FaceTime holds.
    package let urls: [String]?

    package init(urls: [String]?) { self.urls = urls }
    package var wire: WireObject { [.urls: urls] }
    package init(wire: WireReader) throws {
      self.init(urls: wire.contains(.urls) ? try wire.strings(.urls) : nil)
    }
  }
}

extension FaceTimeStartRequest: FaceTimeHelperRequest {
  package typealias Reply = DialedCall
  package static let action = FaceTimeHelperAction.dialFaceTime
  package static let budget = HelperActionBudget.change

  package var wire: WireObject { [.addresses: addresses, .video: video] }

  package init(wire: WireReader) throws {
    self.init(addresses: try wire.strings(.addresses), video: try wire.bool(.video))
  }
}
