//  ThroughMessagesTests
//  What `throughMessages` turns a backend's failure into.
//
//  Three outcomes, and the first two were one before: a refusal that may pass next time is
//  `messagesFailed`; something this Mac's Messages does not have at all (a missing selector,
//  a helper from another build) is `messagesUnsupported`; and a caller
//  that went away is a cancellation, passed through rather than reported as Messages saying
//  no. All three that reach a client are the same 500 `iMessage Error`.

import BBPrivateAPIContract
import Foundation
import Logging
import Testing

@testable import BBInterfaces

private struct Probe: MessagesBackedInterface {
  typealias Helper = Never
  let door = MessagesDoor<Never>(nil, logger: Logger(label: "test.through-messages"))
}

@Suite("Through Messages")
struct ThroughMessagesTests {

  @Test("A refusal is messagesFailed")
  func refusal() async {
    await #expect(throws: InterfaceError.messagesFailed("no such chat")) {
      try await Probe().throughMessages {
        throw PrivateAPIError.rejectedByMessages(reason: "no such chat")
      }
    }
  }

  @Test("Something this Mac does not have is messagesUnsupported, and answers the same")
  func unsupported() async {
    let missing = PrivateAPIError.unavailableOnThisOS(method: "leave-chat", requires: "x")
    await #expect(throws: InterfaceError.messagesUnsupported(missing.errorDescription ?? "")) {
      try await Probe().throughMessages { throw missing }
    }
  }

  /// The helper says what the request named does not exist, or cannot be done as asked.
  /// Not retried, and not a missing feature; on the wire it stays what it always was, the
  /// refusal's 500 `iMessage Error`, because a v1 client was always sent that for it.
  @Test(
    "A request the helper finds nothing for, or cannot carry out, is messagesFailed",
    arguments: [
      PrivateAPIError.notFound("Messages does not know a chat with GUID x"),
      PrivateAPIError.invalidRequest("part index 4 is past the end of a 2-part message"),
    ])
  func callerError(_ error: PrivateAPIError) async {
    #expect(!error.isTransient)
    await #expect(throws: InterfaceError.messagesFailed(error.errorDescription ?? "")) {
      try await Probe().throughMessages { throw error }
    }
  }

  @Test("A cancellation passes through")
  func cancellation() async {
    await #expect(throws: CancellationError.self) {
      try await Probe().throughMessages { throw CancellationError() }
    }
  }
}
