//  PrivateAPIClient+Account
//  The small roles that ask Messages about one thing: an address (`HandleAvailability`),
//  the signed-in account and its nickname (`AccountAccess`), or one purged attachment
//  (`AttachmentAccess`).
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: HandleAvailability {

  package func checkIMessageAvailability(address: String) async throws -> Bool {
    try await perform(MessagesHelper.CheckIMessageAvailability(address: address)).available
  }

  package func checkFaceTimeAvailability(address: String) async throws -> Bool {
    try await perform(MessagesHelper.CheckFaceTimeAvailability(address: address)).available
  }

  package func checkFocusStatus(address: String) async throws -> String {
    try await perform(MessagesHelper.CheckFocusStatus(address: address)).status
  }
}

extension PrivateAPIClient: AccountAccess {

  package func accountInfo() async throws -> AccountInfo {
    try await perform(MessagesHelper.GetAccountInfo())
  }

  /// The card is reported under the address it was asked for, which is how a client keys it.
  package func nicknameInfo(for address: String?) async throws -> NicknameInfo {
    let info = try await perform(MessagesHelper.GetNicknameInfo(address: address))
    return NicknameInfo(
      handle: address ?? info.handle, name: info.name,
      hasSharedNickname: info.hasSharedNickname, avatarPath: info.avatarPath)
  }

  package func shouldOfferNicknameSharing(chat: ChatIdentifier) async throws -> Bool {
    try await perform(MessagesHelper.ShouldOfferNicknameSharing(chat)).shouldOffer
  }

  package func shareNickname(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.ShareNickname(chat))
  }

  package func denyNickname(chat: ChatIdentifier) async throws {
    try await perform(MessagesHelper.DenyNickname(chat))
  }

  package func modifyActiveAlias(_ alias: String) async throws {
    try await perform(MessagesHelper.ModifyActiveAlias(alias))
  }

  package func cloudSyncState() async throws -> CloudSyncState {
    try await perform(MessagesHelper.GetCloudSyncState())
  }

  package func startCloudSync() async throws -> CloudSyncState {
    try await perform(MessagesHelper.StartCloudSync())
  }
}

extension PrivateAPIClient: AttachmentAccess {

  package func downloadPurgedAttachment(guid: String) async throws -> String {
    try await perform(MessagesHelper.DownloadPurgedAttachment(guid: guid)).path
  }
}
