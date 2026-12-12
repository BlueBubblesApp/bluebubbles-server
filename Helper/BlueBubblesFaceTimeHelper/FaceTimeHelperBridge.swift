//  FaceTimeHelperBridge
//  The FaceTime helper's half of the contract: `FaceTimeControl`, conformed to by a thin
//  object over `FaceTimeBridge`.
//
//  `FaceTimeBridge` is an enum of main-actor statics, one file per flow, holding the one
//  long-lived conversation client its header explains. An enum cannot conform to a protocol
//  with instance requirements, and the contract has to bind something: without a conformance
//  nothing tied a FaceTime method's name, arguments or answer to the role the server calls,
//  so "the contract cannot drift" was true of the Messages helper only. This type is that
//  conformance and nothing more; every member is one call into the flow that does the work.
//
//  It is also what `FaceTimeDispatch` is generic over, so a test can stand a recording
//  bridge in its place behind the real socket.

import BBPrivateAPIContract
import Foundation

@MainActor
final class FaceTimeHelperBridge: FaceTimeControl {

  /// The one bridge, reached from the dispatch point. Stateless: the state is
  /// `FaceTimeBridge`'s.
  static let shared = FaceTimeHelperBridge()

  func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink {
    try await FaceTimeBridge.generateLink(invitedAddresses: invitedAddresses)
  }

  func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall {
    try await FaceTimeBridge.dial(request)
  }

  func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink {
    try await FaceTimeBridge.generateLink(forCall: callUUID)
  }

  func answerFaceTimeCall(callUUID: String) async throws {
    try await FaceTimeBridge.answer(callUUID: callUUID)
  }

  func leaveFaceTimeCall(callUUID: String) async throws {
    try await FaceTimeBridge.leave(callUUID: callUUID)
  }

  func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws {
    try await FaceTimeBridge.admit(conversationUUID: conversationUUID, handle: handle)
  }

  func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember] {
    try await FaceTimeBridge.members(conversationUUID: conversationUUID)
  }

  func silenceFaceTimeCall(callUUID: String) async throws -> (muted: Bool, sendingVideo: Bool) {
    try await FaceTimeBridge.silence(callUUID: callUUID)
  }

  func faceTimeActiveCalls() async throws -> [FaceTimeCall] {
    try await FaceTimeBridge.activeCalls()
  }

  func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus {
    try await FaceTimeBridge.callStatus(callUUID: callUUID)
  }

  func faceTimeWindows() async throws -> [String] {
    FaceTimeBridge.windowSummaries()
  }

  func dismissFaceTimeAlert() async throws -> Int {
    FaceTimeBridge.dismissBlockingAlerts()
  }

  func faceTimeDebugState(conversationUUID: String) async throws -> [String: String] {
    try await FaceTimeBridge.debugState(conversationUUID: conversationUUID)
  }

  func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String] {
    try await FaceTimeBridge.invalidateLinks(matching: urls)
  }
}
