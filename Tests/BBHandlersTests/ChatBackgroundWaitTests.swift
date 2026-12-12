//  ChatBackgroundWaitTests
//  `?wait=` on the two chat background routes: a number of seconds, or a 400.
//
//  `Double.init` parses `inf`, `-inf` and `nan`, and none of them is a length of time: `nan`
//  passed the clamp (every comparison with it is false) and reached the deadline built from
//  it. A value that is not a number at all keeps reading as absent, as it always has, because
//  a client that sends `wait=soon` has been answered at once and a 400 would be new.

import BBHTTPAPI
import Testing

@testable import BBHandlers

@Suite("Chat background wait")
struct ChatBackgroundWaitTests {

  @Test("A finite number of seconds is read as sent", arguments: ["0", "5", "2.5", "-1", "45"])
  func finite(raw: String) throws {
    #expect(try MediaHandlers.requestedWait(raw) == Double(raw))
  }

  @Test("Absent, and anything that is not a number, is no wait", arguments: [nil, "", "soon"])
  func absent(raw: String?) throws {
    #expect(try MediaHandlers.requestedWait(raw) == 0)
  }

  @Test("A value that is not finite is refused", arguments: ["inf", "-inf", "infinity", "nan"])
  func nonFinite(raw: String) {
    #expect(throws: BadRequest.self) { try MediaHandlers.requestedWait(raw) }
  }
}
