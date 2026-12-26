//  HelperAction
//  The command vocabulary the server and the injected helpers share.
//
//  Spelled as string literals on each side independently, a typo on either side compiles and
//  surfaces as a runtime rejection from Messages, and adding a command means remembering to
//  edit a file in a different target with no compiler to remind you.
//
//  These enums are the connection. Each action is one `HelperRequest` type naming its case
//  (`Requests.swift`), each helper switches over its own enum exhaustively to find the
//  request type and the call, and a new command therefore does not compile until its helper
//  handles it. `HelperVocabularyTests` asserts the two halves stay disjoint and fully
//  dispatched.
//
//  TWO ENUMS, NOT ONE, because there are two helpers in two processes with two sockets, and
//  their vocabularies do not overlap. One enum would force each dispatch to write `default:
//  unsupported` over the other's cases, which is precisely the hole this closes. The split
//  also lets the transport route a FaceTime request to the FaceTime helper from its type
//  alone, instead of every call site remembering to name the helper.
//
//  The raw values ARE the wire format: renaming a case is free, and changing a raw value
//  changes the protocol, which is a `HelperProtocol.version` bump.

import Foundation

/// A command the Messages helper understands.
package enum MessagesHelperAction: String, Sendable, CaseIterable, CustomStringConvertible {
  case addParticipant = "add-participant"
  case balloonBundleMediaPath = "balloon-bundle-media-path"
  case checkFaceTimeAvailability = "check-facetime-availability"
  case cancelScheduledMessage = "cancel-scheduled-message"
  case checkFocusStatus = "check-focus-status"
  case checkIMessageAvailability = "check-imessage-availability"
  case checkTypingStatus = "check-typing-status"
  case clearChatHistory = "clear-chat-history"
  case createChat = "create-chat"
  case createPoll = "create-poll"
  case deleteChat = "delete-chat"
  case deleteMessage = "delete-message"
  case denyNickname = "deny-nickname"
  case downloadPurgedAttachment = "download-purged-attachment"
  case editMessage = "edit-message"
  case editScheduledMessage = "edit-scheduled-message"
  case findMyFriends = "findmy-friends"
  case findMyStatus = "findmy-status"
  case getAccountInfo = "get-account-info"
  case getChatFilter = "get-chat-filter"
  /// What the Messages UI would present for a chat, read from ChatKit rather than IMCore.
  case getChatPresentation = "get-chat-presentation"
  case getChatMute = "get-chat-mute"
  /// Messages in iCloud: on or off, running or idle, and when it last ran.
  case getCloudSyncState = "get-cloud-sync-state"
  case getNicknameInfo = "get-nickname-info"
  case getPinnedChats = "get-pinned-chats"
  case leaveChat = "leave-chat"
  case markChatRead = "mark-chat-read"
  case markChatSpam = "mark-chat-spam"
  case markChatUnread = "mark-chat-unread"
  case markSenderKnown = "mark-sender-known"
  case modifyActiveAlias = "modify-active-alias"
  case notifyAnyways = "notify-anyways"
  case refetchChatBackground = "refetch-chat-background"
  case refreshFindMyFriends = "refresh-findmy-friends"
  case refreshFindMyLocation = "refresh-findmy-location"
  case removeParticipant = "remove-participant"
  case rescheduleMessage = "reschedule-message"
  case reportChatJunk = "report-chat-junk"
  case requestFindMyLocationShare = "request-findmy-location-share"
  case sendAppMessage = "send-app-message"
  case sendAttachment = "send-attachment"
  case sendMessage = "send-message"
  case sendMultipart = "send-multipart"
  case sendReaction = "send-reaction"
  case sendScheduledNow = "send-scheduled-now"
  case sendSticker = "send-sticker"
  case saveSticker = "save-sticker"
  case removeStickers = "remove-stickers"
  case setChatFilter = "set-chat-filter"
  case setChatMute = "set-chat-mute"
  case setDisplayName = "set-display-name"
  case shareNickname = "share-nickname"
  case shouldOfferNicknameSharing = "should-offer-nickname-sharing"
  /// What the Sync Now button in Messages' iMessage settings does.
  case startCloudSync = "start-cloud-sync"
  case startSharingFindMyLocation = "start-sharing-findmy-location"
  case startTyping = "start-typing"
  case stopSharingFindMyLocation = "stop-sharing-findmy-location"
  case stopTyping = "stop-typing"
  case unmuteChat = "unmute-chat"
  case unsendMessage = "unsend-message"
  case updateChatPinned = "update-chat-pinned"
  case updateGroupPhoto = "update-group-photo"
  case updatePoll = "update-poll"
  case votePoll = "vote-poll"
  /// Liveness, not a feature: answered on the main actor and nowhere else, so a reply says
  /// the helper's main thread is turning. See `HelperLiveness`.
  case heartbeat

  package var description: String { rawValue }
}

/// A command the FaceTime helper understands.
package enum FaceTimeHelperAction: String, Sendable, CaseIterable, CustomStringConvertible {
  case admitPendingMember = "admit-pending-member"
  case answerCall = "answer-call"
  case dialFaceTime = "dial-facetime"
  case faceTimeActiveCalls = "facetime-active-calls"
  case faceTimeCallStatus = "facetime-call-status"
  case faceTimeDebug = "facetime-debug"
  case faceTimeDismissAlert = "facetime-dismiss-alert"
  case faceTimeMembers = "facetime-members"
  case faceTimeWindows = "facetime-windows"
  case generateLink = "generate-link"
  case invalidateFaceTimeLinks = "invalidate-facetime-links"
  case leaveCall = "leave-call"
  case silenceFaceTimeCall = "silence-facetime-call"
  /// Liveness; see `MessagesHelperAction.heartbeat`.
  case heartbeat

  package var description: String { rawValue }
}

// MARK: - Budgets

/// How long the server waits for a helper to answer one action.
///
/// Declared per action, as `HelperRequest.budget`, because one deadline for everything was wrong
/// in both directions: a cheap read that a wedged helper cannot answer held its caller for the
/// full two minutes a send may genuinely need, and a polled read (the FaceTime hand-off asks
/// for call status every few seconds) held each poll for as long. A server-side timeout sends
/// nothing to the helper, so it cannot cancel work already started: the budget only decides
/// how long a caller waits to be told.
///
/// Three tiers, chosen by what the HELPER does, which is what a budget has to outlast.
package enum HelperActionBudget: Sendable, CaseIterable {
  /// Answered from state the helper already holds, with no completion to wait for.
  case read
  /// A read that waits on Apple's daemons inside the helper: an IDS lookup, a refresh, a
  /// message load, FaceTime's client registration. Each of those waits is bounded at twenty
  /// seconds in the helper and a path makes at most a few, so the helper's own timeout
  /// answer arrives inside this budget rather than being cut off by it.
  case query
  /// Anything that changes Messages' or FaceTime's state. Long, because the helper cannot be
  /// told to stop, so a short deadline turns "done" into "failed" for a send that is still
  /// in flight, and a caller that retries it sends it twice. A send with a large attachment
  /// genuinely can take this long.
  case change

  package var duration: Duration {
    switch self {
    case .read: .seconds(15)
    case .query: .seconds(60)
    case .change: .seconds(120)
    }
  }
}
