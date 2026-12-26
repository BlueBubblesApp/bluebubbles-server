//  ErrorWireTests
//  Every failure a helper can send arrives at the server as the case it threw.
//
//  The helper writes `errorCode`, `errorMethod` and `errorRequires` beside the sentence in
//  `error`; the server rebuilds a `PrivateAPIError` from them. Written on one side and read
//  on the other, so this runs the helper's half through the frame and into the contract's
//  other half for every case that crosses the socket.

import BBPrivateAPIContract
import Foundation
import HelperShared
import Testing

@Suite("Helper error wire")
struct ErrorWireTests {

  private static let crossing: [PrivateAPIError] = [
    .unavailableOnThisOS(method: "send-message", requires: "macOS 15"),
    .rejectedByMessages(reason: "Messages would not send"),
    .unconfirmed(reason: "Messages reported no message GUID"),
    .notConnected,
    .timedOut(method: "leave-chat"),
    .protocolMismatch("unknown action 'x'"),
    .notFound("Messages does not know a chat with GUID x"),
    .invalidRequest("part index 4 is past the end of a 2-part message"),
  ]

  /// What the server rebuilds from the reply a helper writes for `error`.
  private static func overTheWire(_ error: any Error) throws -> PrivateAPIError? {
    let failure = PrivateAPIError.wireFailure(
      of: error, describedBy: { PrivateAPIError.wireDescription(of: $0, app: "Messages") })
    let frame = try HelperProtocol.Frame.reply(.failure("t", failure)).body()
    guard case .reply(let reply) = try HelperProtocol.Frame(frame: frame) else { return nil }
    return reply.failure?.error
  }

  @Test("Each case survives the trip", arguments: crossing)
  func roundTrip(_ error: PrivateAPIError) throws {
    #expect(try Self.overTheWire(error) == error)
  }

  @Test("An error that is not the contract's is a refusal")
  func foreignErrorIsRejected() throws {
    struct Elsewhere: Error {}
    #expect(try Self.overTheWire(Elsewhere())?.wireCode == .rejected)
  }

  /// A caller's error arrives as the caller's error, so the server neither retries it nor
  /// reports it as Messages failing.
  @Test("A caller's error stays one across the socket")
  func callerErrorsStayCallerErrors() throws {
    #expect(try Self.overTheWire(PrivateAPIError.notFound("x"))?.isCallerError == true)
    #expect(try Self.overTheWire(PrivateAPIError.invalidRequest("x"))?.isTransient == false)
  }
}
