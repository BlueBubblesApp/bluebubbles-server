//  OutboundHTTPPolicyTests
//  A request that leaves this machine goes through `HTTPTransport`, and nothing else opens a
//  session.
//
//  Five clients each built their own: their own timeout, their own size cap or none, their
//  own redirect handling and their own error type, and a test needed a different fake for
//  each. One that opens a session beside the transport takes back every one of those
//  decisions for itself, and a composed test server can no longer promise that it never
//  reaches the network.

import BBTestCore
import Testing

@Suite("Outbound HTTP has one door")
struct OutboundHTTPPolicyTests {

  static let oneDoor = PolicyRule(
    rule: "An outbound request is an `HTTPRequest` sent through the `HTTPTransport` the "
      + "composition root hands in; nothing outside BBHTTPClient opens a `URLSession`.",
    fix: "Take `any HTTPTransport` as a parameter and set the request's timeout, size cap and "
      + "redirect policy on the `HTTPRequest`.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  /// Where a session is not an outbound client, and why.
  private static let allowed: [String: String] = [
    "Sources/BlueBubblesApp/Policy/APIDocsRelay.swift":
      "the reference window's requests to this server itself, under its own relay policy",
    "Sources/BBParity/FixtureReplay.swift": "the parity judge links nothing of the server",
    "Sources/BBParity/SideBySideRunner.swift": "the parity judge links nothing of the server",
  ]

  @Test("Nothing outside BBHTTPClient opens a URLSession or links another HTTP client")
  func oneTransport() throws {
    let session = /URLSession\(|URLSession\.shared|import AsyncHTTPClient/
    let files = try SourceScanner.swiftFiles(under: "Sources", minimum: 500)
    var inTransport = 0
    var offenses: [Offense] = []
    for file in files {
      for line in file.codeLines where line.code.contains(session) {
        if file.path.hasPrefix("Sources/BBHTTPClient/") {
          inTransport += 1
        } else if Self.allowed[file.path] == nil {
          offenses.append(Offense(file, line))
        }
      }
    }
    #expect(inTransport >= 1, "the transport's own session was not found; the scan is blind")
    #expect(offenses.isEmpty, Self.oneDoor.comment(offenses))
  }
}
