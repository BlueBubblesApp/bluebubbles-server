//  BBPrivateAPIContract: Replies
//  What each helper action answers with, encoded and decoded side by side.
//
//  Every `HelperRequest` names its `Reply`, and every reply type conforms to `WireCodable`
//  here or in `WireCodecs.swift`: the helper writes it with `wire` and the server reads it
//  back with `init(wire:)`, so a reply field cannot be renamed, dropped or retyped on one
//  side alone. A reply built as a dictionary on one side and read with a fallback per field
//  on the other agrees only for as long as nobody changes one without the other.
//
//  A reply that is one value still travels as an object (`{"available": true}`), so it can
//  grow a field later without becoming a different shape; each such wrapper is a small type
//  below, and the client unwraps it for the role method that returns the bare value.
//
//  The rule for absence is `WireCodec.swift`'s: required unless the comment on the field says
//  what its absence means.

import Foundation

// MARK: - Sends

/// Every send answers with the message the helper confirmed.
///
/// A reply without `identifier` is `protocolMismatch`, not a refusal: the send may well have
/// gone out, and a refusal reads as "Messages said no, try again", which is a duplicate.
extension SentMessage: WireCodable {
  package var wire: WireObject {
    [.identifier: guid.rawValue, .chatGuid: chat.rawValue, .sentAt: sentAt.wireMilliseconds]
  }

  package init(wire: WireReader) throws {
    let identifier = try wire.string(.identifier)
    guard !identifier.isEmpty else {
      throw PrivateAPIError.protocolMismatch("\(wire.context) has an empty '\(WireKey.identifier)'")
    }
    self.init(
      guid: MessageGUID(identifier), chat: ChatIdentifier(try wire.string(.chatGuid)),
      sentAt: try wire.date(.sentAt))
  }
}

extension SavedSticker: WireCodable {
  package var wire: WireObject {
    [.identifier: identifier, .externalURI: externalURI, .byteCount: byteCount]
  }

  package init(wire: WireReader) throws {
    let identifier = try wire.string(.identifier)
    guard !identifier.isEmpty else {
      throw PrivateAPIError.protocolMismatch("\(wire.context) has an empty '\(WireKey.identifier)'")
    }
    self.init(
      identifier: identifier, externalURI: try wire.string(.externalURI),
      byteCount: try wire.int(.byteCount))
  }
}

// MARK: - Chats

/// A reply without the chat is a helper that does not match this server, not Messages
/// refusing: the chat may exist by now, and a refusal would invite creating it again.
extension NewChat: WireCodable {
  package var wire: WireObject {
    [.chatGuid: chat.rawValue, .messageGuid: firstMessage?.rawValue]
  }

  package init(wire: WireReader) throws {
    let chat = try wire.string(.chatGuid)
    guard !chat.isEmpty else {
      throw PrivateAPIError.protocolMismatch("\(wire.context) has an empty '\(WireKey.chatGuid)'")
    }
    self.init(
      chat: ChatIdentifier(chat),
      // Absent for a create that sent no message.
      firstMessage: try wire.optionalString(.messageGuid).map { MessageGUID($0) })
  }
}

/// The pinned conversations, in display order: an ARRAY, because pins render in this order
/// and a client syncing them has to keep it.
package struct PinnedChats: WireCodable, Sendable, Equatable {
  package let chats: [ChatIdentifier]
  package init(_ chats: [ChatIdentifier]) { self.chats = chats }
  package var wire: WireObject { [.chats: chats.map(\.rawValue)] }
  package init(wire: WireReader) throws {
    self.init(try wire.strings(.chats).map { ChatIdentifier($0) })
  }
}

package struct HistoryCleared: WireCodable, Sendable, Equatable {
  package let deleted: Bool
  package init(deleted: Bool) { self.deleted = deleted }
  package var wire: WireObject { [.deleted: deleted] }
  package init(wire: WireReader) throws { self.init(deleted: try wire.bool(.deleted)) }
}

// MARK: - Messages

/// An absent `path` is "this message has no media", which the server answers with a 404.
package struct BalloonMediaPath: WireCodable, Sendable, Equatable {
  package let path: String?
  package init(_ path: String?) { self.path = path }
  package var wire: WireObject { [.path: path] }
  package init(wire: WireReader) throws { self.init(try wire.optionalString(.path)) }
}

package struct AttachmentPath: WireCodable, Sendable, Equatable {
  package let path: String
  package init(_ path: String) { self.path = path }
  package var wire: WireObject { [.path: path] }
  package init(wire: WireReader) throws { self.init(try wire.string(.path)) }
}

// MARK: - Presence and handles

package struct TypingStatus: WireCodable, Sendable, Equatable {
  package let typing: Bool
  package init(typing: Bool) { self.typing = typing }
  package var wire: WireObject { [.typing: typing] }
  package init(wire: WireReader) throws { self.init(typing: try wire.bool(.typing)) }
}

package struct Availability: WireCodable, Sendable, Equatable {
  package let available: Bool
  package init(available: Bool) { self.available = available }
  package var wire: WireObject { [.available: available] }
  package init(wire: WireReader) throws { self.init(available: try wire.bool(.available)) }
}

package struct FocusStatusReply: WireCodable, Sendable, Equatable {
  package let status: String
  package init(status: String) { self.status = status }
  package var wire: WireObject { [.status: status] }
  package init(wire: WireReader) throws { self.init(status: try wire.string(.status)) }
}

package struct NicknameSharingOffer: WireCodable, Sendable, Equatable {
  package let shouldOffer: Bool
  package init(shouldOffer: Bool) { self.shouldOffer = shouldOffer }
  package var wire: WireObject { [.shouldOffer: shouldOffer] }
  package init(wire: WireReader) throws { self.init(shouldOffer: try wire.bool(.shouldOffer)) }
}

// MARK: - The account

/// Each alias is its own object, under IMCore's capitalized keys. See `AccountAlias`: the app
/// indexes these by name, so a flat string here is a crash on the client.
extension AccountAlias: WireCodable {
  package var wire: WireObject {
    [.aliasName: alias, .aliasStatus: status, .aliasIsUserVisible: isUserVisible]
  }

  package init(wire: WireReader) throws {
    self.init(
      alias: try wire.string(.aliasName),
      // Both absent when `_aliasInfoForAlias:` answered nothing for the alias.
      status: try wire.optionalInt(.aliasStatus),
      isUserVisible: try wire.optionalBool(.aliasIsUserVisible))
  }
}

extension AccountInfo: WireCodable {
  package var wire: WireObject {
    [
      .appleId: appleId,
      .accountName: accountName,
      .activeAlias: activeAlias,
      .aliases: aliases.map(\.wire),
      .vettedAliases: vettedAliases.map(\.wire),
      .loginStatusMessage: loginStatusMessage,
      .smsForwardingEnabled: smsForwardingEnabled,
      .smsForwardingCapable: smsForwardingCapable,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      // Each of these three is absent when the account does not supply it: signed out, or
      // no login handle yet.
      appleId: try wire.optionalString(.appleId),
      accountName: try wire.optionalString(.accountName),
      activeAlias: try wire.optionalString(.activeAlias),
      aliases: try wire.decodeList(.aliases),
      vettedAliases: try wire.decodeList(.vettedAliases),
      // Absent when the account reports no status line.
      loginStatusMessage: try wire.optionalString(.loginStatusMessage),
      smsForwardingEnabled: try wire.bool(.smsForwardingEnabled),
      smsForwardingCapable: try wire.bool(.smsForwardingCapable))
  }
}

extension NicknameInfo: WireCodable {
  package var wire: WireObject {
    [
      .handle: handle,
      .name: name,
      .hasSharedNickname: hasSharedNickname,
      .avatarPath: avatarPath,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      // Absent for the local user's own card.
      handle: try wire.optionalString(.handle),
      // Absent when nobody has shared a name.
      name: try wire.optionalString(.name),
      hasSharedNickname: try wire.bool(.hasSharedNickname),
      // Absent when there is no shared photo.
      avatarPath: try wire.optionalString(.avatarPath))
  }
}

// MARK: - FindMy

/// An entry with an empty handle is not a friend: it can never be looked up or refreshed, so
/// the client leaves it out rather than storing it.
package struct FindMyFriends: WireCodable, Sendable, Equatable {
  package let friends: [FindMyFriend]
  package init(_ friends: [FindMyFriend]) { self.friends = friends }
  package var wire: WireObject { [.friends: friends.map(\.wire)] }
  package init(wire: WireReader) throws { self.init(try wire.decodeList(.friends)) }
}

package struct FindMyFriendReply: WireCodable, Sendable, Equatable {
  package let friend: FindMyFriend
  package init(_ friend: FindMyFriend) { self.friend = friend }
  package var wire: WireObject { [.friend: friend.wire] }
  package init(wire: WireReader) throws { self.init(try wire.decode(.friend)) }
}

// MARK: - Liveness

/// What a helper answers `heartbeat` with: the reads it met that its macOS lacks, so far.
///
/// `missingSelectors` is omitted while empty, which is every helper on a release it was
/// written against. Cumulative, so a lost reply loses nothing: the next carries the whole list.
package struct HelperHeartbeat: WireCodable, Sendable, Equatable {
  package let missingSelectors: HelperMissingSelectorReport

  package init(missingSelectors: HelperMissingSelectorReport) {
    self.missingSelectors = missingSelectors
  }

  package var wire: WireObject { [.missingSelectors: missingSelectors.wire] }

  package init(wire: WireReader) throws {
    self.init(missingSelectors: try HelperMissingSelectorReport(field: .missingSelectors, of: wire))
  }
}

// MARK: - FaceTime

/// The call `dial-facetime` placed.
///
/// The FaceTime helper refuses a call with no UUID itself, where it knows FaceTime placed
/// nothing usable, so one arriving at the server is a helper that does not match it.
package struct DialedCall: WireCodable, Sendable, Equatable {
  package let call: FaceTimeCall
  package init(_ call: FaceTimeCall) { self.call = call }
  package var wire: WireObject { [.call: call.wire] }
  package init(wire: WireReader) throws {
    let call = try wire.decode(.call, as: FaceTimeCall.self)
    guard !call.callUUID.isEmpty else {
      throw PrivateAPIError.protocolMismatch("\(wire.context) carries a call with no UUID")
    }
    self.init(call)
  }
}

package struct FaceTimeMembers: WireCodable, Sendable, Equatable {
  package let members: [FaceTimeMember]
  package init(_ members: [FaceTimeMember]) { self.members = members }
  package var wire: WireObject { [.members: members.map(\.wire)] }
  package init(wire: WireReader) throws { self.init(try wire.decodeList(.members)) }
}

/// What a call the Mac is only holding open is sending after `silence-facetime-call`.
package struct FaceTimeSilenceState: WireCodable, Sendable, Equatable {
  package let muted: Bool
  package let sendingVideo: Bool

  package init(muted: Bool, sendingVideo: Bool) {
    self.muted = muted
    self.sendingVideo = sendingVideo
  }

  package var wire: WireObject { [.muted: muted, .sendingVideo: sendingVideo] }
  package init(wire: WireReader) throws {
    self.init(muted: try wire.bool(.muted), sendingVideo: try wire.bool(.sendingVideo))
  }
}

/// A call with no UUID cannot be answered, left or linked, so the client does not list it.
package struct FaceTimeCalls: WireCodable, Sendable, Equatable {
  package let calls: [FaceTimeCall]
  package init(_ calls: [FaceTimeCall]) { self.calls = calls }
  package var wire: WireObject { [.calls: calls.map(\.wire)] }
  package init(wire: WireReader) throws { self.init(try wire.decodeList(.calls)) }
}

package struct FaceTimeCallStatusReply: WireCodable, Sendable, Equatable {
  package let status: FaceTimeCallStatus
  package init(_ status: FaceTimeCallStatus) { self.status = status }
  package var wire: WireObject { [.callStatus: status.rawValue] }
  package init(wire: WireReader) throws {
    self.init(FaceTimeCallStatus(raw: try wire.int(.callStatus)))
  }
}

package struct FaceTimeWindows: WireCodable, Sendable, Equatable {
  package let windows: [String]
  package init(_ windows: [String]) { self.windows = windows }
  package var wire: WireObject { [.windows: windows] }
  package init(wire: WireReader) throws { self.init(try wire.strings(.windows)) }
}

package struct DismissedAlerts: WireCodable, Sendable, Equatable {
  package let dismissed: Int
  package init(_ dismissed: Int) { self.dismissed = dismissed }
  package var wire: WireObject { [.dismissed: dismissed] }
  package init(wire: WireReader) throws { self.init(try wire.int(.dismissed)) }
}

/// Free-form by design: a diagnostic dump of whatever the bridge found, keyed by what it
/// found. The one reply not built from `WireKey`, so no key is required and an empty dump is
/// an empty answer.
package struct FaceTimeDebugState: WireCodable, Sendable, Equatable {
  package let fields: [String: String]
  package init(_ fields: [String: String]) { self.fields = fields }
  package var wire: WireObject { WireObject(untyped: fields) }
  package init(wire: WireReader) throws { self.init(wire.stringFields) }
}

package struct InvalidatedLinks: WireCodable, Sendable, Equatable {
  package let invalidated: [String]
  package init(_ invalidated: [String]) { self.invalidated = invalidated }
  package var wire: WireObject { [.invalidated: invalidated] }
  package init(wire: WireReader) throws { self.init(try wire.strings(.invalidated)) }
}
