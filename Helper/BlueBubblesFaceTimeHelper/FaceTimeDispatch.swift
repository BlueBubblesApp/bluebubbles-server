//  FaceTimeDispatch
//  Wire request -> a call on the FaceTime helper's bridge, the FaceTime peer of the Messages
//  helper's HelperDispatch.
//
//  Same shape as the Messages dispatch: an exhaustive switch over `FaceTimeHelperAction`, one
//  line per action, each naming its request type (`FaceTimeHelper`, in the contract) and
//  making the bridge call; `HelperRoute` decodes the request and encodes the reply with the
//  contract's codecs. Generic over the bridge, so a test can stand a recording one behind the
//  real socket; the helper passes `FaceTimeHelperBridge.shared`.
//
//  It handles ONLY FaceTime actions: this dylib is injected into FaceTime.app, and the server
//  routes FaceTime requests to this connection, so an action it does not recognize is a
//  genuine "unknown action", reported as a protocol mismatch.

import BBPrivateAPIContract
import Foundation
import HelperShared

enum FaceTimeDispatch {

  /// Runs one request against `bridge` and returns its payload, if any.
  ///
  /// `@MainActor` for the same reason the Messages dispatch is: TelephonyUtilities, like
  /// IMCore, asserts the main queue and traps off it, so the hop happens once here at the
  /// boundary rather than being re-derived in every call. A `heartbeat` is answered here, on
  /// the main actor, which is what makes its reply a statement about the main thread.
  ///
  /// A selector or class this macOS lacks is reported as `unavailableOnThisOS`, naming the
  /// action, which is the one answer the helper gives for it (see `IMCoreRuntime`'s
  /// selector section). This is where that translation happens for FaceTime: the bridge has
  /// no per-method wrapper the way `IMCoreBridge.translating` is for Messages.
  @MainActor
  static func perform<Bridge: FaceTimeControl>(
    _ request: HelperProtocol.Request, on bridge: Bridge
  ) async throws -> WireObject {
    guard let action = FaceTimeHelperAction(rawValue: request.action) else {
      // A protocol mismatch, not a missing feature. The server should not be routing a
      // non-FaceTime action here at all (the transport routes a request by its type) so
      // this is version skew between server and helper.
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
  static func route<Bridge: FaceTimeControl>(
    for action: FaceTimeHelperAction, on bridge: Bridge
  ) -> HelperRoute {
    typealias F = FaceTimeHelper
    switch action {
    case .generateLink:
      // One action, two contract methods: the `callUUID` is what tells them apart.
      return HelperRoute(F.GenerateLink.self) { request in
        switch request.target {
        case .newConversation(let invited):
          try await bridge.generateFaceTimeLink(invitedAddresses: invited)
        case .call(let uuid):
          try await bridge.generateFaceTimeLinkForCall(callUUID: uuid)
        }
      }
    case .dialFaceTime:
      return HelperRoute(F.DialFaceTime.self) { DialedCall(try await bridge.dialFaceTime($0)) }
    case .answerCall:
      return HelperRoute(F.AnswerCall.self) {
        try await bridge.answerFaceTimeCall(callUUID: $0.callUUID)
      }
    case .leaveCall:
      return HelperRoute(F.LeaveCall.self) {
        try await bridge.leaveFaceTimeCall(callUUID: $0.callUUID)
      }
    case .admitPendingMember:
      return HelperRoute(F.AdmitPendingMember.self) {
        try await bridge.admitFaceTimeParticipant(
          conversationUUID: $0.conversationUUID, handle: $0.handle)
      }
    case .faceTimeMembers:
      return HelperRoute(F.Members.self) {
        FaceTimeMembers(try await bridge.faceTimeMembers(conversationUUID: $0.conversationUUID))
      }
    case .silenceFaceTimeCall:
      return HelperRoute(F.SilenceCall.self) {
        let state = try await bridge.silenceFaceTimeCall(callUUID: $0.callUUID)
        return FaceTimeSilenceState(muted: state.muted, sendingVideo: state.sendingVideo)
      }
    case .faceTimeActiveCalls:
      return HelperRoute(F.ActiveCalls.self) { _ in
        FaceTimeCalls(try await bridge.faceTimeActiveCalls())
      }
    case .faceTimeCallStatus:
      return HelperRoute(F.CallStatus.self) {
        FaceTimeCallStatusReply(try await bridge.faceTimeCallStatus(callUUID: $0.callUUID))
      }
    case .faceTimeWindows:
      return HelperRoute(F.Windows.self) { _ in FaceTimeWindows(try await bridge.faceTimeWindows())
      }
    case .faceTimeDismissAlert:
      return HelperRoute(F.DismissAlert.self) { _ in
        DismissedAlerts(try await bridge.dismissFaceTimeAlert())
      }
    case .faceTimeDebug:
      return HelperRoute(F.Debug.self) {
        FaceTimeDebugState(
          try await bridge.faceTimeDebugState(conversationUUID: $0.conversationUUID))
      }
    case .invalidateFaceTimeLinks:
      // `urls` nil invalidates every link FaceTime holds.
      return HelperRoute(F.InvalidateLinks.self) {
        InvalidatedLinks(try await bridge.invalidateFaceTimeLinks(urls: $0.urls))
      }
    // Nothing to call: reaching this line on the main actor is the answer. The reply
    // carries the reads that met a selector this macOS lacks, when there are any.
    case .heartbeat:
      return HelperRoute(F.Heartbeat.self) { _ in IMCoreRuntime.missingSelectors.heartbeat }
    }
  }

  // MARK: - Error text

  /// Error text for the wire. See `PrivateAPIError.wireDescription(of:app:)` for the rule
  /// it has to keep; never an empty string.
  static func describe(_ error: any Error) -> String {
    PrivateAPIError.wireDescription(of: error, app: "FaceTime")
  }
}
