//  PrivateAPIClient+FindMy
//  The `FindMyAccess` role: friends' locations and location sharing, through the Messages
//  helper.
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: FindMyAccess {

  // The helper answers in the contract's vocabulary, not IMCore's: the narrowing happens
  // inside Messages.app, so a DSID never crosses this socket in the first place. Each reply
  // is decoded by the contract's codec, the same one that encoded it.

  package func findMyStatus() async throws -> FindMyStatus {
    try await perform(MessagesHelper.GetFindMyStatus())
  }

  /// An entry with an empty handle is not a friend: it can never be looked up or refreshed,
  /// so it is left out rather than stored.
  package func findMyFriends() async throws -> [FindMyFriend] {
    try await perform(MessagesHelper.GetFindMyFriends()).friends.filter { !$0.handle.isEmpty }
  }

  package func refreshFindMyFriends() async throws -> [FindMyFriend] {
    try await perform(MessagesHelper.RefreshFindMyFriends()).friends.filter { !$0.handle.isEmpty }
  }

  package func refreshFindMyLocation(handle: String) async throws -> FindMyFriend {
    try await perform(MessagesHelper.RefreshFindMyLocation(address: handle)).friend
  }

  package func requestFindMyLocationShare(handle: String) async throws {
    try await perform(MessagesHelper.RequestFindMyLocationShare(address: handle))
  }

  package func startSharingFindMyLocation(_ request: FindMyShareRequest) async throws {
    try await perform(request)
  }

  package func stopSharingFindMyLocation(chat: ChatIdentifier, address: String?) async throws {
    try await perform(MessagesHelper.StopSharingFindMyLocation(chat, address: address))
  }
}
