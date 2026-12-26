//  PinnedIMCoreNames
//  Every private class and selector the helpers depend on, with the releases it is on.
//
//  A pin without a range can say only "present here" or "absent here", which is true on the
//  release it was written on and a red test on the others: a name the helper already ladders
//  around (`-[IMChat reportJunk]` arrived in 26) fails on Sonoma and Sequoia, and a removal
//  asserted as permanent (`isIncomingTypingMessage` left in 26) fails on the releases that
//  still have it. Both are a release-specific answer written as a universal one, and a
//  canary that is red on two of four supported releases diagnoses nothing.
//
//  So each pin states the releases it is expected on, in the helper's own vocabulary:
//  `.absentBefore(macOS: 26)` is a name that ARRIVED in 26, which the helper reads with
//  `absence: .expectedBefore(macOS: 26)`; `.absentFrom(macOS: 27)` is one that LEFT in 27,
//  which only a ladder may still call. `IMCoreSelectorTests` asserts presence inside the range
//  AND absence outside it on whatever macOS runs the tests, so a rung's claim is held on every
//  release rather than skipped where it does not apply. A name on every supported release
//  carries no range at all. Each range was read off the dumps in `docs/headers/`, and
//  `PinnedIMCoreRangeTests` evaluates the table for the releases this Mac does not run.
//
//  WHICH COPY A RANGE IS ABOUT. The ranges describe the copy Messages and FaceTime load,
//  because the dumps are read from a process built for the host app's platform: IMCore and
//  IMSharedUtilities under `/System/iOSSupport` (both apps are Catalyst), TelephonyUtilities
//  and IDS from `/System/Library`, as each header's `// Image:` line records. The test host is
//  a native process and loads the `/System/Library` IMCore instead, and `PRIVATE_API_SURFACE.md`
//  §0 measured that the two `IMChat` method tables differ in general. So this suite checks the
//  native copy against a range written for the Catalyst one, and that holds only where the two
//  agree. For these names they have agreed wherever both were read: every pin on 27.0.1, and
//  every pin the 14.6.1 and 15.6.1 kit runs checked, `-[IMChat wasDetectedAsSMSSpam]`
//  included (absent from native 14, present on native 15, as the 15.6.1 Catalyst dump has it).
//  The rungs added with the ranges have not been run natively below 27. A pin measured to
//  disagree is a finding to write down beside it, not a range to bend to fit the test host.

import BBPrivateAPIContract
import Foundation

@testable import BlueBubblesHelper

/// The major releases a pinned name is expected on: `arrived` up to, not including, `left`.
struct ExpectedReleases: Sendable, Hashable, CustomStringConvertible {
  /// The first release that has it; nil when the oldest supported release already does.
  let arrived: Int?
  /// The first release that no longer has it; nil when the newest still does.
  let left: Int?

  /// On every supported release.
  static let everyRelease = ExpectedReleases(arrived: nil, left: nil)

  /// On no supported release: a removed class whose return is the signal to revisit a port.
  static let noRelease = ExpectedReleases(arrived: 0, left: 0)

  /// Arrived in `macOS`: absent below it. Read by the helper with
  /// `absence: .expectedBefore(macOS:)` and the same number.
  static func absentBefore(macOS major: Int) -> ExpectedReleases {
    ExpectedReleases(arrived: major, left: nil)
  }

  /// Left in `macOS`: present below it, absent from it on. Only a ladder may call it.
  static func absentFrom(macOS major: Int) -> ExpectedReleases {
    ExpectedReleases(arrived: nil, left: major)
  }

  /// Arrived in `arrived` and left in `left`.
  static func only(from arrived: Int, until left: Int) -> ExpectedReleases {
    ExpectedReleases(arrived: arrived, left: left)
  }

  /// Whether a release with this major version is expected to have the name.
  func includes(macOS major: Int) -> Bool {
    major >= (arrived ?? .min) && major < (left ?? .max)
  }

  var description: String {
    switch (arrived, left) {
    case (nil, nil): "every release"
    case (0, 0): "no release"
    case (let from?, nil): "macOS \(from) and later"
    case (nil, let until?): "releases below macOS \(until)"
    case (let from?, let until?): "macOS \(from) up to, not including, \(until)"
    }
  }
}

/// A class, or one of its methods, that a helper calls.
struct PinnedName: Sendable, Hashable, CustomStringConvertible {
  enum Kind: Sendable, Hashable {
    /// The class itself.
    case classItself
    /// `-selector`.
    case instance(String)
    /// `+selector`.
    case classMethod(String)
  }

  let className: String
  let kind: Kind
  /// Where it is, in the copy the host app loads: what the dumps read.
  let expected: ExpectedReleases

  /// `-[IMChat reportJunk]`, `+[IMMutedChatList sharedList]`, `class IMMutedChatList`.
  var description: String {
    switch kind {
    case .classItself: "class \(className)"
    case .instance(let selector): "-[\(className) \(selector)]"
    case .classMethod(let selector): "+[\(className) \(selector)]"
    }
  }

  var selector: String? {
    switch kind {
    case .classItself: nil
    case .instance(let selector), .classMethod(let selector): selector
    }
  }
}

/// A selector in a pin list: a bare string is on every release the class is.
struct PinnedSelector: ExpressibleByStringLiteral, Sendable {
  let name: String
  let expected: ExpectedReleases?

  init(stringLiteral name: String) {
    self.init(name, nil)
  }

  init(_ name: String, _ expected: ExpectedReleases?) {
    self.name = name
    self.expected = expected
  }
}

/// The pins, by the area of the helper that calls them. Each `IMCoreSelectorTests` test checks
/// one list; `all` is what the dump check reads.
enum PinnedIMCore {

  /// The class, and each selector, with the class's range unless the selector names its own.
  static func on(
    _ className: String,
    _ classExpected: ExpectedReleases = .everyRelease,
    instance: [PinnedSelector] = [],
    classLevel: [PinnedSelector] = []
  ) -> [PinnedName] {
    [PinnedName(className: className, kind: .classItself, expected: classExpected)]
      + instance.map {
        PinnedName(
          className: className, kind: .instance($0.name), expected: $0.expected ?? classExpected)
      }
      + classLevel.map {
        PinnedName(
          className: className, kind: .classMethod($0.name),
          expected: $0.expected ?? classExpected)
      }
  }

  // MARK: - Chat controls

  /// The store, and the only path that carries `syncToPairedDevice:`; then the fallback
  /// `IMCoreMuting` uses where the list is absent. Sonoma has no `IMMutedChatList`.
  static let mute =
    on(
      "IMMutedChatList", .absentBefore(macOS: 15),
      instance: [
        "isMutedChat:",
        "unmuteDateForChat:",
        "muteIdentifiersForChat:",
        "muteChat:untilDate:syncToPairedDevice:",
        "unmuteChatWithMuteIdentifiers:syncToPairedDevice:",
      ],
      classLevel: ["sharedList"])
    // `-isMuted` and `-muteUntilDate` are IMChat's own derived reads.
    + on("IMChat", instance: ["isMuted", "muteUntilDate", "setMuteUntilDate:"])

  /// Conversation backgrounds, all macOS 26: the server gates the route on the same release
  /// (`PrivateAPICapability.chatBackgrounds`). The WRITE
  /// (`setTranscriptBackgroundAndSendToChat:transferID:`) is not pinned: nothing calls it,
  /// and it does nothing useful without a PosterBoard poster behind it;
  /// `PRIVATE_API_SURFACE.md` §1.
  static let backgrounds = on(
    "IMChat",
    instance: [
      // The download. Reaches the daemon's
      // `refetchChatBackgroundIfNeededForChatIdentifier:style:account:`.
      PinnedSelector(EvidenceSelectors.refetchChatBackground, .absentBefore(macOS: 26)),
      PinnedSelector("transcriptBackgroundGUID", .absentBefore(macOS: 26)),
      PinnedSelector("transcriptBackgroundPath", .absentBefore(macOS: 26)),
      PinnedSelector("transcriptBackgroundDetails", .absentBefore(macOS: 26)),
    ])

  /// Filtering and spam, with every rung of the junk ladders.
  static let filtering = on(
    "IMChat",
    instance: [
      // Reads. The three that arrived late are read with `absence: .expectedBefore(macOS:)`
      // and the same release.
      "isFiltered",
      PinnedSelector("cachedIsKnownSender", .absentBefore(macOS: 26)),
      PinnedSelector("inUnknownSendersFilter", .absentBefore(macOS: 26)),
      PinnedSelector("wasDetectedAsSMSSpam", .absentBefore(macOS: 15)),
      // `filterCategory` left in 27 with no replacement that reads the chat, and the helper
      // reports the category as absent there rather than as the inbox. See
      // `IMChat.filterCategory()` in the helper.
      PinnedSelector("filterCategory", .absentFrom(macOS: 27)),
      // Whether there is anything to report: the property from 15, the array everywhere.
      PinnedSelector("_messageToReportJunk", .absentBefore(macOS: 15)),
      "allMessagesToReportAsSpam",
      // Writes. `markAsSpam:` takes and returns a COUNT; see the wrapper.
      "markAsSpam:", "markAsSpam:isJunkReportedToCarrier:",
      // The report: `-reportJunk` from 26, `-reportJunkToCarrier` below it, and the carrier
      // relay on 26 alone. 27 removed the relay with no replacement on `IMChat`, and a junk
      // report there answers `reported_to_carrier: false`. See
      // `IMChat.reportJunk(toCarrier:pendingCount:)`.
      PinnedSelector("reportJunk", .absentBefore(macOS: 26)),
      PinnedSelector("reportJunkToCarrier", .absentFrom(macOS: 26)),
      PinnedSelector("reportJunkToCarrierViaRelay:", .only(from: 26, until: 27)),
      // Leaving Junk: one call from 26, two below it. See `IMChat.updateFilter`.
      "updateIsFiltered:",
      PinnedSelector("recoverFromJunkTo:", .absentBefore(macOS: 26)),
      PinnedSelector("recoverFromJunk", .absentFrom(macOS: 26)),
      PinnedSelector(EvidenceSelectors.markKnownAndSaveInContacts, .absentBefore(macOS: 26)),
    ])

  /// Destructive, and therefore never called from a test: only pinned.
  static let clearHistory = on("IMChat", instance: ["deleteAllHistory"])

  /// What the helper sends through `IMChat`.
  static let chat = on(
    "IMChat",
    instance: [
      // Sending, typing, read state: the ported core.
      "sendMessage:",
      "setLocalUserIsTyping:",
      "markAllMessagesAsRead",
      "_setDisplayName:",
      // Chat lifecycle. `deleteChatItems:` for a message, `_chat_remove:` on the registry for
      // the whole conversation: `deleteAllHistory` empties a chat and leaves it in the list,
      // which is a different operation.
      "leave",
      "canLeaveChat",
      "deleteChatItems:",
      "markChatItemAsNotifyRecipient:",
      // Whether this chat can carry a scheduled message or a poll. See `IMChat.require(_:)`.
      PinnedSelector("_supportsSendLater", .absentBefore(macOS: 15)),
      PinnedSelector("_supportsPolls", .absentBefore(macOS: 26)),
      // Group photo. Editing and retraction moved to ChatKit; see `chatKitIsUnverifiable`.
      "sendGroupPhotoUpdate:",
    ])

  static let chatRegistry = on(
    "IMChatRegistry",
    instance: [
      "existingChatWithGUID:",
      // Creating a chat from resolved handles, and removing one.
      "chatForIMHandles:",
      "_chat_remove:",
    ])

  /// Edits, retractions and plugin media all address a message by GUID and need the ITEM, so
  /// every one of those paths goes through this.
  static let history = on(
    "IMChatHistoryController",
    instance: ["loadMessageItemWithGUID:completionBlock:"],
    classLevel: ["sharedInstance"])

  /// The order these are called in is load-bearing: register, then send, because a message
  /// naming a transfer the daemon does not know about never uploads.
  static let fileTransfers = on(
    "IMFileTransferCenter",
    instance: [
      "guidForNewOutgoingTransferWithLocalURL:",
      "registerTransferWithDaemon:",
      "transferForGUID:",
    ])

  /// Availability must ASK IDS: every cached status reads 0 (unknown) until something asks,
  /// and a client sends an unknown as SMS. So the IDS ladder is pinned in full, and Focus
  /// status with both spellings of its refresh: the underscored one on Sonoma alone, the
  /// plain one from 15. The bridge tries the plain one first (`IMCoreQueries.focusStatus`).
  static let queries =
    on(
      "IDSIDQueryController",
      instance: IMCoreQueries.idsStatusSelectors.map { PinnedSelector($0, nil) },
      classLevel: ["sharedInstance"])
    + on(
      "IMHandleAvailabilityManager",
      instance: [
        "availabilityForHandle:",
        PinnedSelector("fetchUpdatedStatusForHandle:completion:", .absentBefore(macOS: 15)),
        PinnedSelector("_fetchUpdatedStatusForHandle:completion:", .absentFrom(macOS: 15)),
      ],
      classLevel: ["sharedInstance"])

  /// Nickname sharing is asked of the controller, not the chat. An earlier pass asked IMChat,
  /// found nothing, and reported the feature unavailable when it was not.
  static let nicknameOffer = on(
    "IMNicknameController",
    instance: ["shouldOfferNicknameSharingForChat:"],
    classLevel: ["sharedInstance"])

  /// The active sending alias IS the account's display name; `setActiveAlias:` never existed.
  static let alias = on("IMAccount", instance: ["setDisplayName:"])

  /// Both services' accounts: SMS and iMessage have separate handle namespaces, and resolving
  /// an SMS address through the iMessage account yields a chat that will never deliver.
  static let accounts =
    on(
      "IMAccountController",
      instance: ["activeAccounts", "accounts", "activeIMessageAccount", "activeSMSAccount"],
      classLevel: ["sharedInstance"])
    + on(
      "IMAccount",
      instance: ["strippedLogin", "login", "aliases", "vettedAliases", "displayName"])

  /// The read is identifiers, the write is chats, and the registry maps one to the other;
  /// `setPinned` needs all three. The identifier is NOT the chat GUID: pinning by GUID writes
  /// an entry macOS does not recognize and the pin silently never appears.
  static let pinning =
    on(
      "IMPinnedConversationsController",
      instance: ["pinnedConversationIdentifierSet", "setPinnedChats:withUpdateReason:"],
      classLevel: ["sharedInstance"])
    + on("IMChatRegistry", instance: ["existingChatWithPinningIdentifier:"])
    + on("IMChat", instance: ["pinningIdentifier"])

  /// `_newChatItems` on the message ITEM, not `messageParts` on the message: they are
  /// different objects, and `retractMessagePart:` wants the former.
  static let messageParts =
    on("IMMessage", instance: ["_imMessageItem"])
    + on("IMMessageItem", instance: ["_newChatItems"])

  /// The daemon will not keep a transfer that points outside its own attachment store, so the
  /// file is copied to the persistent path before registration.
  static let attachmentPreparation =
    on(
      "IMDPersistentAttachmentController",
      instance: [
        "_persistentPathForTransfer:filename:highQuality:chatGUID:storeAtExternalPath:"
      ],
      classLevel: ["sharedInstance"])
    + on("IMFileTransferCenter", instance: ["retargetTransfer:toPath:"])

  /// The typing predicates the inbound-event path reads off an `IMMessageItem`.
  ///
  /// `isIncomingTypingMessage` is on 14 and 15 and gone from 26; `isTypingMessage` is on every
  /// release, which is why `EventObservation.typingEvent` reads both and why the second rung
  /// is what makes `started-typing` fire at all on 26 and later.
  static let typing = on(
    "IMMessageItem",
    instance: [
      PinnedSelector("isIncomingTypingMessage", .absentFrom(macOS: 26)),
      "isTypingMessage", "isCancelTypingMessage", "isFromMe",
    ])

  /// The two-argument spellings are on no release, so the bridge must not rely on them
  /// alone; a macOS that brings either back is a visible change rather than a silent one.
  /// This list pinned the four-argument selector while `shareNickname` still called a
  /// two-argument one: pinning that a selector EXISTS says nothing about whether the bridge
  /// calls it, and the arity chain in `shareNickname` is the thing under test.
  static let nicknames = on(
    "IMNicknameController",
    instance: [
      "currentNicknameForHandleIDs:",
      "allowHandlesForNicknameSharing:forChat:fromHandle:forceSend:",
      "denyHandlesForNicknameSharing:",
      PinnedSelector("allowHandlesForNicknameSharing:forChat:", .noRelease),
      PinnedSelector("whitelistHandlesForNicknameSharing:forChat:", .noRelease),
    ],
    classLevel: ["sharedInstance"])

  // MARK: - Find My

  /// `IMFMFSession` is the layer `FindMyBridge` prefers, because it absorbs the FML-versus-FMF
  /// fork. `-session` is the legacy FMF rung the bridge falls back to; 27 removed it with the
  /// whole FMF half, and the bridge expects that.
  static let findMySession = on(
    "IMFMFSession",
    instance: [
      // Which backend is live, and the status a client gates its UI on.
      "fmlSession",
      PinnedSelector("session", .absentFrom(macOS: 27)),
      "imIsProvisionedForLocationSharing",
      "restrictLocationSharing",
      "disableLocationSharing",
      "activeDevice",
      // Reading friends. This one selector is what makes the version fork unnecessary: it
      // answers from whichever backend is running.
      "findMyHandlesSharingLocationWithMe",
      "findMyHandleIsSharingLocationWithMe:",
      "findMyHandleIsFollowingMyLocation:",
      "findMyLocationForFindMyHandle:",
      // Sharing this Mac's location out.
      "startSharingWithChat:withDuration:",
      "startSharingWithHandle:inChat:withDuration:",
      "stopSharingWithChat:",
      "stopSharingWithHandle:inChat:",
    ],
    classLevel: ["sharedInstance"])

  /// The wrapper types IMCore hands back. Losing `identifier` would leave every friend
  /// anonymous, which the decoder drops: an empty friends list rather than an error.
  static let findMyTypes =
    on("IMFindMyHandle", instance: ["identifier"], classLevel: ["handleWithIdentifier:"])
    + on(
      "IMFindMyLocation",
      instance: [
        "fmlLocation", PinnedSelector("fmfLocation", .absentFrom(macOS: 27)), "shortAddress",
      ])
    + on("IMFindMyDevice", instance: ["deviceName", "isThisDevice"])

  /// The modern session, reached past the wrapper for the two things it does not cover: a
  /// one-shot refresh with a completion, and a friendship invite.
  static let findMyLocate =
    on(
      "FindMyLocateSession",
      instance: [
        "startRefreshingLocationForHandles:priority:isFromGroup:reverseGeocode:completion:",
        "sendFriendshipInviteToHandle:isFromGroup:completion:",
        // The only route to people who follow OUR location and do not share back:
        // `IMFMFSession` wraps the sharing direction and not this one.
        "cachedFriendsFollowingMyLocation",
      ])
    + on("FMLFriend", instance: ["handle"])
    + on("FMLHandle", instance: ["identifier"], classLevel: ["handleWithIdentifier:"])
    + on(
      "FMLLocation",
      instance: [
        // All bare doubles, which is why `IMCoreRuntime.double` exists: through `perform` a
        // latitude would be read as a pointer.
        "latitude", "longitude", "horizontalAccuracy", "altitude", "timestamp",
        "locationTypeDescription", "coarseAddressLabel", "address",
      ])
    + on("FMLPlaceMark", instance: ["formattedAddressLines", "streetAddress"])

  // MARK: - FaceTime (TelephonyUtilities)

  /// The lifecycle the reliable design depends on: register and fetch state, then read
  /// `conversationsByGroupUUID` (NOT `activeConversations`, which is a different class and
  /// would read as empty).
  static let conversationClient = on(
    "TUConversationManagerXPCClient",
    instance: [
      "registerWithCompletionHandler:",
      "fetchInitialStateWithCompletionHandler:",
      "conversationsByGroupUUID",
      "setDelegate:",
      // Links.
      "generateLinkForConversation:completionHandler:",
      "generateLinkWithInvitedMemberHandles:linkLifetimeScope:completionHandler:",
      // Members.
      "approvePendingMember:forConversation:",
      "rejectPendingMember:forConversation:",
    ])

  /// The dial is two generations: the block gained an error in 26, and below it there is only
  /// the older spelling. See `performDial` in the FaceTime bridge.
  static let callCenter = on(
    "TUCallCenter",
    instance: [
      "callWithCallUUID:",
      "activeConversationForCall:",
      "answerOrJoinCall:",
      "disconnectCall:",
      PinnedSelector("dialWithRequest:completionWithError:", .absentBefore(macOS: 26)),
      "dialWithRequest:completion:",
      "currentCalls",
      "incomingCall",
    ],
    classLevel: ["sharedInstance"])

  /// What `FaceTimeBridge.decodeCall` and the hand-off read. The caller-ID getter is
  /// `isCallerIDBlocked`: the `callerIDBlocked` the dumps declare is the PROPERTY, and no
  /// method answers to that name.
  static let faceTimeValues =
    on(
      "TUCall",
      instance: [
        "callUUID", "callStatus", "handle", "isIncoming",
        PinnedSelector("conversationGroupUUID", .absentBefore(macOS: 26)),
        PinnedSelector("isCallerIDBlocked", .absentBefore(macOS: 26)),
      ])
    + on("TUConversation", instance: ["pendingMembers", "remoteMembers", "groupUUID"])
    + on("TUConversationLink", instance: ["URL", "groupUUID"])
    + on("TUConversationMember", instance: ["handle", "nickname"])
    + on("TUHandle", instance: ["value"], classLevel: ["handleWithDestinationID:"])
    + on("TUDialRequest", instance: ["setHandles:", "setVideo:"])

  // MARK: - Every pin
  //
  // Not here: the classes `IMCoreSelectorTests` asserts a test host cannot see (ChatKit, the
  // FMF classes, `CSDConversationManager`). That is a fact about which frameworks a process
  // loads, not about a release: `FMFSession` and `FMFSessionDataManager` are in every dump,
  // whose Find My group loads FMF explicitly (`Tools/private-api/hosts.conf`), and absent from
  // a process that does not, such as Messages.

  static let all: [PinnedName] =
    mute + backgrounds + filtering + clearHistory + chat + chatRegistry + history
    + fileTransfers + queries + nicknameOffer + alias + accounts + pinning + messageParts
    + attachmentPreparation + typing + nicknames + findMySession + findMyTypes + findMyLocate
    + conversationClient + callCenter + faceTimeValues

  /// The version ladders: for each, the rungs a helper call site tries, any one of which is
  /// enough. A release that has none is a feature that silently stops working.
  static let ladders: [(name: String, rungs: [PinnedName])] = [
    (
      "whether a chat has junk to report",
      pins(filtering, "_messageToReportJunk", "allMessagesToReportAsSpam")
    ),
    ("reporting junk", pins(filtering, "reportJunk", "reportJunkToCarrier")),
    ("recovering from junk", pins(filtering, "recoverFromJunkTo:", "recoverFromJunk")),
    (
      "refreshing Focus status",
      pins(
        queries, "fetchUpdatedStatusForHandle:completion:",
        "_fetchUpdatedStatusForHandle:completion:")
    ),
    ("typing", pins(typing, "isIncomingTypingMessage", "isTypingMessage")),
    ("the FindMy session", pins(findMySession, "fmlSession", "session")),
    ("a FindMy location", pins(findMyTypes, "fmlLocation", "fmfLocation")),
    (
      "dialing a call",
      pins(callCenter, "dialWithRequest:completionWithError:", "dialWithRequest:completion:")
    ),
  ]

  /// The pins in `list` for these selectors, in order. A name that is not pinned stops the
  /// run: a ladder naming a rung the table does not hold checks nothing.
  private static func pins(_ list: [PinnedName], _ selectors: String...) -> [PinnedName] {
    selectors.map { selector in
      guard let pin = list.first(where: { $0.selector == selector }) else {
        preconditionFailure("no pin for \(selector)")
      }
      return pin
    }
  }
}
