//  PrivateAPIClient+FaceTime
//  The `FaceTimeControl` role: links, calls and their members, through the FaceTime
//  helper.
//
//  One slice of `PrivateAPIClient`; the type, its transport and `perform` are in
//  `PrivateAPIClient.swift`, and every request and reply type in the contract.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIClient: FaceTimeControl {

  // Every request here is a `FaceTimeHelperRequest`, which the transport sends to the
  // FaceTime helper by its type. The helper answers in the contract's vocabulary: the
  // narrowing happens in-process.

  package func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink {
    try await perform(
      FaceTimeHelper.GenerateLink(.newConversation(invitedAddresses: invitedAddresses)))
  }

  package func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink {
    try await perform(FaceTimeHelper.GenerateLink(.call(uuid: callUUID)))
  }

  package func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall {
    try await perform(request).call
  }

  package func answerFaceTimeCall(callUUID: String) async throws {
    try await perform(FaceTimeHelper.AnswerCall(callUUID: callUUID))
  }

  package func leaveFaceTimeCall(callUUID: String) async throws {
    try await perform(FaceTimeHelper.LeaveCall(callUUID: callUUID))
  }

  package func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws {
    try await perform(
      FaceTimeHelper.AdmitPendingMember(conversationUUID: conversationUUID, handle: handle))
  }

  package func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember] {
    try await perform(FaceTimeHelper.Members(conversationUUID: conversationUUID)).members
  }

  package func silenceFaceTimeCall(callUUID: String) async throws -> (
    muted: Bool, sendingVideo: Bool
  ) {
    let state = try await perform(FaceTimeHelper.SilenceCall(callUUID: callUUID))
    return (muted: state.muted, sendingVideo: state.sendingVideo)
  }

  /// A call with no UUID cannot be answered, left or linked, so it is not listed.
  package func faceTimeActiveCalls() async throws -> [FaceTimeCall] {
    try await perform(FaceTimeHelper.ActiveCalls()).calls.filter { !$0.callUUID.isEmpty }
  }

  package func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus {
    try await perform(FaceTimeHelper.CallStatus(callUUID: callUUID)).status
  }

  package func faceTimeWindows() async throws -> [String] {
    try await perform(FaceTimeHelper.Windows()).windows
  }

  package func dismissFaceTimeAlert() async throws -> Int {
    try await perform(FaceTimeHelper.DismissAlert()).dismissed
  }

  package func faceTimeDebugState(conversationUUID: String) async throws -> [String: String] {
    try await perform(FaceTimeHelper.Debug(conversationUUID: conversationUUID)).fields
  }

  package func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String] {
    try await perform(FaceTimeHelper.InvalidateLinks(urls: urls)).invalidated
  }
}
