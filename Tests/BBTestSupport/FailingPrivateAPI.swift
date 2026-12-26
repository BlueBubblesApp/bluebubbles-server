//  FailingPrivateAPI
//  A helper that refuses everything, so the interfaces layer can be driven without one.
//
//  `PrivateAPI` has sixty-eight members and no default implementations, which is why nothing
//  in this package had a fake for it and why every Private-API path went untested. It is
//  cheaper than it looks: every member is `async throws`, so every body here is `throw error`
//  and NO return value has to be constructed: not one `ChatMuteState`, not one
//  `FaceTimeCall`. That is the whole trick, and it is what makes exhaustive coverage of
//  `ChatInterface`'s twenty-three operations a loop rather than twenty-three fixtures.
//
//  Deliberately not selective: an operation that forgets to route through `throughMessages`
//  fails the test that walks all of them, which is the failure mode a hand-picked stub would
//  miss.

import BBPrivateAPIContract
import Foundation

package struct FailingPrivateAPI: PrivateAPI {

  /// What every call throws. `PrivateAPIError` is what the real client raises, so this is the
  /// error the translation actually has to cope with.
  package let error: any Error

  /// The mutating operations, allowed to SUCCEED and to have a side effect.
  ///
  /// `edit`, `unsend` and `notify` wait for a column on an existing row to move, so testing
  /// that wait needs a helper that both returns and changes something. Closures on this
  /// double rather than a second, succeeding conformance to a sixty-eight-member protocol:
  /// the alternative is another file of `throw error` lines that has to be kept in step with
  /// this one.
  /// The edits are handed the formatting they were asked for, so a test can hold that a
  /// request's `textFormatting` reached the helper.
  package var onEdit: (@Sendable ([FormattedRange]) async throws -> Void)?
  package var onEditScheduled: (@Sendable ([FormattedRange]) async throws -> Void)?
  package var onUnsend: (@Sendable () async throws -> Void)?
  package var onNotify: (@Sendable () async throws -> Void)?

  /// The two FaceTime call operations the cleanup sweep drives, for the same reason.
  ///
  /// `FaceTimeCleanup` has to be exercised with a helper that REPORTS a call and then either
  /// leaves it or refuses, which is the difference between "the Mac left the call" and "the
  /// Mac says it left the call". Default nil keeps the refuse-everything behavior.
  package var onActiveCalls: (@Sendable () async throws -> [FaceTimeCall])?
  package var onLeaveCall: (@Sendable (String) async throws -> Void)?
  /// The roster the hand-off watcher reads, and the alert sweep the cleanup starts with,
  /// for the same reason: whether the Mac CLAIMS to have left has to be tested against a
  /// helper that answers the read and refuses the leave, and the other way round.
  package var onFaceTimeMembers: (@Sendable (String) async throws -> [FaceTimeMember])?
  /// The status the hand-off watcher checks first, so a call that ends mid-hand-off can be
  /// told apart from one whose status could not be read.
  package var onFaceTimeCallStatus: (@Sendable (String) async throws -> FaceTimeCallStatus)?
  package var onDismissFaceTimeAlert: (@Sendable () async throws -> Int)?
  package var onInvalidateFaceTimeLinks: (@Sendable ([String]?) async throws -> [String])?

  /// The five READ operations the fixture replay needs to answer rather than refuse.
  ///
  /// Same trick as the three above, and the same reason: the alternative is a second
  /// conformance to a sixty-eight-member protocol. These five are what
  /// `ReplayServer` sets, because they are the helper-backed routes the recorded corpus
  /// captured a 200 for — `icloud/account`, `icloud/contact`, both
  /// `handle/availability/*`, and `chat/:guid/share-contact-status`. Without them those
  /// responses were never compared to anything and two of them had drifted.
  ///
  /// Left nil for the helper routes the reference itself answered with a 500: making those
  /// succeed here would invent a difference rather than find one.
  package var onAccountInfo: (@Sendable () async throws -> AccountInfo)?
  package var onNicknameInfo: (@Sendable (String?) async throws -> NicknameInfo)?
  package var onIMessageAvailability: (@Sendable (String) async throws -> Bool)?
  package var onFaceTimeAvailability: (@Sendable (String) async throws -> Bool)?
  package var onShouldOfferNicknameSharing: (@Sendable (ChatIdentifier) async throws -> Bool)?

  /// A create that SUCCEEDS, answering with the identifiers the helper names, so the wait
  /// that turns them into a chat row can be driven against a real `chat.db`.
  package var onCreateChat: (@Sendable ([String], String?) async throws -> NewChat)?
  /// A group photo update, observed as Messages would receive it (staged inside Messages' container).
  package var onUpdateGroupPhoto: (@Sendable (ChatIdentifier, String) async throws -> Void)?

  /// An attachment send, observed as Messages would receive it. The file is the copy staged
  /// for Messages, which is the only one left once the send ends, so a test that needs to
  /// know what was sent (its name, its bytes) reads it here. Nil refuses, as every other
  /// call does.
  /// A text send that succeeds, for the same reason.
  package var onSendMessage: (@Sendable (SendMessageRequest) async throws -> SentMessage)?

  package var onSendAttachment: (@Sendable (SendAttachmentRequest) async throws -> SentMessage)?

  /// A sticker send that SUCCEEDS, answering with the row the helper says it wrote, so what
  /// the interface does with a sent sticker can be driven against a real `chat.db`.
  package var onSendSticker: (@Sendable (SendStickerRequest) async throws -> SentMessage)?

  /// The typing read, answering for the chat it was asked about, so a test can see which
  /// GUID reached the helper as well as what the route made of the answer.
  package var onCheckTypingStatus: (@Sendable (ChatIdentifier) async throws -> Bool)?
  /// Declining to share the contact card, allowed to succeed, with the chat it was given.
  package var onDenyNickname: (@Sendable (ChatIdentifier) async throws -> Void)?

  /// A media lookup that ANSWERS, including with nil for a message whose plugin made none.
  package var onBalloonBundleMediaPath: (@Sendable (MessageGUID) async throws -> String?)?

  /// The void operations a caller may allow to SUCCEED instead of throwing.
  ///
  /// One enum and a set rather than eleven more closures: these operations return nothing,
  /// so there is no value for a closure to build and the only thing a caller is expressing
  /// is "let this one through". The closures above exist because their operations have to
  /// produce something or have a side effect; these do not.
  package enum VoidOperation: String, Sendable, CaseIterable {
    case markRead
    case markUnread
    case startTyping
    case stopTyping
    case deleteChat
    case leaveChat
    case setDisplayName
    case updateGroupPhoto
    case addParticipant
    case removeParticipant
    case shareNickname
    case denyNickname
    case modifyActiveAlias
  }

  /// Which of those are allowed through. **Empty by default, and that is the contract:**
  /// this double refuses everything unless a test says otherwise, so adding this changes no
  /// existing behavior anywhere. A double that succeeded by default would turn the
  /// `throughMessages` coverage suite — which drives every operation and expects a
  /// translated failure — into a suite that proves nothing.
  package var succeeding: Set<VoidOperation> = []

  /// The app-balloon send, allowed to SUCCEED as this GUID. Nil by default, which refuses
  /// it like everything else, for the reason `succeeding` gives.
  ///
  /// So a test can follow a send past the helper to what the interface does with the row:
  /// the reply's `appPayload` and the `new-message` that carries the client's `tempGuid`.
  /// The GUID has to name a row the test's database holds, or hydration finds nothing.
  package var sentAppMessage: MessageGUID?
  /// Sees the request an app send hands the helper, so a test can check what the interface
  /// put on it (the session's first message, the archive) rather than only that it sent.
  package var onAppMessage: (@Sendable (SendAppMessageRequest) -> Void)?

  package init(error: any Error = PrivateAPIError.rejectedByMessages(reason: "Messages said no")) {
    self.error = error
  }

  /// Throws unless the caller allowed this operation through.
  private func attempt(_ operation: VoidOperation) throws {
    guard succeeding.contains(operation) else { throw error }
  }

  /// The helpers this double reports as registered. Both by default, so a caller that gates
  /// on connectedness proceeds and reaches the failure: a fake that reported itself
  /// disconnected would test the gate instead of the translation. A test of the gate itself
  /// narrows it, to FaceTime alone for instance.
  package var connectedHosts: Set<HelperHost> = [HelperHost.messages, HelperHost.faceTime]

  package func isConnected(to host: HelperHost) async -> Bool { connectedHosts.contains(host) }

  /// What the Messages helper "reported" at registration. Nil by default: no report, so
  /// every gate reads the version table, which is what each existing test was written for.
  ///
  /// A walk that has to REACH the helper on every operation sets
  /// `HelperCapabilityReport.everyCapabilityResolved`: with no report, a version gate answers
  /// from the release running the tests, and on a release below a feature's minimum the walk
  /// meets the gate's refusal instead of the helper's.
  package var capabilities: HelperCapabilityReport?

  package func reportedCapabilities(of host: HelperHost) async -> HelperCapabilityReport? {
    host == HelperHost.messages ? capabilities : nil
  }

  package func sendMessage(_ request: SendMessageRequest) async throws -> SentMessage {
    if let onSendMessage { return try await onSendMessage(request) }
    throw error
  }
  package func sendMultipart(_ request: SendMultipartRequest) async throws -> SentMessage {
    throw error
  }
  package func sendAttachment(_ request: SendAttachmentRequest) async throws -> SentMessage {
    if let onSendAttachment { return try await onSendAttachment(request) }
    throw error
  }
  package func sendAppMessage(_ request: SendAppMessageRequest) async throws -> SentMessage {
    guard let sentAppMessage else { throw error }
    onAppMessage?(request)
    return SentMessage(guid: sentAppMessage, chat: request.chat, sentAt: Date())
  }
  package func react(_ request: ReactionRequest) async throws -> SentMessage { throw error }
  package func cancelScheduledMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw error
  }
  package func rescheduleMessage(_ guid: MessageGUID, in chat: ChatIdentifier, to date: Date)
    async throws
  {
    throw error
  }
  package func editScheduledMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange]
  ) async throws {
    guard let onEditScheduled else { throw error }
    try await onEditScheduled(formatting)
  }
  package func sendScheduledMessageNow(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw error
  }
  package func createPoll(_ request: PollCreateRequest) async throws -> SentMessage { throw error }
  package func votePoll(_ request: PollVoteRequest) async throws -> SentMessage { throw error }
  package func updatePoll(_ request: PollUpdateRequest) async throws -> SentMessage { throw error }
  package func sendSticker(_ request: SendStickerRequest) async throws -> SentMessage {
    guard let onSendSticker else { throw error }
    return try await onSendSticker(request)
  }
  package func saveSticker(_ request: SaveStickerRequest) async throws -> SavedSticker {
    throw error
  }
  package func removeStickers(identifiers: [String]) async throws {
    throw error
  }
  package func editMessage(
    _ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int, newText: String,
    formatting: [FormattedRange], backwardCompatibilityText: String
  ) async throws {
    guard let onEdit else { throw error }
    try await onEdit(formatting)
  }
  package func unsendMessage(_ guid: MessageGUID, in chat: ChatIdentifier, partIndex: Int)
    async throws
  {
    guard let onUnsend else { throw error }
    try await onUnsend()
  }
  package func deleteMessage(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    throw error
  }
  package func notifyAnyways(_ guid: MessageGUID, in chat: ChatIdentifier) async throws {
    guard let onNotify else { throw error }
    try await onNotify()
  }
  package func balloonBundleMediaPath(for guid: MessageGUID) async throws -> String? {
    guard let onBalloonBundleMediaPath else { throw error }
    return try await onBalloonBundleMediaPath(guid)
  }
  package func createChat(addresses: [String], service: String, message: String?) async throws
    -> NewChat
  {
    guard let onCreateChat else { throw error }
    return try await onCreateChat(addresses, message)
  }
  package func deleteChat(_ chat: ChatIdentifier) async throws { try attempt(.deleteChat) }
  package func leaveChat(_ chat: ChatIdentifier) async throws { try attempt(.leaveChat) }
  package func setDisplayName(chat: ChatIdentifier, to name: String) async throws {
    try attempt(.setDisplayName)
  }
  package func updateGroupPhoto(chat: ChatIdentifier, imagePath: String) async throws {
    if let onUpdateGroupPhoto {
      try await onUpdateGroupPhoto(chat, imagePath)
      return
    }
    try attempt(.updateGroupPhoto)
  }
  package func addParticipant(_ address: String, to chat: ChatIdentifier) async throws {
    try attempt(.addParticipant)
  }
  package func removeParticipant(_ address: String, from chat: ChatIdentifier) async throws {
    try attempt(.removeParticipant)
  }
  package func setPinned(chat: ChatIdentifier, pinned: Bool) async throws { throw error }
  package func muteState(chat: ChatIdentifier) async throws -> ChatMuteState { throw error }
  package func setMute(_ request: ChatMuteRequest) async throws -> ChatMuteState { throw error }
  package func unmute(chat: ChatIdentifier, syncToPairedDevice: Bool) async throws -> ChatMuteState
  {
    throw error
  }
  package func refetchChatBackground(chat: ChatIdentifier) async throws { throw error }
  package func clearChatHistory(_ chat: ChatIdentifier) async throws -> Bool { throw error }
  package func chatFilterState(chat: ChatIdentifier) async throws -> ChatFilterState { throw error }
  package func chatPresentationState(chat: ChatIdentifier) async throws -> ChatPresentationState {
    throw error
  }
  package func markSenderKnown(chat: ChatIdentifier, saveInContacts: Bool) async throws
    -> ChatFilterState
  {
    throw error
  }
  package func markChatAsSpam(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    throw error
  }
  package func reportChatAsJunk(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    throw error
  }
  package func setChatFilter(chat: ChatIdentifier, category: Int) async throws -> ChatFilterState {
    throw error
  }
  package func pinnedChats() async throws -> [ChatIdentifier] { throw error }
  package func startTyping(chat: ChatIdentifier) async throws { try attempt(.startTyping) }
  package func stopTyping(chat: ChatIdentifier) async throws { try attempt(.stopTyping) }
  package func checkTypingStatus(chat: ChatIdentifier) async throws -> Bool {
    try await onCheckTypingStatus?(chat) ?? { throw error }()
  }
  package func markRead(chat: ChatIdentifier) async throws { try attempt(.markRead) }
  package func markUnread(chat: ChatIdentifier) async throws { try attempt(.markUnread) }
  package func checkIMessageAvailability(address: String) async throws -> Bool {
    try await onIMessageAvailability?(address) ?? { throw error }()
  }
  package func checkFaceTimeAvailability(address: String) async throws -> Bool {
    try await onFaceTimeAvailability?(address) ?? { throw error }()
  }
  package func checkFocusStatus(address: String) async throws -> String { throw error }
  package func accountInfo() async throws -> AccountInfo {
    try await onAccountInfo?() ?? { throw error }()
  }
  package func nicknameInfo(for address: String?) async throws -> NicknameInfo {
    try await onNicknameInfo?(address) ?? { throw error }()
  }
  package func shouldOfferNicknameSharing(chat: ChatIdentifier) async throws -> Bool {
    try await onShouldOfferNicknameSharing?(chat) ?? { throw error }()
  }
  package func shareNickname(chat: ChatIdentifier) async throws { try attempt(.shareNickname) }
  package func denyNickname(chat: ChatIdentifier) async throws {
    guard let onDenyNickname else { return try attempt(.denyNickname) }
    try await onDenyNickname(chat)
  }
  package func modifyActiveAlias(_ alias: String) async throws { try attempt(.modifyActiveAlias) }
  package func cloudSyncState() async throws -> CloudSyncState { throw error }
  package func startCloudSync() async throws -> CloudSyncState { throw error }
  package func downloadPurgedAttachment(guid: String) async throws -> String { throw error }
  package func findMyStatus() async throws -> FindMyStatus { throw error }
  package func findMyFriends() async throws -> [FindMyFriend] { throw error }
  package func refreshFindMyFriends() async throws -> [FindMyFriend] { throw error }
  package func refreshFindMyLocation(handle: String) async throws -> FindMyFriend { throw error }
  package func requestFindMyLocationShare(handle: String) async throws { throw error }
  package func startSharingFindMyLocation(_ request: FindMyShareRequest) async throws {
    throw error
  }
  package func stopSharingFindMyLocation(chat: ChatIdentifier, address: String?) async throws {
    throw error
  }
  package func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink {
    throw error
  }
  package func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall {
    throw error
  }
  package func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink {
    throw error
  }
  package func answerFaceTimeCall(callUUID: String) async throws { throw error }
  package func leaveFaceTimeCall(callUUID: String) async throws {
    guard let onLeaveCall else { throw error }
    try await onLeaveCall(callUUID)
  }
  package func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws {
    throw error
  }
  package func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember] {
    guard let onFaceTimeMembers else { throw error }
    return try await onFaceTimeMembers(conversationUUID)
  }
  package func silenceFaceTimeCall(callUUID: String) async throws -> (
    muted: Bool, sendingVideo: Bool
  ) {
    throw error
  }
  package func faceTimeActiveCalls() async throws -> [FaceTimeCall] {
    guard let onActiveCalls else { throw error }
    return try await onActiveCalls()
  }
  package func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus {
    guard let onFaceTimeCallStatus else { throw error }
    return try await onFaceTimeCallStatus(callUUID)
  }
  package func faceTimeWindows() async throws -> [String] { throw error }
  package func dismissFaceTimeAlert() async throws -> Int {
    guard let onDismissFaceTimeAlert else { throw error }
    return try await onDismissFaceTimeAlert()
  }
  package func faceTimeDebugState(conversationUUID: String) async throws -> [String: String] {
    throw error
  }
  package func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String] {
    guard let onInvalidateFaceTimeLinks else { throw error }
    return try await onInvalidateFaceTimeLinks(urls)
  }
}

extension HelperCapabilityReport {
  /// A Messages helper that found every capability it checks, on whatever release runs the
  /// test: what a walk through the failure translation sets so that no version gate stands
  /// between an operation and the refusal under test. The gates themselves are tested for
  /// either answer, with the release injected, in `ChatBackgroundGateTests`,
  /// `ScreenUnknownSendersGateTests`, `SendLaterGateTests` and `OSVersionGateTests`.
  package static let everyCapabilityResolved = HelperCapabilityReport(
    resolved: Dictionary(uniqueKeysWithValues: HelperCapability.allCases.map { ($0, true) }))
}
