//  WebhookSignatureTests
//  The signature a receiver verifies, and that delivery actually sends it.
//
//  The vectors were computed OUTSIDE this codebase (Python's `hmac` module over the same
//  bytes), not with the implementation's own call: a test that signs with the code under test
//  and compares against the same code proves only that it is deterministic.

import BBCore
import BBHTTPClient
import BBSerialization
import Foundation
import Testing

@testable import BBEvents

/// Records every post with its headers.
private actor HeaderRecordingTransport: HTTPTransport {
  private(set) var posts: [(body: Data, headers: [String: String])] = []

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    posts.append((request.body ?? Data(), request.headers))
    return HTTPResponse(status: 200)
  }
}

@Suite("Webhook signatures")
struct WebhookSignatureTests {

  private static let pinned = Date(timeIntervalSince1970: 1_700_000_000)

  @Test("The signature is HMAC-SHA256 of <timestamp>.<body>, lowercase hex, prefixed sha256=")
  func knownVector() {
    let body = Data(#"{"type":"hello-world","data":{}}"#.utf8)
    let headers = WebhookSignature.headers(
      secret: "test-secret", body: body, timestamp: Self.pinned)
    #expect(headers["x-bluebubbles-timestamp"] == "1700000000")
    #expect(
      headers["x-bluebubbles-signature"]
        == "sha256=e9d3081e0f63f048962be50a97be645e06575825b4d56e5e71bbee9e3f306161")
  }

  /// Non-ASCII text is where "the bytes on the wire" and "a string" part ways.
  @Test("Non-ASCII bodies are signed as their UTF-8 bytes")
  func nonASCIIVector() {
    let body = Data(#"{"text":"café ☕"}"#.utf8)
    let headers = WebhookSignature.headers(
      secret: "test-secret", body: body, timestamp: Self.pinned)
    #expect(
      headers["x-bluebubbles-signature"]
        == "sha256=6b0f91bbbefffe1b0ad6948ab3f28760ff73bcc6f3f48721f1dcb5f3086ca91b")
  }

  @Test("A generated secret is 64 hex characters and not repeated")
  func generatedSecrets() {
    let first = WebhookSignature.generateSecret()
    let second = WebhookSignature.generateSecret()
    #expect(first.count == 64)
    #expect(first.allSatisfy { $0.isHexDigit && !$0.isUppercase })
    #expect(first != second)
  }

  /// The signature has to be over the bytes that are POSTed, not a re-encoding: the receiver
  /// only ever has the former.
  @Test("Delivery signs the exact body it posts")
  func deliverySignsWhatItSends() async throws {
    let transport = HeaderRecordingTransport()
    try await WebhookDelivery.send(
      WebhookDelivery.testEvent(),
      to: WebhookTarget(
        id: 1, url: "https://example.com/hook", events: ["*"], signing: .secret("test-secret")),
      negotiator: .legacyOnly(),
      transport: transport
    )
    let post = try #require(await transport.posts.first)
    let timestamp = try #require(post.headers["x-bluebubbles-timestamp"])
    let expected = WebhookSignature.signature(
      secret: "test-secret", body: post.body, timestamp: timestamp)
    #expect(post.headers["x-bluebubbles-signature"] == "sha256=" + expected)
    #expect(post.headers["Content-Type"] == "application/json")
  }

  @Test("An unsigned target carries no signature headers")
  func unsignedHasNoHeaders() async throws {
    let transport = HeaderRecordingTransport()
    try await WebhookDelivery.send(
      WebhookDelivery.testEvent(),
      to: WebhookTarget(id: 1, url: "https://example.com/hook", events: ["*"]),
      negotiator: .legacyOnly(),
      transport: transport
    )
    let post = try #require(await transport.posts.first)
    #expect(post.headers == ["Content-Type": "application/json"])
  }

  /// Fail closed: a webhook configured to sign must never be posted unsigned.
  @Test("A target whose secret cannot be read is not posted at all")
  func unavailableSecretFailsClosed() async throws {
    let transport = HeaderRecordingTransport()
    await #expect(throws: WebhookSigningUnavailable.self) {
      try await WebhookDelivery.send(
        WebhookDelivery.testEvent(),
        to: WebhookTarget(
          id: 1, url: "https://example.com/hook", events: ["*"],
          signing: .unavailable("Signing secret is missing from the Keychain")),
        negotiator: .legacyOnly(),
        transport: transport
      )
    }
    #expect(await transport.posts.isEmpty)
    #expect(
      WebhookDeliveryState.reason(
        for: WebhookSigningUnavailable(reason: "Signing secret is missing from the Keychain"))
        == "Signing secret is missing from the Keychain")
  }

  @Test("Nothing that describes a signing configuration prints the secret")
  func descriptionsNeverCarryTheSecret() {
    #expect(!"\(WebhookSigning.secret("hunter2-secret"))".contains("hunter2"))
    #expect(!"\(WebhookSigningSecretChange.set("hunter2-secret"))".contains("hunter2"))
  }
}
