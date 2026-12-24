//  HelperRequestRoundTripTests
//  Every action, sent by the real client through the real socket to the real dispatch, arrives
//  at the bridge as exactly what was sent, and comes back to the client as exactly what the
//  bridge answered.
//
//  Each action is one `HelperRequest` type whose fields and reply are encoded and decoded by
//  the contract, so what could still go wrong is the seam on either side of it: a client
//  method building a different request from the one its arguments describe, a dispatch line
//  calling the wrong bridge method or wrapping its answer in the wrong reply, a reply codec
//  that drops a field. The dispatch is generic over its bridge, so a RECORDING bridge can
//  stand where `IMCoreBridge` does: each case calls a client method, and asserts both that
//  the bridge was called with the same request and that the client returned what the bridge
//  returned. The coverage check fails when an action is added without a case here, so a new
//  action cannot skip either half.
//
//  Values are chosen to be distinguishable (every optional present, no field at its default)
//  with a second case where absence means something of its own.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBPrivateAPIContract
import BBTestCore
import Foundation
import NIOPosix
import Testing

@testable import BBPrivateAPI
@testable import BlueBubblesFaceTimeHelper
@testable import BlueBubblesHelper
@testable import HelperShared

// MARK: - Test values

enum Sample {
  static let chat = ChatIdentifier("iMessage;+;chat000000000000000001")
  static let direct = ChatIdentifier("iMessage;-;someone@example.com")
  static let message = MessageGUID("00000000-0000-0000-0000-000000000001")
  static let other = MessageGUID("00000000-0000-0000-0000-000000000002")
  static let address = "someone@example.com"
  static let phone = "+12025550143"
  static let date = Date(wireMilliseconds: 1_700_000_000_123)
  static let formatting = [
    FormattedRange(start: 0, length: 2, styles: [.bold, .italic]),
    FormattedRange(start: 3, length: 1, effect: TextEffect.allCases.first),
  ]
  /// Whole milliseconds, because that is what the wire carries.
  static let sent = SentMessage(
    guid: MessageGUID("sent-guid"), chat: chat, sentAt: Date(wireMilliseconds: 1_700_000_000_456))
  static let filter = ChatFilterState(
    isFiltered: 1, filterCategory: 2, isKnownSender: true, isInUnknownSendersFilter: false,
    wasDetectedAsSMSSpam: true, canReportJunk: true)
  static let mute = ChatMuteState(isMuted: true, mutedUntil: date, isIndefinite: false)
  static let location = FindMyLocation(
    latitude: 51.5, longitude: -0.125, horizontalAccuracy: 12.5, altitude: 30,
    shortAddress: "Somewhere", longAddress: "Somewhere, Someplace", label: "Home",
    lastUpdated: date, isLocatingInProgress: false, status: .live)
  static let friend = FindMyFriend(
    handle: phone, isSharingWithMe: true, isFollowingMyLocation: true, location: location)
  static let call = FaceTimeCall(
    callUUID: "call-uuid", status: .outgoing, handle: FaceTimeHandle(value: phone),
    groupUUID: "group-uuid", isVideo: true, callerIDBlocked: false)
  static let link = FaceTimeLink(
    url: "https://facetime.apple.com/join#v=1&p=x", groupUUID: "group-uuid", name: "A call",
    expiresAt: date)
  static let member = FaceTimeMember(
    handle: FaceTimeHandle(value: phone, displayName: "Someone"), nickname: "Guest",
    isPending: false, isWaitingToBeLetIn: true, joinedFromLetMeIn: true, isActive: true,
    isLightweight: false)
}

// MARK: - Comparing requests

extension HelperRequest {
  /// Whether `other` is this request: the same type with the same fields.
  func isSame(as other: any HelperRequest) -> Bool { (other as? Self) == self }

  var actionName: String { Self.action.rawValue }

  /// This request decoded back from its own encoding, without a socket in between.
  func decodedFromItsWire() throws -> any HelperRequest { try Self(payload: wire.fields) }
}

/// What a recording bridge saw: the request its arguments describe, and what it answered.
struct Recorded: @unchecked Sendable {
  let request: any HelperRequest
  /// The bridge's return value, or `NoReply` for a method that returns nothing. `Any`
  /// because the cases compare it by the type they know.
  let reply: Any
}

// MARK: - Recording bridges

/// Stands where `IMCoreBridge` does, records each call as the request it describes, and
/// answers with a distinguishable canned reply so the client's decoding is checked too.
@MainActor
final class RecordingMessagesBridge: MessagesHelperSurface {
  private(set) var received: [Recorded] = []

  /// Nonisolated, so building one needs no `await` on any toolchain: whether the synthesized
  /// initializer is main-actor isolated differs between compilers, and an `await` the newer
  /// one calls unnecessary is an error under the strict build.
  nonisolated init() {}

  private func answer<Reply>(_ request: any HelperRequest, _ reply: Reply) -> Reply {
    received.append(Recorded(request: request, reply: reply))
    return reply
  }
  private func record(_ request: any HelperRequest) {
    received.append(Recorded(request: request, reply: NoReply()))
  }

  typealias M = MessagesHelper

  func sendMessage(_ request: SendMessageRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func sendMultipart(_ request: SendMultipartRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func sendAttachment(_ request: SendAttachmentRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func sendAppMessage(_ request: SendAppMessageRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func react(_ request: ReactionRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func sendSticker(_ request: SendStickerRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func editMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange], backwardCompatibilityText: String
  ) async throws {
    record(
      M.EditMessage(
        guid, chat: chat, partIndex: partIndex, newText: newText,
        formatting: formatting, backwardCompatibilityText: backwardCompatibilityText))
  }
  func unsendMessage(_ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int) async throws {
    record(M.UnsendMessage(guid, chat: chat, partIndex: partIndex))
  }
  func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    record(M.DeleteMessage(guid, chat: chat))
  }
  func notifyAnyways(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    record(M.NotifyAnyways(guid, chat: chat))
  }
  func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String? {
    answer(M.BalloonBundleMediaPath(guid), String?.some("/tmp/balloon.png"))
  }
  func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    record(M.CancelScheduledMessage(guid, chat: chat))
  }
  func rescheduleMessage(_ guid: MessageGUID, in chat: ChatIdentifier, to date: Date) async throws {
    record(M.RescheduleMessage(guid, chat: chat, to: date))
  }
  func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws {
    record(
      M.EditScheduledMessage(
        guid, chat: chat, partIndex: partIndex, newText: newText, formatting: formatting))
  }
  func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    record(M.SendScheduledNow(guid, chat: chat))
  }
  func createPoll(_ request: PollCreateRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func votePoll(_ request: PollVoteRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage {
    answer(request, Sample.sent)
  }
  func saveSticker(_ request: SaveStickerRequest) async throws -> SavedSticker {
    answer(request, SavedSticker(identifier: "sticker-id", externalURI: "uri", byteCount: 3))
  }
  func removeStickers(identifiers: [String]) async throws {
    record(M.RemoveStickers(identifiers: identifiers))
  }
  func createChat(addresses: [String], service: String, message: String?) async throws -> NewChat {
    answer(
      M.CreateChat(addresses: addresses, service: service, message: message),
      NewChat(chat: Sample.chat, firstMessage: message == nil ? nil : Sample.message))
  }
  func deleteChat(_ chat: ChatIdentifier) async throws { record(M.DeleteChat(chat)) }
  func leaveChat(_ chat: ChatIdentifier) async throws { record(M.LeaveChat(chat)) }
  func setDisplayName(chat: ChatIdentifier, to name: String) async throws {
    record(M.SetDisplayName(chat, name: name))
  }
  func updateGroupPhoto(chat: ChatIdentifier, imagePath: String) async throws {
    record(M.UpdateGroupPhoto(chat, imagePath: imagePath))
  }
  func addParticipant(_ address: String, to chat: ChatIdentifier) async throws {
    record(M.AddParticipant(address, chat: chat))
  }
  func removeParticipant(_ address: String, from chat: ChatIdentifier) async throws {
    record(M.RemoveParticipant(address, chat: chat))
  }
  func setPinned(chat: ChatIdentifier, pinned: Bool) async throws {
    record(M.UpdateChatPinned(chat, pinned: pinned))
  }
  func pinnedChats() async throws -> [ChatIdentifier] {
    answer(M.GetPinnedChats(), [Sample.chat, Sample.direct])
  }
  func clearChatHistory(_ chat: ChatIdentifier) async throws -> Bool {
    answer(M.ClearChatHistory(chat), true)
  }
  func refetchChatBackground(chat: ChatIdentifier) async throws {
    record(M.RefetchChatBackground(chat))
  }
  func muteState(chat: ChatIdentifier) async throws -> ChatMuteState {
    answer(M.GetChatMute(chat), Sample.mute)
  }
  func setMute(_ request: ChatMuteRequest) async throws -> ChatMuteState {
    answer(request, Sample.mute)
  }
  func unmute(chat: ChatIdentifier, syncToPairedDevice: Bool) async throws -> ChatMuteState {
    answer(
      M.UnmuteChat(chat, syncToPairedDevice: syncToPairedDevice),
      ChatMuteState(isMuted: false, mutedUntil: nil, isIndefinite: false))
  }
  func chatFilterState(chat: ChatIdentifier) async throws -> ChatFilterState {
    answer(M.GetChatFilter(chat), Sample.filter)
  }
  func chatPresentationState(chat: ChatIdentifier) async throws -> ChatPresentationState {
    answer(
      M.GetChatPresentation(chat),
      ChatPresentationState(
        shouldPresentSpamReasonPicker: nil, isReportedAsSpam: false, wasDetectedAsSMSSpam: true,
        wasDetectedAsSpam: nil, isKnownChat: true, completedInitialChatMessagesLoad: nil,
        isSMSSpamFilteringEnabled: false))
  }
  func markSenderKnown(chat: ChatIdentifier, saveInContacts: Bool) async throws
    -> ChatFilterState
  {
    answer(M.MarkSenderKnown(chat, saveInContacts: saveInContacts), Sample.filter)
  }
  func markChatAsSpam(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    answer(
      M.MarkChatSpam(request),
      ChatSpamResult(
        messageCount: 1, reportedToCarrier: true, wasDryRun: true, filter: Sample.filter))
  }
  func reportChatAsJunk(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    answer(
      M.ReportChatJunk(request),
      ChatSpamResult(
        messageCount: 2, reportedToCarrier: false, wasDryRun: false, filter: Sample.filter))
  }
  func setChatFilter(chat: ChatIdentifier, category: Int) async throws -> ChatFilterState {
    answer(M.SetChatFilter(chat, category: category), Sample.filter)
  }
  func startTyping(chat: ChatIdentifier) async throws { record(M.StartTyping(chat)) }
  func stopTyping(chat: ChatIdentifier) async throws { record(M.StopTyping(chat)) }
  func checkTypingStatus(chat: ChatIdentifier) async throws -> Bool {
    answer(M.CheckTypingStatus(chat), true)
  }
  func markRead(chat: ChatIdentifier) async throws { record(M.MarkChatRead(chat)) }
  func markUnread(chat: ChatIdentifier) async throws { record(M.MarkChatUnread(chat)) }
  func checkIMessageAvailability(address: String) async throws -> Bool {
    answer(M.CheckIMessageAvailability(address: address), true)
  }
  func checkFaceTimeAvailability(address: String) async throws -> Bool {
    answer(M.CheckFaceTimeAvailability(address: address), false)
  }
  func checkFocusStatus(address: String) async throws -> String {
    answer(M.CheckFocusStatus(address: address), "silenced")
  }
  func accountInfo() async throws -> AccountInfo {
    answer(
      M.GetAccountInfo(),
      AccountInfo(
        appleId: Sample.address, accountName: "Someone", activeAlias: Sample.address,
        aliases: [
          AccountAlias(alias: Sample.address, status: 3, isUserVisible: true),
          AccountAlias(alias: Sample.phone),
        ],
        vettedAliases: [AccountAlias(alias: Sample.address, status: 3, isUserVisible: true)],
        loginStatusMessage: "Connected", smsForwardingEnabled: true, smsForwardingCapable: true))
  }
  func nicknameInfo(for address: String?) async throws -> NicknameInfo {
    answer(
      M.GetNicknameInfo(address: address),
      NicknameInfo(
        handle: address, name: "Someone", hasSharedNickname: true, avatarPath: "/tmp/avatar"))
  }
  func shouldOfferNicknameSharing(chat: ChatIdentifier) async throws -> Bool {
    answer(M.ShouldOfferNicknameSharing(chat), true)
  }
  func shareNickname(chat: ChatIdentifier) async throws { record(M.ShareNickname(chat)) }
  func denyNickname(chat: ChatIdentifier) async throws { record(M.DenyNickname(chat)) }
  func modifyActiveAlias(_ alias: String) async throws { record(M.ModifyActiveAlias(alias)) }
  func cloudSyncState() async throws -> CloudSyncState {
    answer(
      M.GetCloudSyncState(),
      CloudSyncState(
        isEnabled: true, isSyncing: false, lastSyncDate: Sample.date, isPaused: false,
        failed: false, statusText: "Up to date"))
  }
  func startCloudSync() async throws -> CloudSyncState {
    answer(M.StartCloudSync(), CloudSyncState(isEnabled: true, isSyncing: true, lastSyncDate: nil))
  }
  func downloadPurgedAttachment(guid: String) async throws -> String {
    answer(M.DownloadPurgedAttachment(guid: guid), "/tmp/attachment")
  }
  func findMyStatus() async throws -> FindMyStatus {
    answer(
      M.GetFindMyStatus(),
      FindMyStatus(
        isAvailable: true, isProvisioned: true, isRestricted: false, isSharingDisabled: false,
        backend: .findMyLocate,
        activeDevice: FindMyDeviceSummary(name: "A Mac", isThisDevice: true)))
  }
  func findMyFriends() async throws -> [FindMyFriend] {
    answer(M.GetFindMyFriends(), [Sample.friend])
  }
  func refreshFindMyFriends() async throws -> [FindMyFriend] {
    answer(
      M.RefreshFindMyFriends(),
      [
        Sample.friend,
        FindMyFriend(handle: Sample.address, isSharingWithMe: false, isFollowingMyLocation: true),
      ])
  }
  func refreshFindMyLocation(handle: String) async throws -> FindMyFriend {
    answer(M.RefreshFindMyLocation(address: handle), Sample.friend)
  }
  func requestFindMyLocationShare(handle: String) async throws {
    record(M.RequestFindMyLocationShare(address: handle))
  }
  func startSharingFindMyLocation(_ request: FindMyShareRequest) async throws {
    record(request)
  }
  func stopSharingFindMyLocation(chat: ChatIdentifier, address: String?) async throws {
    record(M.StopSharingFindMyLocation(chat, address: address))
  }
}

/// Stands where `FaceTimeHelperBridge` does.
@MainActor
final class RecordingFaceTimeBridge: FaceTimeControl {
  private(set) var received: [Recorded] = []

  /// Nonisolated, so building one needs no `await` on any toolchain: whether the synthesized
  /// initializer is main-actor isolated differs between compilers, and an `await` the newer
  /// one calls unnecessary is an error under the strict build.
  nonisolated init() {}

  private func answer<Reply>(_ request: any HelperRequest, _ reply: Reply) -> Reply {
    received.append(Recorded(request: request, reply: reply))
    return reply
  }
  private func record(_ request: any HelperRequest) {
    received.append(Recorded(request: request, reply: NoReply()))
  }

  typealias F = FaceTimeHelper

  func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink {
    answer(F.GenerateLink(.newConversation(invitedAddresses: invitedAddresses)), Sample.link)
  }
  func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall {
    answer(request, Sample.call)
  }
  func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink {
    answer(F.GenerateLink(.call(uuid: callUUID)), FaceTimeLink(url: Sample.link.url))
  }
  func answerFaceTimeCall(callUUID: String) async throws {
    record(F.AnswerCall(callUUID: callUUID))
  }
  func leaveFaceTimeCall(callUUID: String) async throws { record(F.LeaveCall(callUUID: callUUID)) }
  func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws {
    record(F.AdmitPendingMember(conversationUUID: conversationUUID, handle: handle))
  }
  func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember] {
    answer(
      F.Members(conversationUUID: conversationUUID),
      [
        Sample.member,
        FaceTimeMember(handle: FaceTimeHandle(value: Sample.address), isPending: true),
      ]
    )
  }
  func silenceFaceTimeCall(callUUID: String) async throws -> (muted: Bool, sendingVideo: Bool) {
    // Recorded as the reply type, which is what a tuple has to become to be compared.
    let state = answer(
      F.SilenceCall(callUUID: callUUID), FaceTimeSilenceState(muted: true, sendingVideo: false))
    return (muted: state.muted, sendingVideo: state.sendingVideo)
  }
  func faceTimeActiveCalls() async throws -> [FaceTimeCall] {
    answer(F.ActiveCalls(), [Sample.call])
  }
  func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus {
    answer(F.CallStatus(callUUID: callUUID), .answered)
  }
  func faceTimeWindows() async throws -> [String] { answer(F.Windows(), ["FaceTime", "Calls"]) }
  func dismissFaceTimeAlert() async throws -> Int { answer(F.DismissAlert(), 2) }
  func faceTimeDebugState(conversationUUID: String) async throws -> [String: String] {
    answer(F.Debug(conversationUUID: conversationUUID), ["state": "idle", "members": "1"])
  }
  func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String] {
    answer(F.InvalidateLinks(urls: urls), urls ?? [Sample.link.url])
  }
}

// MARK: - Cases

/// One call through the client, the request the bridge should see, and how to compare what
/// the client returned with what the bridge answered.
struct RoundTripCase: Sendable {
  let expected: any HelperRequest
  let call: @Sendable (PrivateAPIClient) async throws -> any Sendable
  let sameReply: @Sendable (_ client: Any, _ bridge: Any) -> Bool

  /// A method that returns a value: the client's must equal the bridge's.
  init<Value: Equatable & Sendable>(
    _ expected: some HelperRequest,
    returns call: @escaping @Sendable (PrivateAPIClient) async throws -> Value
  ) {
    self.expected = expected
    self.call = { try await call($0) }
    self.sameReply = { client, bridge in
      guard let client = client as? Value, let bridge = bridge as? Value else { return false }
      return client == bridge
    }
  }

  /// A method that returns nothing: the bridge answered nothing too.
  init(
    _ expected: some HelperRequest,
    does call: @escaping @Sendable (PrivateAPIClient) async throws -> Void
  ) {
    self.expected = expected
    self.call = { client in
      try await call(client)
      return NoReply()
    }
    self.sameReply = { client, bridge in client is NoReply && bridge is NoReply }
  }
}

func messagesCases(file: String) -> [RoundTripCase] {
  typealias M = MessagesHelper
  let chat = Sample.chat
  let message = Sample.message
  let placement = StickerPlacement(
    xScalar: 0.25, yScalar: 1.5, scale: 0.75, rotation: 0.5, parentPreviewWidth: 58.5)
  let fullSend = SendMessageRequest(
    chat: chat, text: "BB test send", subject: "a subject",
    effectId: "com.apple.MobileSMS.expressivesend.impact",
    replyTo: Sample.other, replyPartIndex: 2, scanForLinks: true, formatting: Sample.formatting,
    scheduledFor: Sample.date)
  let plainSend = SendMessageRequest(chat: Sample.direct, text: "BB test plain")
  let multipart = SendMultipartRequest(
    chat: chat,
    parts: [
      MessagePart(text: "hello", formatting: Sample.formatting),
      MessagePart(attachmentPath: file),
      MessagePart(text: "Someone", mention: Sample.address),
    ],
    subject: "s", effectId: "e", replyTo: Sample.other, replyPartIndex: 1, scanForLinks: true)
  let appMessage = SendAppMessageRequest(
    chat: chat, balloonBundleID: "com.example.balloon", payload: Data([1, 2, 3, 255]),
    summary: "a summary", previewImagePath: file, sessionOriginGUID: "origin")
  let attachment = SendAttachmentRequest(chat: chat, filePath: file, isAudioMessage: true)
  let reaction = ReactionRequest(
    chat: chat, target: message, reaction: .emoji, partIndex: 1, emoji: "+")
  let sticker = SendStickerRequest(
    chat: chat, filePath: file, target: message, partIndex: 1, placement: placement,
    asTapback: true, isRemoval: true)
  let saveFull = SaveStickerRequest(filePath: file, name: "name", accessibilityName: "label")
  let saveBare = SaveStickerRequest(filePath: file)
  let pollCreate = PollCreateRequest(chat: chat, title: "A poll", options: ["Yes", "No"])
  let pollUpdate = PollUpdateRequest(
    chat: chat, rootGUID: message, sessionID: "session", title: "A poll",
    creatorHandle: Sample.address,
    options: [
      PollOptionSpec(id: "a", text: "Yes", creatorHandle: Sample.address, canBeEdited: true),
      PollOptionSpec(id: "b", text: "No"),
    ])
  let editFormatting = [
    FormattedRange(start: 0, length: 2, styles: [.bold, .italic]),
    FormattedRange(start: 2, length: 1, effect: .shake),
  ]
  let pollVote = PollVoteRequest(
    chat: chat, stateGUID: message, sessionID: "session", optionIDs: ["a"])
  let muteUntil = ChatMuteRequest(chat: chat, until: Sample.date, syncToPairedDevice: false)
  let muteIndefinitely = ChatMuteRequest(chat: chat)
  let spam = ChatSpamRequest(chat: chat, reportToCarrier: true, dryRun: true)
  let junk = ChatSpamRequest(chat: chat, reportToCarrier: false, dryRun: true)
  let share = FindMyShareRequest(chat: chat, address: Sample.address, duration: .untilEndOfDay)

  return [
    // Sending
    .init(fullSend, returns: { try await $0.sendMessage(fullSend) }),
    .init(plainSend, returns: { try await $0.sendMessage(plainSend) }),
    .init(multipart, returns: { try await $0.sendMultipart(multipart) }),
    .init(appMessage, returns: { try await $0.sendAppMessage(appMessage) }),
    .init(attachment, returns: { try await $0.sendAttachment(attachment) }),
    .init(reaction, returns: { try await $0.react(reaction) }),
    // Stickers
    .init(sticker, returns: { try await $0.sendSticker(sticker) }),
    .init(saveFull, returns: { try await $0.saveSticker(saveFull) }),
    .init(saveBare, returns: { try await $0.saveSticker(saveBare) }),
    .init(
      M.RemoveStickers(identifiers: ["a", "b"]),
      does: { try await $0.removeStickers(identifiers: ["a", "b"]) }),
    // Polls
    .init(pollCreate, returns: { try await $0.createPoll(pollCreate) }),
    .init(pollUpdate, returns: { try await $0.updatePoll(pollUpdate) }),
    .init(pollVote, returns: { try await $0.votePoll(pollVote) }),
    // Scheduling
    .init(
      M.EditScheduledMessage(
        message, chat: chat, partIndex: 1, newText: "new", formatting: editFormatting),
      does: {
        try await $0.editScheduledMessage(
          message, in: chat, partIndex: 1, newText: "new", formatting: editFormatting)
      }),
    .init(
      M.RescheduleMessage(message, chat: chat, to: Sample.date),
      does: { try await $0.rescheduleMessage(message, in: chat, to: Sample.date) }),
    .init(
      M.SendScheduledNow(message, chat: chat),
      does: { try await $0.sendScheduledMessageNow(message, in: chat) }),
    .init(
      M.CancelScheduledMessage(message, chat: chat),
      does: { try await $0.cancelScheduledMessage(message, in: chat) }),
    // Messages
    .init(
      M.EditMessage(
        message, chat: chat, partIndex: 2, newText: "edited", formatting: editFormatting,
        backwardCompatibilityText: "Edited to"
      ),
      does: {
        try await $0.editMessage(
          message, in: chat, partIndex: 2, newText: "edited", formatting: editFormatting,
          backwardCompatibilityText: "Edited to"
        )
      }),
    .init(
      M.UnsendMessage(message, chat: chat, partIndex: 3),
      does: { try await $0.unsendMessage(message, in: chat, partIndex: 3) }),
    .init(
      M.DeleteMessage(message, chat: chat), does: { try await $0.deleteMessage(message, in: chat) }),
    .init(
      M.NotifyAnyways(message, chat: chat), does: { try await $0.notifyAnyways(message, in: chat) }),
    .init(
      M.BalloonBundleMediaPath(message),
      returns: { try await $0.balloonBundleMediaPath(for: message) }),
    // Chats
    .init(
      M.CreateChat(
        addresses: [Sample.address, Sample.phone], service: "SMS", message: "BB test hi"),
      returns: {
        try await $0.createChat(
          addresses: [Sample.address, Sample.phone], service: "SMS", message: "BB test hi")
      }),
    .init(
      M.CreateChat(addresses: [Sample.address], service: "iMessage", message: nil),
      returns: {
        try await $0.createChat(addresses: [Sample.address], service: "iMessage", message: nil)
      }),
    .init(M.DeleteChat(chat), does: { try await $0.deleteChat(chat) }),
    .init(M.LeaveChat(chat), does: { try await $0.leaveChat(chat) }),
    .init(
      M.SetDisplayName(chat, name: "A name"),
      does: { try await $0.setDisplayName(chat: chat, to: "A name") }),
    .init(
      M.UpdateGroupPhoto(chat, imagePath: file),
      does: { try await $0.updateGroupPhoto(chat: chat, imagePath: file) }),
    .init(
      M.AddParticipant(Sample.phone, chat: chat),
      does: { try await $0.addParticipant(Sample.phone, to: chat) }),
    .init(
      M.RemoveParticipant(Sample.phone, chat: chat),
      does: { try await $0.removeParticipant(Sample.phone, from: chat) }),
    .init(
      M.UpdateChatPinned(chat, pinned: true),
      does: { try await $0.setPinned(chat: chat, pinned: true) }),
    .init(M.GetPinnedChats(), returns: { try await $0.pinnedChats() }),
    .init(M.RefetchChatBackground(chat), does: { try await $0.refetchChatBackground(chat: chat) }),
    // Muting
    .init(M.GetChatMute(chat), returns: { try await $0.muteState(chat: chat) }),
    .init(muteUntil, returns: { try await $0.setMute(muteUntil) }),
    .init(muteIndefinitely, returns: { try await $0.setMute(muteIndefinitely) }),
    .init(
      M.UnmuteChat(chat, syncToPairedDevice: false),
      returns: { try await $0.unmute(chat: chat, syncToPairedDevice: false) }),
    // Filtering
    .init(M.ClearChatHistory(chat), returns: { try await $0.clearChatHistory(chat) }),
    .init(M.GetChatFilter(chat), returns: { try await $0.chatFilterState(chat: chat) }),
    .init(M.GetChatPresentation(chat), returns: { try await $0.chatPresentationState(chat: chat) }),
    .init(
      M.MarkSenderKnown(chat, saveInContacts: true),
      returns: { try await $0.markSenderKnown(chat: chat, saveInContacts: true) }),
    .init(M.MarkChatSpam(spam), returns: { try await $0.markChatAsSpam(spam) }),
    .init(M.ReportChatJunk(junk), returns: { try await $0.reportChatAsJunk(junk) }),
    .init(
      M.SetChatFilter(chat, category: 3),
      returns: { try await $0.setChatFilter(chat: chat, category: 3) }),
    // Presence
    .init(M.StartTyping(chat), does: { try await $0.startTyping(chat: chat) }),
    .init(M.StopTyping(chat), does: { try await $0.stopTyping(chat: chat) }),
    .init(M.CheckTypingStatus(chat), returns: { try await $0.checkTypingStatus(chat: chat) }),
    .init(M.MarkChatRead(chat), does: { try await $0.markRead(chat: chat) }),
    .init(M.MarkChatUnread(chat), does: { try await $0.markUnread(chat: chat) }),
    // Handles and the account
    .init(
      M.CheckIMessageAvailability(address: Sample.address),
      returns: { try await $0.checkIMessageAvailability(address: Sample.address) }),
    .init(
      M.CheckFaceTimeAvailability(address: Sample.phone),
      returns: { try await $0.checkFaceTimeAvailability(address: Sample.phone) }),
    .init(
      M.CheckFocusStatus(address: Sample.address),
      returns: { try await $0.checkFocusStatus(address: Sample.address) }),
    .init(M.GetAccountInfo(), returns: { try await $0.accountInfo() }),
    .init(
      M.GetNicknameInfo(address: Sample.address),
      returns: { try await $0.nicknameInfo(for: Sample.address) }),
    .init(M.GetNicknameInfo(address: nil), returns: { try await $0.nicknameInfo(for: nil) }),
    .init(
      M.ShouldOfferNicknameSharing(chat),
      returns: { try await $0.shouldOfferNicknameSharing(chat: chat) }),
    .init(M.ShareNickname(chat), does: { try await $0.shareNickname(chat: chat) }),
    .init(M.DenyNickname(chat), does: { try await $0.denyNickname(chat: chat) }),
    .init(
      M.ModifyActiveAlias(Sample.address), does: { try await $0.modifyActiveAlias(Sample.address) }),
    .init(M.GetCloudSyncState(), returns: { try await $0.cloudSyncState() }),
    .init(M.StartCloudSync(), returns: { try await $0.startCloudSync() }),
    // Attachments
    .init(
      M.DownloadPurgedAttachment(guid: "attachment-guid"),
      returns: { try await $0.downloadPurgedAttachment(guid: "attachment-guid") }),
    // FindMy
    .init(M.GetFindMyStatus(), returns: { try await $0.findMyStatus() }),
    .init(M.GetFindMyFriends(), returns: { try await $0.findMyFriends() }),
    .init(M.RefreshFindMyFriends(), returns: { try await $0.refreshFindMyFriends() }),
    .init(
      M.RefreshFindMyLocation(address: Sample.phone),
      returns: { try await $0.refreshFindMyLocation(handle: Sample.phone) }),
    .init(
      M.RequestFindMyLocationShare(address: Sample.phone),
      does: { try await $0.requestFindMyLocationShare(handle: Sample.phone) }),
    .init(share, does: { try await $0.startSharingFindMyLocation(share) }),
    .init(
      M.StopSharingFindMyLocation(chat, address: Sample.address),
      does: { try await $0.stopSharingFindMyLocation(chat: chat, address: Sample.address) }),
    .init(
      M.StopSharingFindMyLocation(chat, address: nil),
      does: { try await $0.stopSharingFindMyLocation(chat: chat, address: nil) }),
  ]
}

func faceTimeCases() -> [RoundTripCase] {
  typealias F = FaceTimeHelper
  let dial = FaceTimeStartRequest(addresses: [Sample.phone], video: false)
  return [
    .init(
      F.GenerateLink(.newConversation(invitedAddresses: [])),
      returns: { try await $0.generateFaceTimeLink(invitedAddresses: []) }),
    .init(
      F.GenerateLink(.newConversation(invitedAddresses: [Sample.address, Sample.phone])),
      returns: {
        try await $0.generateFaceTimeLink(invitedAddresses: [Sample.address, Sample.phone])
      }),
    .init(
      F.GenerateLink(.call(uuid: "call-uuid")),
      returns: { try await $0.generateFaceTimeLinkForCall(callUUID: "call-uuid") }),
    .init(dial, returns: { try await $0.dialFaceTime(dial) }),
    .init(
      F.AnswerCall(callUUID: "call-uuid"),
      does: { try await $0.answerFaceTimeCall(callUUID: "call-uuid") }),
    .init(
      F.LeaveCall(callUUID: "call-uuid"),
      does: { try await $0.leaveFaceTimeCall(callUUID: "call-uuid") }),
    .init(
      F.AdmitPendingMember(conversationUUID: "conversation", handle: Sample.phone),
      does: {
        try await $0.admitFaceTimeParticipant(
          conversationUUID: "conversation", handle: Sample.phone)
      }),
    .init(
      F.Members(conversationUUID: "conversation"),
      returns: { try await $0.faceTimeMembers(conversationUUID: "conversation") }),
    .init(
      F.SilenceCall(callUUID: "call-uuid"),
      returns: {
        let state = try await $0.silenceFaceTimeCall(callUUID: "call-uuid")
        return FaceTimeSilenceState(muted: state.muted, sendingVideo: state.sendingVideo)
      }),
    .init(F.ActiveCalls(), returns: { try await $0.faceTimeActiveCalls() }),
    .init(
      F.CallStatus(callUUID: "call-uuid"),
      returns: { try await $0.faceTimeCallStatus(callUUID: "call-uuid") }),
    .init(F.Windows(), returns: { try await $0.faceTimeWindows() }),
    .init(F.DismissAlert(), returns: { try await $0.dismissFaceTimeAlert() }),
    .init(
      F.Debug(conversationUUID: "conversation"),
      returns: { try await $0.faceTimeDebugState(conversationUUID: "conversation") }),
    .init(
      F.InvalidateLinks(urls: nil), returns: { try await $0.invalidateFaceTimeLinks(urls: nil) }),
    .init(
      F.InvalidateLinks(urls: [Sample.link.url]),
      returns: { try await $0.invalidateFaceTimeLinks(urls: [Sample.link.url]) }),
  ]
}

// MARK: - Harness

/// Holds every heartbeat until opened: a helper whose main thread is busy, without blocking
/// one.
private actor HeartbeatGate {
  private var isOpen = false
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func wait() async {
    guard !isOpen else { return }
    await withCheckedContinuation { waiting.append($0) }
  }

  func open() {
    isOpen = true
    for continuation in waiting { continuation.resume() }
    waiting.removeAll()
  }
}

/// A real transport and a real helper socket client whose dispatch reaches `dispatch`.
func withRecordingHelper(
  registeringAs host: HelperHost,
  capabilities: [String: Bool] = [:],
  missingSelectors: @escaping @Sendable () -> HelperMissingSelectorReport = {
    HelperMissingSelectorReport(selectors: [])
  },
  liveness: HelperLiveness = .standard,
  dispatch: @escaping HelperSocketClient.Dispatch,
  body: (PrivateAPIClient, SocketTransport) async throws -> Void
) async throws {
  let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
  let path = NSTemporaryDirectory() + "bb-rq-\(UUID().uuidString.prefix(8)).sock"
  // Permissive: the test binary is ad-hoc signed; what is under test is the request shape.
  let transport = SocketTransport(
    socketPath: path, validator: PermissivePeerValidator(), group: group, liveness: liveness)
  try await transport.start()
  let helper = HelperSocketClient(
    socketPath: path, host: host, capabilities: { capabilities },
    missingSelectors: missingSelectors, dispatch: dispatch,
    describeError: { HelperDispatch.describe($0) })
  helper.start()
  let cleanUp = {
    helper.stop()
    await transport.stop()
    try? await group.shutdownGracefully()
  }
  try await waitForHelper(on: transport, cleanUp: cleanUp)
  do {
    try await body(PrivateAPIClient(transport: transport), transport)
  } catch {
    await cleanUp()
    throw error
  }
  await cleanUp()
}

/// A file the client can see exists, for the sends it checks before asking the helper.
private func scratchFile() throws -> String {
  let path = NSTemporaryDirectory() + "bb-rq-\(UUID().uuidString.prefix(8)).png"
  try Data([0x89, 0x50, 0x4E]).write(to: URL(fileURLWithPath: path))
  return path
}

/// Runs each case and checks the bridge saw its request once and the client got the
/// bridge's answer back.
private func check(
  _ cases: [RoundTripCase], on client: PrivateAPIClient,
  received: @escaping @Sendable () async -> [Recorded]
) async throws {
  for testCase in cases {
    let name = testCase.expected.actionName
    let before = await received().count
    let returned = try await testCase.call(client)
    let after = await received()
    #expect(after.count == before + 1, "\(name) did not reach the bridge once")
    guard let last = after.last else { continue }
    #expect(testCase.expected.isSame(as: last.request), "\(name) arrived as something else")
    #expect(
      testCase.sameReply(returned, last.reply),
      "\(name): the client returned \(returned), the bridge answered \(last.reply)")
  }
}

// MARK: - Tests

@Suite("Helper requests arrive as sent, and replies return as answered", .serialized)
struct HelperRequestRoundTripTests {

  @Test("Every Messages action reaches the bridge as sent and returns what the bridge answered")
  func everyMessagesRequestRoundTrips() async throws {
    let file = try scratchFile()
    defer { try? FileManager.default.removeItem(atPath: file) }
    let bridge = RecordingMessagesBridge()
    let cases = messagesCases(file: file)
    try await withRecordingHelper(
      registeringAs: HelperHost.messages,
      dispatch: { try await HelperDispatch.perform($0, on: bridge) },
      body: { client, _ in
        try await check(cases, on: client) { await bridge.received }
      })
    // Every action but the liveness probe, which reaches no bridge, has a case above.
    let covered = Set(cases.map(\.expected.actionName))
    let missing = Set(MessagesHelperAction.allCases.map(\.rawValue)).subtracting(covered)
      .subtracting([MessagesHelperAction.heartbeat.rawValue])
    #expect(missing.isEmpty, "actions with no round-trip case: \(missing.sorted())")
  }

  @Test("Every FaceTime action reaches the bridge as sent and returns what the bridge answered")
  func everyFaceTimeRequestRoundTrips() async throws {
    let bridge = RecordingFaceTimeBridge()
    let cases = faceTimeCases()
    try await withRecordingHelper(
      registeringAs: HelperHost.faceTime,
      dispatch: { try await FaceTimeDispatch.perform($0, on: bridge) },
      body: { client, _ in
        try await check(cases, on: client) { await bridge.received }
      })
    let covered = Set(cases.map(\.expected.actionName))
    let missing = Set(FaceTimeHelperAction.allCases.map(\.rawValue)).subtracting(covered)
      .subtracting([FaceTimeHelperAction.heartbeat.rawValue])
    #expect(missing.isEmpty, "actions with no round-trip case: \(missing.sorted())")
  }

  /// The dispatch switch names a request type per action; a line naming the wrong one would
  /// decode the request as a different action.
  @Test("Each dispatch line handles the action it is listed under")
  @MainActor
  func everyRouteMatchesItsAction() {
    for action in MessagesHelperAction.allCases {
      #expect(
        HelperDispatch.route(for: action, on: RecordingMessagesBridge()).action == action.rawValue)
    }
    for action in FaceTimeHelperAction.allCases {
      #expect(
        FaceTimeDispatch.route(for: action, on: RecordingFaceTimeBridge()).action
          == action.rawValue)
    }
  }

  /// The encoding and the decoding sit side by side, so this is the check that they agree
  /// for every request without a socket in between.
  @Test("Every request decodes from its own encoding")
  func everyRequestDecodesFromItsWire() throws {
    let requests: [any HelperRequest] =
      messagesCases(file: "/tmp/x").map(\.expected) + faceTimeCases().map(\.expected) + [
        MessagesHelper.Heartbeat(), FaceTimeHelper.Heartbeat(),
      ]
    for request in requests {
      #expect(try request.isSame(as: request.decodedFromItsWire()), "\(request.actionName)")
    }
  }

  /// The registration is the one channel out of the helper known to work, so the
  /// capabilities it found ride it, and the client hands them to the gates.
  @Test("What the helper resolved at registration reaches the client")
  func capabilitiesReachTheClient() async throws {
    let bridge = RecordingMessagesBridge()
    try await withRecordingHelper(
      registeringAs: HelperHost.messages,
      capabilities: ["polls": false, "send-later": true, "no-such-capability": true],
      dispatch: { try await HelperDispatch.perform($0, on: bridge) },
      body: { client, _ in
        let report = try #require(await client.reportedCapabilities(of: HelperHost.messages))
        #expect(report[.polls] == false)
        #expect(report[.sendLater] == true)
        // Not checked is not the same as missing: the gate falls back to the version table.
        #expect(report[.emojiReactions] == nil)
        #expect(await client.reportedCapabilities(of: HelperHost.faceTime) == nil)
      })
  }

  /// A read that met a selector this macOS lacks answers its default inside the helper; the
  /// registration is what carries the miss out, so the server can log it and a screen show it.
  @Test("What the helper could not read before registering reaches the transport")
  func missingSelectorsRideTheRegistration() async throws {
    let bridge = RecordingMessagesBridge()
    let log = MissingSelectorLog()
    log.record(HelperMissingSelector(className: "IMChat", selector: "bbRenamedGetter"))
    log.record(HelperMissingSelector(className: "IMBBAbsentClass", selector: nil))
    try await withRecordingHelper(
      registeringAs: HelperHost.messages,
      missingSelectors: { log.report },
      dispatch: { try await HelperDispatch.perform($0, on: bridge) },
      body: { _, transport in
        let report = try #require(await transport.missingSelectors[HelperHost.messages])
        #expect(report == log.report)
        #expect(report.selectors.contains { $0.selector == nil })
      })
  }

  /// Most misses are met after registration, by the request that reads the field, so the
  /// heartbeat reply carries the list again and the transport announces what is new.
  @Test("A selector met after registering reaches the transport on the next heartbeat")
  func missingSelectorsRideTheHeartbeat() async throws {
    let bridge = RecordingMessagesBridge()
    let log = MissingSelectorLog()
    try await withRecordingHelper(
      registeringAs: HelperHost.messages,
      missingSelectors: { log.report },
      liveness: HelperLiveness(interval: .milliseconds(50), timeout: .seconds(2)),
      dispatch: { request in
        // The dispatch's own heartbeat answers from the process-wide record; this one
        // answers from the test's, so nothing another test recorded leaks in.
        if request.action == MessagesHelperAction.heartbeat.rawValue {
          return log.heartbeat.wire
        }
        return try await HelperDispatch.perform(request, on: bridge)
      },
      body: { _, transport in
        let events = await transport.events
        #expect(await transport.missingSelectors.isEmpty)
        log.record(HelperMissingSelector(className: "IMFMFSession", selector: "bbMoved"))
        try await waitUntil("the heartbeat to carry the miss") {
          await transport.missingSelectors[HelperHost.messages]?.isEmpty == false
        }
        let announced = try await withTimeout(.seconds(5)) { () -> [HelperMissingSelector]? in
          for await event in events {
            if case .helperSelectorsMissing(let process, let selectors) = event,
              process == HelperHost.messages
            {
              return selectors
            }
          }
          return nil
        }
        #expect(
          announced == [HelperMissingSelector(className: "IMFMFSession", selector: "bbMoved")])
        // Still reachable, so a heartbeat that carries a payload is still an answer.
        #expect(await transport.isConnected(to: HelperHost.messages))
      })
  }

  /// The real dispatch's heartbeat answers from the process-wide record.
  @Test("Both helpers answer a heartbeat with the process-wide record")
  @MainActor
  func dispatchHeartbeatCarriesTheRecord() async throws {
    // A miss of this test's own, so the record is not empty whatever ran before.
    _ = IMCoreRuntime.readBool(NSObject(), "bbHeartbeatProbe")
    let expected = IMCoreRuntime.missingSelectors.heartbeat
    #expect(!expected.missingSelectors.isEmpty)
    let messages = try await HelperDispatch.perform(
      HelperProtocol.Request(
        action: MessagesHelperAction.heartbeat.rawValue, transactionId: "t", data: nil),
      on: RecordingMessagesBridge())
    let faceTime = try await FaceTimeDispatch.perform(
      HelperProtocol.Request(
        action: FaceTimeHelperAction.heartbeat.rawValue, transactionId: "t", data: nil),
      on: RecordingFaceTimeBridge())
    #expect(try MessagesHelper.Heartbeat.reply(from: messages.json) == expected)
    #expect(try FaceTimeHelper.Heartbeat.reply(from: faceTime.json) == expected)
  }

  /// The Messages helper's own probe answers from the runtime it is in. In this process
  /// IMCore may or may not be loaded, so what is pinned is the probe's logic against
  /// classes that are always here, and that every capability gets an answer.
  @Test("The capability probe looks names up and never answers for what a lookup cannot see")
  func probeAnswersFromTheRuntime() {
    #expect(HelperCapabilityProbe.resolves(.classExists("NSObject")) == true)
    #expect(HelperCapabilityProbe.resolves(.classExists("BBNoSuchClass")) == false)
    #expect(
      HelperCapabilityProbe.resolves(.selectorExists("count", onClass: "NSArray")) == true)
    #expect(
      HelperCapabilityProbe.resolves(
        .anySelectorExists(["bbNoSuchSelector", "count"], onClass: "NSArray")) == true)
    #expect(
      HelperCapabilityProbe.resolves(.selectorExists("count", onClass: "BBNoSuchClass"))
        == false)
    #expect(HelperCapabilityProbe.resolves(.notVisibleInHeaders(reason: "x")) == nil)
    #expect(
      Set(HelperCapabilityProbe.report().keys) == Set(HelperCapability.allCases.map(\.rawValue)))
  }

  /// A helper whose main thread has stopped is noticed by the probe, once: it stops counting
  /// as connected and a request to it is refused at once rather than waiting out its budget.
  /// Any reply brings it back.
  @Test("A helper that stops answering is refused at once, and restored when it answers")
  func unansweringHelperIsDetectedOnce() async throws {
    let bridge = RecordingMessagesBridge()
    let heartbeats = HeartbeatGate()
    try await withRecordingHelper(
      registeringAs: HelperHost.messages,
      liveness: HelperLiveness(interval: .milliseconds(50), timeout: .milliseconds(200)),
      dispatch: { request in
        if request.action == MessagesHelperAction.heartbeat.rawValue {
          await heartbeats.wait()
        }
        return try await HelperDispatch.perform(request, on: bridge)
      },
      body: { client, transport in
        try await waitUntil("the probe to notice the helper is not answering") {
          await !transport.isConnected(to: HelperHost.messages)
        }
        // Refused straight away: a request routed there would wait for a reply that cannot
        // come while the main thread is stopped.
        let started = ContinuousClock.now
        await #expect(throws: PrivateAPIError.notConnected) {
          _ = try await client.pinnedChats()
        }
        // A request routed to the stopped helper waits out its whole budget on any Mac.
        #expect(ContinuousClock.now - started < HelperActionBudget.read.duration)

        await heartbeats.open()
        try await waitUntil("the helper to be counted again once it answers") {
          await transport.isConnected(to: HelperHost.messages)
        }
        #expect(try await client.pinnedChats() == [Sample.chat, Sample.direct])
      })
  }

  @Test("A request missing a required field names the request and the field")
  func missingFieldIsNamed() {
    #expect(
      throws: PrivateAPIError.protocolMismatch("the edit-message request has no 'messageGuid'")
    ) {
      try MessagesHelper.EditMessage(payload: ["chatGuid": .string("x")])
    }
  }

  /// A reply is the codec's or nothing: a field the reply type requires and the helper did
  /// not send is a mismatch naming the reply and the field, never a default.
  @Test("A reply missing a required field names the reply and the field")
  func missingReplyFieldIsNamed() {
    #expect(
      throws: PrivateAPIError.protocolMismatch("the send-message reply has no 'chatGuid'")
    ) {
      try MessagesHelper.SendMessage.reply(from: .object(["identifier": .string("guid")]))
    }
  }
}
