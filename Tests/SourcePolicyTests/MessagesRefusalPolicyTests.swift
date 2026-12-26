//  MessagesRefusalPolicyTests
//  The server never says Messages refused something Messages never answered.
//
//  `PrivateAPIError.rejectedByMessages` is transient, so `throughMessages` reports it as a
//  failure that may pass next time, and a client retries it. Thrown for a socket that could
//  not be bound, a frame over the limit, a helper that was not connected, a reply missing its
//  GUID and a duplicate transaction id, it told a client to try again after a send that may
//  already have gone out: a duplicate message. Each of those now throws the case that fits
//  (`notConnected`, `connectionLost`, `transportUnavailable`, `protocolMismatch`), and a refusal by Messages
//  reaches the server only from the helper, rebuilt from the reply's `errorCode` by the
//  wire-code initializer on `PrivateAPIError` in the contract. So the server's module spells
//  the case nowhere.

import BBTestCore
import Testing

@Suite("Only the helper reports a refusal by Messages")
struct MessagesRefusalPolicyTests {

  static let helperRefusalsOnly = PolicyRule(
    rule: "BBPrivateAPI never constructs `rejectedByMessages`: a refusal by Messages comes only "
      + "from the helper's reply, rebuilt in the contract, and every failure the server finds "
      + "itself is one Messages never answered.",
    fix: "Throw the case that fits: `notConnected` for an absent helper, `connectionLost` for one "
      + "that went away before it answered, "
      + "`transportUnavailable` for a socket that cannot be stood up, `protocolMismatch` for a "
      + "request or reply the protocol cannot carry, or this module's own `BBError` for a "
      + "local condition such as `AttachmentStagingError`.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  @Test("No source file in BBPrivateAPI constructs a refusal by Messages")
  func noServerSideRefusals() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources/BBPrivateAPI", minimum: 15)
    let offenses = SourceScanner.offenses(in: files) { _, line in
      line.code.contains("rejectedByMessages(")
    }
    #expect(offenses.isEmpty, Self.helperRefusalsOnly.comment(offenses))
  }
}
