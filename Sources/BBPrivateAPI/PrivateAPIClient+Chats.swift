//  PrivateAPIClient+Chats
//  The roles that act on a conversation: `ChatAdministration`, `ChatMuting`,
//  `ChatFiltering` and `ChatPresence`. The mute and filter calls answer with the chat's
//  state, decoded by the contract's codec (`WireCodecs.swift`), so a reply in the wrong
//  shape throws rather than reading as a default a client would act on.
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: ChatAdministration {

  package func createChat(
    addresses: [String],
    service: String,
    message: String?
  ) async throws -> NewChat {
    try await perform(
      MessagesHelper.CreateChat(addresses: addresses, service: service, message: message))
  }

  package func deleteChat(_ chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.DeleteChat(chat))
  }

  package func leaveChat(_ chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.LeaveChat(chat))
  }

  package func setDisplayName(chat: ChatIdentifier, to name: String) async throws {
    try await perform(MessagesHelper.SetDisplayName(chat, name: name))
  }

  package func updateGroupPhoto(chat: ChatIdentifier, imagePath: String) async throws {
    try await perform(MessagesHelper.UpdateGroupPhoto(chat, imagePath: imagePath))
  }

  package func addParticipant(_ address: String, to chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.AddParticipant(address, chat: chat))
  }

  package func removeParticipant(_ address: String, from chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.RemoveParticipant(address, chat: chat))
  }

  /// Pinning has no route in the reference, so it reaches the API only through the additive
  /// chat group.
  package func setPinned(chat: ChatIdentifier, pinned: Bool) async throws {
    try await perform(MessagesHelper.UpdateChatPinned(chat, pinned: pinned))
  }

  /// The pinned conversations, in display order.
  ///
  /// The route reports the helper's error rather than an empty list: "no pins" and "this
  /// helper cannot tell you" are different answers, and a client syncing pins would treat
  /// the first as instruction to unpin everything.
  package func pinnedChats() async throws -> [ChatIdentifier] {
    try await perform(MessagesHelper.GetPinnedChats()).chats
  }

  package func clearChatHistory(_ chat: ChatIdentifier) async throws -> Bool {
    try await perform(MessagesHelper.ClearChatHistory(chat)).deleted
  }

  package func refetchChatBackground(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.RefetchChatBackground(chat))
  }
}

extension PrivateAPIClient: ChatMuting {

  /// A reply with no `isMuted` is a helper from another build, and throws as one rather
  /// than decoding into "not muted", which a client would act on by letting the user "mute"
  /// an already-muted chat.
  package func muteState(chat: ChatIdentifier) async throws -> ChatMuteState {
    try await perform(MessagesHelper.GetChatMute(chat))
  }

  package func setMute(_ request: ChatMuteRequest) async throws -> ChatMuteState {
    try await perform(request)
  }

  package func unmute(chat: ChatIdentifier, syncToPairedDevice: Bool) async throws -> ChatMuteState
  {
    try await perform(MessagesHelper.UnmuteChat(chat, syncToPairedDevice: syncToPairedDevice))
  }
}

extension PrivateAPIClient: ChatFiltering {

  package func chatFilterState(chat: ChatIdentifier) async throws -> ChatFilterState {
    try await perform(MessagesHelper.GetChatFilter(chat))
  }

  package func chatPresentationState(chat: ChatIdentifier) async throws -> ChatPresentationState {
    try await perform(MessagesHelper.GetChatPresentation(chat))
  }

  package func markSenderKnown(
    chat: ChatIdentifier, saveInContacts: Bool
  ) async throws -> ChatFilterState {
    try await perform(MessagesHelper.MarkSenderKnown(chat, saveInContacts: saveInContacts))
  }

  package func markChatAsSpam(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    try await perform(MessagesHelper.MarkChatSpam(request))
  }

  package func reportChatAsJunk(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    try await perform(MessagesHelper.ReportChatJunk(request))
  }

  package func setChatFilter(chat: ChatIdentifier, category: Int) async throws -> ChatFilterState {
    try await perform(MessagesHelper.SetChatFilter(chat, category: category))
  }
}

extension PrivateAPIClient: ChatPresence {

  package func startTyping(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.StartTyping(chat))
  }

  package func stopTyping(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.StopTyping(chat))
  }

  package func checkTypingStatus(chat: ChatIdentifier) async throws -> Bool {
    try await perform(MessagesHelper.CheckTypingStatus(chat)).typing
  }

  package func markRead(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.MarkChatRead(chat))
  }

  package func markUnread(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.MarkChatUnread(chat))
  }
}
