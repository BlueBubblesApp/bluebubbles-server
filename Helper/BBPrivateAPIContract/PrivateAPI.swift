//  BBPrivateAPIContract
//  The typed surface shared by the server and the code injected into Messages.app.
//
//  Modeled on the shipping Objective-C helper's action set, less what this server answers
//  without Messages (search reads chat.db).
//
//  WHY THERE ARE TWO PROCESSES
//  The Private API drives IMCore, which talks to imagent and IMDPersistenceAgent. A
//  standalone process *can* reach them (Beeper's Barcelona does) but only with AMFI
//  disabled in addition to SIP, plus a machine-wide XPC policy downgrade, and its own docs
//  say it targets "weakened systems" rather than factory-default macOS. AMFI-off disables
//  code-signing enforcement for every process on the machine.
//
//  Injecting into Messages.app costs SIP alone, because the injected code inherits
//  Messages.app's entitlements. Injection is the cheaper ask, not the only option, which is
//  why BlueBubbles and openclaw/imsg landed on it independently.
//
//  WHAT IS IN THIS FILE AND WHAT IS NOT
//  This file is the CONTRACT: the roles, the composed `PrivateAPI` they make up, and the
//  error every one of them throws. The payload types they pass are beside it, one file per
//  topic, the same way `FaceTime`, `FindMy`, `WireKey` and `HelperAction` already were:
//  `Identifiers`, `Messages`, `TextFormatting`, `Polls`, `Account`, `ChatState` and
//  `Events`. Nothing moved between targets, so a consumer's imports are unchanged.
//
//  Both sides import this module, so the contract cannot drift.
//  See `docs/agents/private-api.md`.

import Foundation

// MARK: - The contract
//
// Every method is typed: no `[String: Any]` payloads anywhere.
//
// Helper/BlueBubblesHelper implements the Messages half against IMCore and
// Helper/BlueBubblesFaceTimeHelper the FaceTime half against TelephonyUtilities.
//
// SPLIT INTO ROLES, and the reason is testing rather than tidiness. One protocol of
// seventy-odd members with no default implementations makes a conformance an all-or-nothing
// obligation, so the only cheap double is one that throws from every member, and nothing
// can then drive a Private API operation to a result.
//
// A role is small enough to fake. `PollControl` is three methods; a stub that returns a
// `SentMessage` is six lines, and `PollInterface` can be tested against it. The composed
// `PrivateAPI` below still refines every role, so `PrivateAPIClient` and every existential
// that holds one are unchanged; a consumer narrows to the roles it uses when there is a
// reason to, and an `any PrivateAPI` still satisfies them all.
//
// The roles are drawn from what CONSUMERS call, not from what reads tidily. `deleteMessage`
// sits in `MessageMutation` even though `ChatInterface` is what calls it, because the
// alternative is a role nobody can fake without also faking chat administration.

/// Whether the helper is reachable, and what it is telling us.
///
/// Its own role because it is the one thing nearly every consumer needs alongside whatever
/// else it does, and the one thing a double must always answer. Deliberately NOT inherited
/// by the roles below: a stub for `PollControl` should not have to invent a connection
/// state, and a consumer that needs both says so by composing them.
package protocol PrivateAPIConnection: Sendable {
  /// Whether the helper injected into `host` (`HelperHost.messages` or
  /// `HelperHost.faceTime`) is registered and may be used.
  ///
  /// Per helper, never one flag for both. The two helpers run in different apps on
  /// different sockets and come and go separately; a single answer that was true for
  /// either one opened every Messages route and picked the Private API for a send while
  /// only FaceTime's helper was there, and the send then failed rather than falling back to
  /// AppleScript. Ask about the helper the feature runs in.
  func isConnected(to host: HelperHost) async -> Bool

  /// What the helper injected into `host` found when it checked each `HelperCapability` in
  /// its own process, or nil when it has not registered or reported nothing. A gate reads
  /// this before the catalog's version table; see `PrivateAPICapability.isAvailable`.
  func reportedCapabilities(of host: HelperHost) async -> HelperCapabilityReport?
}

extension PrivateAPIConnection {
  /// Nothing reported, which every gate reads as "use the version table": the answer for a
  /// double that does not model a helper's report.
  package func reportedCapabilities(of host: HelperHost) async -> HelperCapabilityReport? { nil }
}

// MARK: - Messages

/// Putting something new into a conversation.
package protocol MessageSending: Sendable {
  func sendMessage(_ request: SendMessageRequest) async throws -> SentMessage
  func sendMultipart(_ request: SendMultipartRequest) async throws -> SentMessage
  func sendAttachment(_ request: SendAttachmentRequest) async throws -> SentMessage
  /// Sends an iMessage-app balloon built by the caller, and answers with its message.
  func sendAppMessage(_ request: SendAppMessageRequest) async throws -> SentMessage
  /// Returns the reaction's OWN message, not the message it reacts to.
  ///
  /// A tapback is an ordinary message with an association, so Messages assigns it a GUID,
  /// and the v1 route answers with the serialized row behind that GUID, which is why the
  /// identifier has to come back across the wire. This returned nothing until then.
  func react(_ request: ReactionRequest) async throws -> SentMessage
  /// Places a sticker on a message part and returns the sticker's OWN message, exactly as
  /// `react` does: a sticker is an association with a file behind it.
  func sendSticker(_ request: SendStickerRequest) async throws -> SentMessage
}

/// Changing or withdrawing a message that has already been delivered.
///
/// Separate from `MessageSending` because the failure modes are different in a way callers
/// care about: a send that fails has produced nothing, while an edit that fails may have
/// changed what the recipient sees. `ChatInterface` composes this for `deleteMessage` alone.
package protocol MessageMutation: Sendable {
  /// Replaces one part's text. `formatting` is the WHOLE formatting of the new text: an edit
  /// replaces the attributed text, so a style the earlier version had and this does not name
  /// is gone.
  func editMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange], backwardCompatibilityText: String) async throws
  func unsendMessage(_ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int) async throws
  func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws
  /// Rings a silenced message through. Needs the CHAT, like every other write.
  ///
  /// It took only the message GUID and could never work: `chat(owning:)` recovers the
  /// conversation from the item, and an `IMMessageItem` fetched by GUID reports
  /// `chatIdentifier = nil`, the same fact `requireConversation` is written around two
  /// functions below. Every call answered "could not find the conversation this message
  /// belongs to". The reference has always sent `{chatGuid, messageGuid}`.
  func notifyAnyways(_ guid: MessageGUID, in chat: ChatIdentifier) async throws
}

/// Reading something about a message that only IMCore knows.
///
/// It reaches into Messages for something chat.db does not hold, which is what separates it
/// from the repository's own reads. Searching is not here: the server answers search from
/// chat.db, and a Private API search is turned down in `docs/agents/rejected.md`.
package protocol MessageQuerying: Sendable {
  /// Path to the rendered preview for a Digital Touch or handwritten message, or nil when
  /// the message is one and its plugin produced nothing.
  ///
  /// Nil rather than a refusal because the two mean different things to a client: the
  /// reference answers "no media" with a 404 `No embedded media found!`, and a Messages
  /// failure with a 500. A thrown error crosses the socket as prose, so a typed answer is
  /// the only way the server can tell them apart.
  func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String?
}

/// Messages queued with `SendMessageRequest.scheduledFor`, before they are sent.
///
/// Its own role rather than part of `MessageMutation`: nothing has been delivered, so none
/// of these produce an edit history and the recipient never sees an earlier state.
package protocol ScheduledMessaging: Sendable {
  /// Cancels a message scheduled with `SendMessageRequest.scheduledFor`, before it is sent.
  func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws
  /// Moves a scheduled message to a new delivery time.
  func rescheduleMessage(_ guid: MessageGUID, in chat: ChatIdentifier, to date: Date) async throws
  /// Rewrites one part of a scheduled message, before it is sent. Not an edit in the
  /// iMessage sense: nothing has been delivered, so there is no edit history and the
  /// recipient never sees the earlier text. `formatting` is the whole formatting of the new
  /// text, as it is for `editMessage`.
  func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws
  /// Delivers a scheduled message now, leaving the schedule behind.
  func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws
}

/// Polls. macOS 26 and later.
package protocol PollControl: Sendable {
  /// Sends a new poll and answers with its message. macOS 26 and later.
  func createPoll(_ request: PollCreateRequest) async throws -> SentMessage
  /// Casts (or replaces) the local user's vote, and answers with the vote's own message.
  func votePoll(_ request: PollVoteRequest) async throws -> SentMessage
  /// Re-sends a poll in a new state (a choice added) and answers with the update's message.
  func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage
}

/// This Mac's sticker store.
package protocol StickerLibrary: Sendable {
  /// Adds a sticker to this Mac's sticker store so it appears in the picker.
  ///
  /// Not a send: nothing reaches a conversation. It exists so a client can put a sticker
  /// on the Mac once and then send it by identifier, rather than uploading the same bytes
  /// on every send.
  func saveSticker(_ request: SaveStickerRequest) async throws -> SavedSticker

  /// Removes rows from this Mac's sticker store, by the store's own identifiers.
  ///
  /// A row on the saved shelf is mirrored through iCloud, so removing it removes the sticker
  /// from every device on the account. Done by `stickersd`, which refuses any process without
  /// the private stickers entitlement: Messages has it and this server does not, which is
  /// why this is a helper call. An identifier the store does not hold is not an error.
  func removeStickers(identifiers: [String]) async throws
}

// MARK: - Chats

/// Creating conversations and changing who and what is in them.
package protocol ChatAdministration: Sendable {
  func createChat(addresses: [String], service: String, message: String?) async throws
    -> NewChat
  func deleteChat(_ chat: ChatIdentifier) async throws
  func leaveChat(_ chat: ChatIdentifier) async throws
  func setDisplayName(chat: ChatIdentifier, to name: String) async throws
  func updateGroupPhoto(chat: ChatIdentifier, imagePath: String) async throws
  func addParticipant(_ address: String, to chat: ChatIdentifier) async throws
  func removeParticipant(_ address: String, from chat: ChatIdentifier) async throws
  func setPinned(chat: ChatIdentifier, pinned: Bool) async throws

  /// The pinned conversations, in display ORDER: pins render in this sequence, so a client
  /// syncing them between devices has to keep it.
  func pinnedChats() async throws -> [ChatIdentifier]

  /// Deletes every message in a conversation, leaving the conversation itself.
  ///
  /// NOT `deleteChat`, which removes the conversation through `CKConversationList`. Returns
  /// whether IMCore reported having deleted anything: a scalar return, which `BBInvoke`
  /// boxes rather than dropping.
  func clearChatHistory(_ chat: ChatIdentifier) async throws -> Bool

  /// Asks imagent to download a conversation's background asset from iCloud.
  ///
  /// A background is synced as an MMCS asset: the chat's properties name it
  /// (`trabaid`, `trabar`, `trabak`) long before the bytes are on this Mac, so a
  /// conversation can legitimately have a wallpaper the server cannot serve. This is the
  /// call that fetches it.
  ///
  /// **Fire and forget.** IMCore's own path
  /// (`-refetchLocalTranscriptBackgroundAssetIfNecessary` → the daemon's
  /// `refetchChatBackgroundIfNeededForChatIdentifier:style:account:`) returns void and takes
  /// no completion, so there is nothing to await inside Messages. Completion is observed by
  /// the file appearing in `TranscriptBackgroundCache`, which is the server's job, not the
  /// helper's.
  func refetchChatBackground(chat: ChatIdentifier) async throws
}

/// Notification suppression for one conversation.
package protocol ChatMuting: Sendable {
  /// Whether a conversation is muted, read from `IMMutedChatList`: the store Messages
  /// actually consults, not the legacy `ignoreAlertsFlag` chat property.
  func muteState(chat: ChatIdentifier) async throws -> ChatMuteState

  /// Mutes, until a date or indefinitely, and reports the resulting state so a client never
  /// has to read back to find out what it did.
  func setMute(_ request: ChatMuteRequest) async throws -> ChatMuteState

  func unmute(chat: ChatIdentifier, syncToPairedDevice: Bool) async throws -> ChatMuteState
}

/// Where a conversation sits in Messages' filtering, and the actions that move it.
package protocol ChatFiltering: Sendable {
  /// Where a conversation sits in Messages' filtering.
  func chatFilterState(chat: ChatIdentifier) async throws -> ChatFilterState

  /// What Messages' own UI would present for this conversation.
  ///
  /// Read through ChatKit's `CKConversation` rather than IMCore, because these are the
  /// questions the transcript asks and IMCore does not answer them.
  func chatPresentationState(chat: ChatIdentifier) async throws -> ChatPresentationState

  /// Accepts an unknown sender: `-markAsKnownAndSaveInContacts:completion:`, which is
  /// `updateIsFiltered:` + accepting the chat + marking it reviewed in one call.
  ///
  /// `saveInContacts` writes to the user's address book and defaults to false at every
  /// layer above this one.
  func markSenderKnown(chat: ChatIdentifier, saveInContacts: Bool) async throws -> ChatFilterState

  /// Marks a conversation as spam, optionally reporting it to the carrier.
  func markChatAsSpam(_ request: ChatSpamRequest) async throws -> ChatSpamResult

  /// Reports the conversation's messages as junk (the "Report Junk" action).
  func reportChatAsJunk(_ request: ChatSpamRequest) async throws -> ChatSpamResult

  /// Moves a conversation between filters, and back out of Junk. The value is IMCore's
  /// `isFiltered` category; `0` is the unfiltered inbox.
  func setChatFilter(chat: ChatIdentifier, category: Int) async throws -> ChatFilterState
}

/// Typing indicators and read state: the ephemeral half of a conversation.
package protocol ChatPresence: Sendable {
  func startTyping(chat: ChatIdentifier) async throws
  func stopTyping(chat: ChatIdentifier) async throws
  func checkTypingStatus(chat: ChatIdentifier) async throws -> Bool
  func markRead(chat: ChatIdentifier) async throws
  func markUnread(chat: ChatIdentifier) async throws
}

// MARK: - Handles, account and attachments

/// `data.status` on `GET /api/v1/handle/:guid/focus`.
///
/// A value clients branch on, not a description: the client's messages view shows "has
/// notifications silenced" for anything other than `"none"` (its `getFocusState`), and the
/// reference answers `"silenced"` or `"none"` from its `getFocusStatus`. The parity diff
/// compares types, so it cannot see a wrong string here; `FocusStatusTests` pins both.
package enum FocusStatus {
  /// `availability` is what `-[IMHandleAvailabilityManager availabilityForHandle:]` answers.
  /// 2 is unavailable. 0 is no status known, which is what a contact sharing no Focus status
  /// answers (measured on macOS 27.0.1), and it is not silenced.
  package static func wireValue(availability: Int) -> String {
    availability == 2 ? "silenced" : "none"
  }
}

/// What a given address can be reached on.
package protocol HandleAvailability: Sendable {
  func checkIMessageAvailability(address: String) async throws -> Bool
  func checkFaceTimeAvailability(address: String) async throws -> Bool
  func checkFocusStatus(address: String) async throws -> String
}

/// The signed-in account, and the identity it presents.
package protocol AccountAccess: Sendable {
  func accountInfo() async throws -> AccountInfo
  /// The shared contact card for `address`, or the local user's own when it is nil.
  func nicknameInfo(for address: String?) async throws -> NicknameInfo
  func shouldOfferNicknameSharing(chat: ChatIdentifier) async throws -> Bool
  func shareNickname(chat: ChatIdentifier) async throws
  /// Not Now on the Share Name and Photo banner: this account's card is not shared with the
  /// chat's participants, and Messages stops offering to share it with them.
  func denyNickname(chat: ChatIdentifier) async throws
  func modifyActiveAlias(_ alias: String) async throws
  /// Messages in iCloud, as the Sync Now button in Messages' iMessage settings sees it.
  func cloudSyncState() async throws -> CloudSyncState
  /// Asks Messages to sync with iCloud now, which is what Sync Now does, and answers the
  /// state straight after asking. Refused when Messages in iCloud is off.
  func startCloudSync() async throws -> CloudSyncState
}

/// Bytes Messages has a record of but has not kept.
package protocol AttachmentAccess: Sendable {
  func downloadPurgedAttachment(guid: String) async throws -> String
}

// MARK: - FindMy
//
// Reached through `IMFMFSession`, which is an IMCore class and therefore already in
// Messages.app's address space. The Objective-C helper's own version fork
// (`FindMyLocateSession` above macOS 13, `FMFSession` below) is NOT reproduced: IMCore
// makes that choice itself now, off an internal feature flag, and the wrapper API below
// returns the same types either way. See docs/headers/README.md.

package protocol FindMyAccess: Sendable {
  /// Whether FindMy is usable at all. Cheap, and the call a client should make before
  /// offering any FindMy UI; every other method here fails on a Mac that is not set up.
  func findMyStatus() async throws -> FindMyStatus

  /// Everyone in the relationship graph, with whatever position IMCore already holds.
  /// Reads caches only; nothing is fetched from Apple.
  func findMyFriends() async throws -> [FindMyFriend]

  /// Asks Apple for a fresh fix on every friend, then reports what came back.
  ///
  /// This is the one call that reaches Apple's service, so it is rate limited above.
  func refreshFindMyFriends() async throws -> [FindMyFriend]

  /// Asks for a fresh fix on ONE person.
  ///
  /// Much cheaper than the full refresh, and the right call when a client is showing a
  /// single conversation. Reaches Apple, so it is gated the same way.
  func refreshFindMyLocation(handle: String) async throws -> FindMyFriend

  /// Asks someone to share their location with us. Sends a FindMy friendship invite; the
  /// other party accepts or declines on their own device.
  func requestFindMyLocationShare(handle: String) async throws

  /// Starts sharing THIS MAC's location with a chat's participants.
  ///
  /// Note what is being shared: the position of the machine running this server, because
  /// that is the device IMCore is speaking for. It is not the position of whichever client
  /// asked. That is why the route in front of this ships disabled.
  func startSharingFindMyLocation(_ request: FindMyShareRequest) async throws

  /// Stops sharing with a chat, or with one participant of it.
  func stopSharingFindMyLocation(chat: ChatIdentifier, address: String?) async throws
}

// MARK: - FaceTime
//
// Reached through TelephonyUtilities (`TUCallCenter`, `TUConversationManagerXPCClient`),
// which is why these run in a helper injected into FaceTime.app rather than Messages.app,
// FaceTime.app is the process registered with the call daemons. See
// docs/headers/FACETIME.md, whose central finding is that the reliability problem is the
// XPC client lifecycle, not the selectors: the helper holds ONE long-lived, registered,
// state-synced conversation-manager client, not a throwaway per call.

package protocol FaceTimeControl: Sendable {
  /// Mints a link for a NEW conversation (Flow A). `invitedAddresses` pre-invites people
  /// onto the link; whether that rings them or is a passive invite is FaceTime's call.
  func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink

  /// Places an outgoing call so the target's device rings (Flow B), then reports the call.
  /// A link is minted separately with `generateFaceTimeLinkForCall`.
  func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall

  /// Mints a link for an EXISTING call (Flow B/C): the Mac is in the call and wants a link
  /// the client can join by.
  func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink

  /// Answers an incoming call (Flow C). The call must be ringing.
  func answerFaceTimeCall(callUUID: String) async throws

  /// Leaves/drops a call the Mac is in. Safe to call once the client has joined.
  func leaveFaceTimeCall(callUUID: String) async throws

  /// Admits a participant knocking at a conversation's waiting room.
  func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws

  /// The conversation's members, so the server can tell "the client joined" (drop cue for
  /// Flows B and C) from "still only the caller." Reads only.
  func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember]

  /// Mutes the Mac's mic and stops its camera on a call it is only holding open, and
  /// reports the resulting state. Idempotent and safe to re-assert: mute does not stick
  /// while a call is still ringing, so the hand-off watcher calls this repeatedly.
  func silenceFaceTimeCall(callUUID: String) async throws -> (muted: Bool, sendingVideo: Bool)

  /// Every call the Mac is in, including ones this server never started.
  func faceTimeActiveCalls() async throws -> [FaceTimeCall]

  /// Where a call is now; `.disconnected` when it no longer exists.
  func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus

  /// What FaceTime.app is showing on screen, for diagnosing a wedged dial.
  func faceTimeWindows() async throws -> [String]

  /// Dismisses a blocking alert in FaceTime.app by CANCELING it. Returns how many.
  func dismissFaceTimeAlert() async throws -> Int

  /// Raw TelephonyUtilities state for a conversation: a diagnostic, not a product API.
  func faceTimeDebugState(conversationUUID: String) async throws -> [String: String]

  /// Invalidates active FaceTime links. `urls` nil invalidates ALL created links; otherwise
  /// only the matching ones. Returns the URLs actually invalidated.
  func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String]
}

// MARK: - The two helpers, and the whole surface

/// Everything the helper injected into Messages does: every role but FaceTime's.
///
/// What `IMCoreBridge` conforms to, so the Messages helper carries no FaceTime member that
/// could only throw, and what its dispatch is generic over, so a test can stand a recording
/// bridge behind the real socket. FaceTime is a different helper in a different app
/// (`FaceTimeControl`), and connection state is the server's to know, not the helper's
/// (`PrivateAPIConnection`).
package protocol MessagesHelperSurface:
  MessageSending, MessageMutation, MessageQuerying, ScheduledMessaging,
  PollControl, StickerLibrary,
  ChatAdministration, ChatMuting, ChatFiltering, ChatPresence,
  HandleAvailability, AccountAccess, AttachmentAccess,
  FindMyAccess
{}

/// Everything the server can ask of either helper, as one client.
///
/// Composition only; it declares no members of its own, and that is what keeps the roles
/// above the single source of truth. `PrivateAPIClient` conforms to it; a consumer that holds
/// `any PrivateAPI` can be handed to anything expecting a role, because an existential
/// upcasts to a protocol it refines. Each helper conforms to its own half:
/// `MessagesHelperSurface` in Messages, `FaceTimeControl` in FaceTime.
package protocol PrivateAPI: PrivateAPIConnection, MessagesHelperSurface, FaceTimeControl {}

package enum PrivateAPIError: Error, Sendable, Equatable, LocalizedError {
  /// No helper to ask, so the request never left.
  case notConnected
  /// The helper went away with this request outstanding. Not `notConnected`: the request
  /// had been handed over, so Messages may have carried it out and only the answer is lost.
  case connectionLost
  /// Not `BBCore.TimedOut`, which this contract cannot link and which a route answers as
  /// 504: a helper that did not reply is a 500 `iMessage Error` naming the method.
  case timedOut(method: String)
  case rejectedByMessages(reason: String)
  /// Messages was asked to send and nothing it answered names the message, so it may well have
  /// gone. Not `rejectedByMessages`, which says nothing was sent: a caller told that sends it
  /// again.
  case unconfirmed(reason: String)
  /// The connecting peer failed code-signature validation.
  /// See `docs/agents/private-api.md` § "Peer verification: audit token, never pid".
  case untrustedPeer(pid: pid_t)
  /// The IMCore selector this method depends on is absent on the running macOS version: it
  /// will never work here, so it is not worth a retry.
  case unavailableOnThisOS(method: String, requires: String)
  /// The server could not stand up its end of the transport at all: the socket path is
  /// unusable, or Messages' container is not writable. Distinct from `notConnected`, which
  /// means the transport is fine and no helper has arrived.
  case transportUnavailable(String)
  /// The two ends do not speak the same protocol: the helper has never heard of the action,
  /// or a request lacks a field it requires. A version skew between a server and a helper
  /// from different builds, never something Messages decided, and so never worth a retry.
  case protocolMismatch(String)
  /// What the request names does not exist in Messages: no chat, message, transfer, file or
  /// handle by that identifier. The caller's to fix, so the same request gets the same answer
  /// and is never worth a retry.
  case notFound(String)
  /// The request is well formed on the wire and asks for something no Messages could do: a
  /// malformed chat GUID, a part index past the end, a mute that expires in the past. The
  /// caller's to fix, like `notFound`.
  case invalidRequest(String)

  /// A sentence, not a case name.
  ///
  /// Without this the default rendering is `rejectedByMessages(reason: "…")`, the case
  /// name and escaped quotes reach the client verbatim, which reads as a crash rather than
  /// as the clear explanation it actually contains.
  package var errorDescription: String? {
    switch self {
    case .notConnected:
      "The Private API helper is not connected."
    case .connectionLost:
      "The Private API helper disconnected before it answered."
    case .timedOut(let method):
      "\(method) timed out waiting for Messages."
    case .rejectedByMessages(let reason), .unconfirmed(let reason):
      reason
    case .untrustedPeer(let pid):
      "A process (pid \(pid)) failed code-signature validation on the helper socket."
    case .unavailableOnThisOS(let method, let requires):
      "\(method) is not available on this version of macOS: \(requires)"
    case .transportUnavailable(let reason):
      "The Private API could not start: \(reason)"
    case .protocolMismatch(let reason):
      "The Private API helper does not match this server: \(reason)"
    case .notFound(let reason), .invalidRequest(let reason):
      reason
    }
  }
}

// MARK: - On the wire

extension PrivateAPIError {

  /// What kind of failure a helper reply reports, sent as `errorCode` beside the sentence in
  /// `error`.
  ///
  /// The sentence alone made every failure one case on the server: `unavailableOnThisOS`,
  /// a timeout inside the helper and an unknown action all arrived as
  /// `rejectedByMessages`, which reads as "Messages said no, try again", and nothing above
  /// could tell a feature this macOS will never have from a refusal that may pass next time.
  package enum WireCode: String, Sendable, CaseIterable {
    case unavailableOnThisOS
    case rejected
    case unconfirmed
    case notConnected
    case timedOut
    case protocolMismatch
    case notFound
    case invalidRequest
  }

  /// The code a helper sends for this failure. The cases only the server raises (a peer
  /// that failed validation, a transport that could not start, a connection that dropped)
  /// never cross the wire, and are `rejected` if one ever does.
  package var wireCode: WireCode {
    switch self {
    case .unavailableOnThisOS: .unavailableOnThisOS
    case .rejectedByMessages, .untrustedPeer, .transportUnavailable, .connectionLost: .rejected
    case .unconfirmed: .unconfirmed
    case .notConnected: .notConnected
    case .timedOut: .timedOut
    case .protocolMismatch: .protocolMismatch
    case .notFound: .notFound
    case .invalidRequest: .invalidRequest
    }
  }

  /// The method a failure names, sent as `errorMethod` so the server can rebuild the case.
  package var wireMethod: String? {
    switch self {
    case .timedOut(let method), .unavailableOnThisOS(let method, _):
      method
    default: nil
    }
  }

  /// What a missing feature requires, sent as `errorRequires`.
  package var wireRequirement: String? {
    if case .unavailableOnThisOS(_, let requires) = self { return requires }
    return nil
  }

  /// The case a helper threw, rebuilt from a reply.
  ///
  /// `reason` is the sentence in `error`. Every helper at `HelperProtocol.version` sends a
  /// code with every failure, and the server registers no other, so a reply with no code,
  /// or one this side does not know, is a helper that does not match this server:
  /// `protocolMismatch`, never a refusal by Messages that invites a retry.
  package init(wireCode: String?, reason: String, method: String?, requires: String?) {
    guard let wireCode else {
      self = .protocolMismatch("a failure arrived with no errorCode: \(reason)")
      return
    }
    switch WireCode(rawValue: wireCode) {
    case .unavailableOnThisOS?:
      self = .unavailableOnThisOS(method: method ?? reason, requires: requires ?? "")
    case .notConnected?: self = .notConnected
    case .timedOut?: self = .timedOut(method: method ?? reason)
    case .protocolMismatch?: self = .protocolMismatch(reason)
    case .rejected?: self = .rejectedByMessages(reason: reason)
    case .unconfirmed?: self = .unconfirmed(reason: reason)
    case .notFound?: self = .notFound(reason)
    case .invalidRequest?: self = .invalidRequest(reason)
    case nil: self = .protocolMismatch("a failure arrived with an unknown errorCode: \(reason)")
    }
  }

  /// Whether this failure could pass if the same request were made again. False for a
  /// selector this macOS does not have, a version skew, or a request the caller has to
  /// change: asking again gets the same answer.
  package var isTransient: Bool {
    switch self {
    case .unavailableOnThisOS, .protocolMismatch, .untrustedPeer, .notFound, .invalidRequest:
      false
    case .notConnected, .connectionLost, .timedOut, .rejectedByMessages, .unconfirmed,
      .transportUnavailable:
      true
    }
  }

  /// Whether Messages may have carried the request out although no answer says so.
  /// Trying again after one of these can do the thing twice.
  package var leavesOutcomeUnknown: Bool {
    switch self {
    case .timedOut, .connectionLost, .unconfirmed: true
    default: false
    }
  }

  /// Whether the request itself is what failed (`notFound`, `invalidRequest`), rather than
  /// Messages, this macOS or the connection.
  package var isCallerError: Bool {
    switch self {
    case .notFound, .invalidRequest: true
    default: false
    }
  }
}
