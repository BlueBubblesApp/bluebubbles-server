//  PrivateAPIErrorWireText
//  The sentence a helper sends back for a failure, for either helper.
//
//  The server's `failureReason` treats an empty string as SUCCESS, so this must never return
//  one; an unhelpful message beats a failure that silently reads as a success. Both
//  dispatchers carried this switch with only the app's name different, and that invariant
//  is exactly the kind of thing that should exist once.

import BBPrivateAPIContract
import Foundation

extension PrivateAPIError {

  /// Error text for the wire. `app` is the application this helper is injected into
  /// ("Messages" or "FaceTime") and is all that differs between the two helpers' sentences.
  package static func wireDescription(of error: any Error, app: String) -> String {
    switch error {
    case PrivateAPIError.unavailableOnThisOS(let method, let requires):
      "\(method) is unavailable on this macOS version (requires \(requires))"
    case PrivateAPIError.rejectedByMessages(let reason):
      reason.isEmpty ? "rejected by \(app)" : reason
    case PrivateAPIError.unconfirmed(let reason):
      reason.isEmpty ? "not confirmed by \(app)" : reason
    case PrivateAPIError.notConnected:
      "the \(app) helper is not connected"
    case PrivateAPIError.timedOut(let method):
      "\(method) timed out"
    // The bare reason: the server rebuilds the case from `errorCode`, and the case's own
    // sentence says what kind of failure it is.
    case PrivateAPIError.protocolMismatch(let reason), PrivateAPIError.notFound(let reason),
      PrivateAPIError.invalidRequest(let reason):
      reason.isEmpty ? "refused by \(app)" : reason
    default:
      String(describing: error)
    }
  }

  /// The failure a reply carries: the sentence, `errorCode` always, and `errorMethod` and
  /// `errorRequires` where the case carries them, so the server can rebuild the case. An
  /// error that is not a `PrivateAPIError` by the time it reaches the socket is a refusal.
  package static func wireFailure(
    of error: any Error, describedBy describe: (any Error) -> String
  ) -> HelperProtocol.Reply.Failure {
    let reason = describe(error)
    guard let error = error as? PrivateAPIError else {
      return .init(reason: reason, code: WireCode.rejected.rawValue)
    }
    return .init(
      reason: reason, code: error.wireCode.rawValue, method: error.wireMethod,
      requires: error.wireRequirement)
  }
}
