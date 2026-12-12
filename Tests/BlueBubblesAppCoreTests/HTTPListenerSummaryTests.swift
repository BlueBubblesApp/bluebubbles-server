//  HTTPListenerSummaryTests
//  The sentence describing where the server listens.
//
//  Someone reading this line is deciding whether their server is reachable from the network,
//  so the two groupings are the whole point: three spellings mean "everything" and two mean
//  "this Mac only". The empty one is the trap — an unset bind address is not "nowhere".

import BlueBubblesAppCore
import Testing

@Suite("HTTP listener summary")
struct HTTPListenerSummaryTests {

  /// The default install has NO stored bind address, and that means every network, not an
  /// address of "". Read as a literal it would have printed "Listening on ,".
  @Test(
    "Every wildcard spelling, the empty one included, reads as every network",
    arguments: ["", "0.0.0.0", "::"])
  func wildcards(address: String) {
    let line = HTTPListenerSummary.summary(bindAddress: address, servesHTTPS: false)
    #expect(line.hasPrefix("Listening on every network on this Mac"))
  }

  @Test("Both loopback spellings read as loopback only", arguments: ["127.0.0.1", "::1"])
  func loopback(address: String) {
    #expect(
      HTTPListenerSummary.summary(bindAddress: address, servesHTTPS: false)
        .hasPrefix("Listening on loopback only"))
  }

  @Test("An interface is named, and said to follow its address")
  func interface() {
    #expect(
      HTTPListenerSummary.summary(bindAddress: "en0", servesHTTPS: false)
        .hasPrefix("Listening on en0, wherever its address moves"))
  }

  @Test("Any other address is named as itself")
  func specificAddress() {
    #expect(
      HTTPListenerSummary.summary(bindAddress: "192.168.1.50", servesHTTPS: false)
        .hasPrefix("Listening on 192.168.1.50"))
  }

  @Test("The scheme is stated either way, and the sentence is a sentence")
  func scheme() {
    #expect(
      HTTPListenerSummary.summary(bindAddress: "", servesHTTPS: true).hasSuffix("over HTTPS."))
    #expect(
      HTTPListenerSummary.summary(bindAddress: "", servesHTTPS: false)
        .hasSuffix("over plain HTTP."))
  }

  /// A failure is said in place of the summary, never a summary of settings nobody read.
  @Test("The line says the read's failure, or that it is reading, rather than the defaults")
  func lineForTheRead() {
    let listener = HTTPListenerSummary.Listener(bindAddress: "127.0.0.1", servesHTTPS: true)
    #expect(
      HTTPListenerSummary.line(for: .loaded(listener), problem: nil)
        == "Listening on loopback only, over HTTPS.")
    #expect(
      HTTPListenerSummary.line(for: .failed("The server is not running."), problem: nil)
        == "The server is not running.")
    #expect(
      HTTPListenerSummary.line(for: .loaded(listener), problem: "Could not read.")
        == "Could not read.")
    #expect(!HTTPListenerSummary.line(for: .loading, problem: nil).hasPrefix("Listening"))
  }
}
