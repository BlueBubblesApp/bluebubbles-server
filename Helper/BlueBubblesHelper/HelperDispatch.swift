//  HelperDispatch
//  Wire request -> a call on the Messages helper's bridge -> wire reply.
//
//  The mirror image of `PrivateAPIClient` on the server: that one sends a request value and
//  decodes its reply; this one decodes the request, makes the call, and encodes what the
//  call returned. Neither side spells a field: each action is one `HelperRequest` type in the
//  contract (`Requests.swift`) carrying its fields' encoding and decoding and its reply type,
//  whose codec is the contract's too (`Replies.swift`).
//
//  `route(for:on:)` is an exhaustive switch over `MessagesHelperAction`, one line per action,
//  so an action added to the contract does not compile until it has one. Each line names the
//  request type and makes the bridge call, nothing else: the request is decoded and the
//  reply encoded by `HelperRoute`, so a line cannot read a field or build a reply of its own.
//
//  GENERIC OVER THE BRIDGE, so a test can stand a recording bridge behind the real socket
//  and check that what arrived is what the server sent, and that what the server got back is
//  what the bridge returned (`HelperRequestRoundTripTests`). The helper passes
//  `IMCoreBridge.shared`.
//
//  An UNKNOWN action is a protocol mismatch and says so: a server and a helper from
//  different builds, never a missing feature.
//
//  See `docs/agents/private-api.md`.

import BBPrivateAPIContract
import Foundation
import HelperShared

enum HelperDispatch {

  /// Runs one request against `bridge` and returns its reply payload.
  ///
  /// `@MainActor`, because everything it calls talks to IMCore and IMCore traps off the
  /// main thread. Stating it here means the hop happens ONCE per request, at the boundary,
  /// rather than being re-derived inside every call, and `await` suspends the caller's
  /// task rather than blocking its thread. It is also why `heartbeat` is answered here:
  /// a reply proves the main thread is turning, which is the one thing a wedged helper
  /// cannot fake.
  ///
  /// A selector or class this macOS lacks is reported as `unavailableOnThisOS`, naming the
  /// action. Most bridge methods already translate through `IMCoreBridge.translating`; this
  /// catches the ones that read IMCore outside it (an `async` query, a chat-item load), so
  /// the answer for a moved selector does not depend on which path met it.
  @MainActor
  static func perform<Bridge: MessagesHelperSurface>(
    _ request: HelperProtocol.Request,
    on bridge: Bridge
  ) async throws -> WireObject {
    guard let action = MessagesHelperAction(rawValue: request.action) else {
      // A protocol mismatch, not a missing feature: this helper has never heard of the
      // action. Reported distinctly so a version skew does not look like a bug.
      throw PrivateAPIError.protocolMismatch("unknown action '\(request.action)'")
    }
    do {
      return try await route(for: action, on: bridge)(request)
    } catch let lookup as IMCoreLookupError {
      throw lookup.privateAPIError(method: action.rawValue)
    }
  }

  /// One line per action: its request type, and the bridge call it makes.
  @MainActor
  static func route<Bridge: MessagesHelperSurface>(
    for action: MessagesHelperAction, on bridge: Bridge
  ) -> HelperRoute {
    typealias M = MessagesHelper
    switch action {
    // MARK: Sending
    case .sendMessage: return HelperRoute(M.SendMessage.self) { try await bridge.sendMessage($0) }
    case .sendMultipart:
      return HelperRoute(M.SendMultipart.self) { try await bridge.sendMultipart($0) }
    case .sendAppMessage:
      return HelperRoute(M.SendAppMessage.self) { try await bridge.sendAppMessage($0) }
    case .sendAttachment:
      return HelperRoute(M.SendAttachment.self) { try await bridge.sendAttachment($0) }
    case .sendReaction: return HelperRoute(M.SendReaction.self) { try await bridge.react($0) }

    // MARK: Stickers
    case .sendSticker: return HelperRoute(M.SendSticker.self) { try await bridge.sendSticker($0) }
    case .saveSticker: return HelperRoute(M.SaveSticker.self) { try await bridge.saveSticker($0) }
    case .removeStickers:
      return HelperRoute(M.RemoveStickers.self) {
        try await bridge.removeStickers(identifiers: $0.identifiers)
      }

    // MARK: Polls
    case .createPoll: return HelperRoute(M.CreatePoll.self) { try await bridge.createPoll($0) }
    case .updatePoll: return HelperRoute(M.UpdatePoll.self) { try await bridge.updatePoll($0) }
    case .votePoll: return HelperRoute(M.VotePoll.self) { try await bridge.votePoll($0) }

    // MARK: Scheduling
    case .editScheduledMessage:
      return HelperRoute(M.EditScheduledMessage.self) {
        try await bridge.editScheduledMessage(
          $0.message, in: $0.chat, partIndex: $0.partIndex, newText: $0.newText,
          formatting: $0.formatting)
      }
    case .rescheduleMessage:
      return HelperRoute(M.RescheduleMessage.self) {
        try await bridge.rescheduleMessage($0.message, in: $0.chat, to: $0.date)
      }
    case .sendScheduledNow:
      return HelperRoute(M.SendScheduledNow.self) {
        try await bridge.sendScheduledMessageNow($0.message, in: $0.chat)
      }
    case .cancelScheduledMessage:
      return HelperRoute(M.CancelScheduledMessage.self) {
        try await bridge.cancelScheduledMessage($0.message, in: $0.chat)
      }

    // MARK: Messages
    case .editMessage:
      return HelperRoute(M.EditMessage.self) {
        try await bridge.editMessage(
          $0.message, in: $0.chat, partIndex: $0.partIndex, newText: $0.newText,
          formatting: $0.formatting, backwardCompatibilityText: $0.backwardCompatibilityText)
      }
    case .unsendMessage:
      return HelperRoute(M.UnsendMessage.self) {
        try await bridge.unsendMessage($0.message, in: $0.chat, partIndex: $0.partIndex)
      }
    case .deleteMessage:
      return HelperRoute(M.DeleteMessage.self) {
        try await bridge.deleteMessage($0.message, in: $0.chat)
      }
    case .notifyAnyways:
      return HelperRoute(M.NotifyAnyways.self) {
        try await bridge.notifyAnyways($0.message, in: $0.chat)
      }
    case .balloonBundleMediaPath:
      return HelperRoute(M.BalloonBundleMediaPath.self) {
        BalloonMediaPath(try await bridge.balloonBundleMediaPath(for: $0.message))
      }

    // MARK: Chats
    case .createChat:
      return HelperRoute(M.CreateChat.self) {
        try await bridge.createChat(
          addresses: $0.addresses, service: $0.service, message: $0.message)
      }
    case .deleteChat: return HelperRoute(M.DeleteChat.self) { try await bridge.deleteChat($0.chat) }
    case .leaveChat: return HelperRoute(M.LeaveChat.self) { try await bridge.leaveChat($0.chat) }
    case .setDisplayName:
      return HelperRoute(M.SetDisplayName.self) {
        try await bridge.setDisplayName(chat: $0.chat, to: $0.name)
      }
    case .updateGroupPhoto:
      return HelperRoute(M.UpdateGroupPhoto.self) {
        try await bridge.updateGroupPhoto(chat: $0.chat, imagePath: $0.imagePath)
      }
    case .addParticipant:
      return HelperRoute(M.AddParticipant.self) {
        try await bridge.addParticipant($0.address, to: $0.chat)
      }
    case .removeParticipant:
      return HelperRoute(M.RemoveParticipant.self) {
        try await bridge.removeParticipant($0.address, from: $0.chat)
      }
    case .updateChatPinned:
      return HelperRoute(M.UpdateChatPinned.self) {
        try await bridge.setPinned(chat: $0.chat, pinned: $0.pinned)
      }
    case .getPinnedChats:
      return HelperRoute(M.GetPinnedChats.self) { _ in PinnedChats(try await bridge.pinnedChats()) }
    case .refetchChatBackground:
      return HelperRoute(M.RefetchChatBackground.self) {
        try await bridge.refetchChatBackground(chat: $0.chat)
      }

    // MARK: Muting
    case .getChatMute:
      return HelperRoute(M.GetChatMute.self) { try await bridge.muteState(chat: $0.chat) }
    case .setChatMute: return HelperRoute(M.SetChatMute.self) { try await bridge.setMute($0) }
    case .unmuteChat:
      return HelperRoute(M.UnmuteChat.self) {
        try await bridge.unmute(chat: $0.chat, syncToPairedDevice: $0.syncToPairedDevice)
      }

    // MARK: Filtering
    case .clearChatHistory:
      return HelperRoute(M.ClearChatHistory.self) {
        HistoryCleared(deleted: try await bridge.clearChatHistory($0.chat))
      }
    case .getChatFilter:
      return HelperRoute(M.GetChatFilter.self) { try await bridge.chatFilterState(chat: $0.chat) }
    case .getChatPresentation:
      return HelperRoute(M.GetChatPresentation.self) {
        try await bridge.chatPresentationState(chat: $0.chat)
      }
    case .markSenderKnown:
      return HelperRoute(M.MarkSenderKnown.self) {
        try await bridge.markSenderKnown(chat: $0.chat, saveInContacts: $0.saveInContacts)
      }
    case .markChatSpam:
      return HelperRoute(M.MarkChatSpam.self) { try await bridge.markChatAsSpam($0.request) }
    case .reportChatJunk:
      return HelperRoute(M.ReportChatJunk.self) { try await bridge.reportChatAsJunk($0.request) }
    case .setChatFilter:
      return HelperRoute(M.SetChatFilter.self) {
        try await bridge.setChatFilter(chat: $0.chat, category: $0.category)
      }

    // MARK: Presence
    case .startTyping:
      return HelperRoute(M.StartTyping.self) { try await bridge.startTyping(chat: $0.chat) }
    case .stopTyping:
      return HelperRoute(M.StopTyping.self) { try await bridge.stopTyping(chat: $0.chat) }
    case .checkTypingStatus:
      return HelperRoute(M.CheckTypingStatus.self) {
        TypingStatus(typing: try await bridge.checkTypingStatus(chat: $0.chat))
      }
    case .markChatRead:
      return HelperRoute(M.MarkChatRead.self) { try await bridge.markRead(chat: $0.chat) }
    case .markChatUnread:
      return HelperRoute(M.MarkChatUnread.self) { try await bridge.markUnread(chat: $0.chat) }

    // MARK: Handles and the account
    case .checkIMessageAvailability:
      return HelperRoute(M.CheckIMessageAvailability.self) {
        Availability(available: try await bridge.checkIMessageAvailability(address: $0.address))
      }
    case .checkFaceTimeAvailability:
      return HelperRoute(M.CheckFaceTimeAvailability.self) {
        Availability(available: try await bridge.checkFaceTimeAvailability(address: $0.address))
      }
    case .checkFocusStatus:
      return HelperRoute(M.CheckFocusStatus.self) {
        FocusStatusReply(status: try await bridge.checkFocusStatus(address: $0.address))
      }
    case .getAccountInfo:
      return HelperRoute(M.GetAccountInfo.self) { _ in try await bridge.accountInfo() }
    case .getNicknameInfo:
      // A nil address means the local user's own contact card, which is the default form
      // of `GET /api/v1/icloud/contact`.
      return HelperRoute(M.GetNicknameInfo.self) { try await bridge.nicknameInfo(for: $0.address) }
    case .shouldOfferNicknameSharing:
      return HelperRoute(M.ShouldOfferNicknameSharing.self) {
        NicknameSharingOffer(
          shouldOffer: try await bridge.shouldOfferNicknameSharing(chat: $0.chat))
      }
    case .shareNickname:
      return HelperRoute(M.ShareNickname.self) { try await bridge.shareNickname(chat: $0.chat) }
    case .denyNickname:
      return HelperRoute(M.DenyNickname.self) { try await bridge.denyNickname(chat: $0.chat) }
    case .modifyActiveAlias:
      return HelperRoute(M.ModifyActiveAlias.self) { try await bridge.modifyActiveAlias($0.alias) }
    case .getCloudSyncState:
      return HelperRoute(M.GetCloudSyncState.self) { _ in try await bridge.cloudSyncState() }
    case .startCloudSync:
      return HelperRoute(M.StartCloudSync.self) { _ in try await bridge.startCloudSync() }

    // MARK: Attachments
    case .downloadPurgedAttachment:
      return HelperRoute(M.DownloadPurgedAttachment.self) {
        AttachmentPath(try await bridge.downloadPurgedAttachment(guid: $0.guid))
      }

    // MARK: FindMy
    // Each reply is the CONTRACT's shape, encoded by the contract's own codec: a DSID or a
    // hashed DSID would travel just as easily and identifies an Apple account, so it never
    // leaves this process (see BBPrivateAPIContract/FindMy.swift).
    case .findMyStatus:
      return HelperRoute(M.GetFindMyStatus.self) { _ in try await bridge.findMyStatus() }
    case .findMyFriends:
      return HelperRoute(M.GetFindMyFriends.self) { _ in
        FindMyFriends(try await bridge.findMyFriends())
      }
    case .refreshFindMyFriends:
      return HelperRoute(M.RefreshFindMyFriends.self) { _ in
        FindMyFriends(try await bridge.refreshFindMyFriends())
      }
    case .refreshFindMyLocation:
      return HelperRoute(M.RefreshFindMyLocation.self) {
        FindMyFriendReply(try await bridge.refreshFindMyLocation(handle: $0.address))
      }
    case .requestFindMyLocationShare:
      return HelperRoute(M.RequestFindMyLocationShare.self) {
        try await bridge.requestFindMyLocationShare(handle: $0.address)
      }
    case .startSharingFindMyLocation:
      return HelperRoute(M.StartSharingFindMyLocation.self) {
        try await bridge.startSharingFindMyLocation($0)
      }
    case .stopSharingFindMyLocation:
      return HelperRoute(M.StopSharingFindMyLocation.self) {
        try await bridge.stopSharingFindMyLocation(chat: $0.chat, address: $0.address)
      }

    // MARK: Liveness
    // Nothing to call: reaching this line on the main actor is the answer. The reply
    // carries the reads that met a selector this macOS lacks, when there are any.
    case .heartbeat:
      return HelperRoute(M.Heartbeat.self) { _ in IMCoreRuntime.missingSelectors.heartbeat }
    }
  }

  /// Error text for the wire. See `PrivateAPIError.wireDescription(of:app:)` for the rule
  /// it has to keep; never an empty string.
  static func describe(_ error: any Error) -> String {
    PrivateAPIError.wireDescription(of: error, app: "Messages")
  }
}
