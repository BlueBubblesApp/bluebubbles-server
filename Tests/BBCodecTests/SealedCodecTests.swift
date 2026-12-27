//  SealedCodecTests
//  sealed-v2, verified by decrypting it.
//
//  A codec that only round-trips through its own encoder proves nothing: the same bug on
//  both sides cancels out. So these decrypt with a real X25519 keypair, and then check that
//  every way of tampering with the envelope fails closed.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import Crypto
import Foundation
import Testing

@testable import BBEvents

private func sampleEvent(
  name: EventName = .newMessage,
  text: String = "Hello there"
) -> ServerEvent {
  ServerEvent(
    name: name,
    fullPayload: .object([
      "guid": .string("A1B2C3D4-0000-0000-0000-000000000001"),
      "text": .string(text),
      "isFromMe": .bool(false),
      "handle": .object(["address": .string("+12025550143")]),
      "chats": .array([.object(["guid": .string("iMessage;-;+12025550143")])]),
    ]),
    occurredAt: Date(timeIntervalSince1970: 1_740_000_000)
  )
}

@Suite("Sealed payloads")
struct SealedCodecTests {

  /// The property the whole codec exists for.
  @Test("A sealed payload decrypts to the original")
  func roundTrips() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let codec = SealedPayloadCodec()
    let event = sampleEvent()

    let encoded = try await codec.encode(
      event,
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )

    let opened = try SealedPayloadCodec.open(envelope: encoded.body, using: device)
    #expect(opened["guid"]?.stringValue == "A1B2C3D4-0000-0000-0000-000000000001")
    #expect(opened["text"]?.stringValue == "Hello there")
  }

  /// The envelope's plaintext half is what routes the notification, so its shape is a
  /// contract with the client.
  @Test("The envelope exposes routing metadata and nothing else")
  func envelopeShape() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(text: "a secret message"),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )

    let body = encoded.body
    #expect(body["v"]?.intValue == 2)
    #expect(body["t"]?.stringValue == "new-message")
    #expect(body["alg"]?.stringValue == "x25519-chacha20poly1305")
    #expect(body["epk"]?.stringValue != nil)
    #expect(body["n"]?.stringValue != nil)
    #expect(body["ct"]?.stringValue != nil)

    // Nothing from the message leaks into the clear.
    let serialized = String(decoding: try body.serialize(), as: UTF8.self)
    #expect(!serialized.contains("a secret message"))
    #expect(!serialized.contains("+12025550143"))
    #expect(!serialized.contains("A1B2C3D4"))
  }

  /// Forward secrecy comes from the ephemeral key being fresh every time. If two messages
  /// shared one, compromising it would open both.
  @Test("Every message uses a fresh ephemeral key and nonce")
  func freshKeyPerMessage() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let codec = SealedPayloadCodec()
    let capabilities = TargetCapabilities(
      supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
    )

    var ephemeralKeys = Set<String>()
    var nonces = Set<String>()
    var ciphertexts = Set<String>()
    for _ in 0..<25 {
      let encoded = try await codec.encode(
        sampleEvent(), projection: .full, capabilities: capabilities
      )
      ephemeralKeys.insert(encoded.body["epk"]?.stringValue ?? "")
      nonces.insert(encoded.body["n"]?.stringValue ?? "")
      ciphertexts.insert(encoded.body["ct"]?.stringValue ?? "")
    }

    #expect(ephemeralKeys.count == 25)
    // Nonce reuse under ChaCha20 is catastrophic rather than merely bad.
    #expect(nonces.count == 25)
    // Identical plaintext must not produce identical ciphertext.
    #expect(ciphertexts.count == 25)
  }

  /// AEAD, not just encryption: a flipped bit in the body must be rejected, not decrypted
  /// into garbage the client then acts on.
  @Test("A tampered ciphertext is rejected")
  func tamperedCiphertextFails() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )

    guard case .object(var fields) = encoded.body,
      let original = fields["ct"]?.stringValue,
      var bytes = Data(base64Encoded: original)
    else {
      Issue.record("could not read the ciphertext")
      return
    }

    bytes[0] ^= 0x01
    fields["ct"] = .string(bytes.base64EncodedString())

    #expect(throws: (any Error).self) {
      _ = try SealedPayloadCodec.open(envelope: .object(fields), using: device)
    }
  }

  /// The reason the header is authenticated. Without binding it, an attacker could take a
  /// sealed typing-indicator and relabel it a new-message: the body would still decrypt,
  /// and the client would act on a header nobody signed.
  @Test("Relabeling the event name is rejected")
  func tamperedHeaderFails() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(name: .typingIndicator),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )

    guard case .object(var fields) = encoded.body else {
      Issue.record("expected an object")
      return
    }
    fields["t"] = .string("new-message")

    #expect(throws: (any Error).self) {
      _ = try SealedPayloadCodec.open(envelope: .object(fields), using: device)
    }
  }

  /// A payload encrypted to one device must not be readable by another.
  @Test("Another device's key cannot open it")
  func wrongKeyFails() async throws {
    let intended = Curve25519.KeyAgreement.PrivateKey()
    let other = Curve25519.KeyAgreement.PrivateKey()

    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: intended.publicKey.rawRepresentation
      )
    )

    #expect(throws: (any Error).self) {
      _ = try SealedPayloadCodec.open(envelope: encoded.body, using: other)
    }
  }

  /// Failing closed. The negotiator falls back before reaching the codec, but a direct call
  /// must never quietly emit plaintext.
  @Test("Sealing without a key fails rather than sending plaintext")
  func missingKeyFails() async {
    await #expect(throws: SealedPayloadError.missingPublicKey) {
      _ = try await SealedPayloadCodec().encode(
        sampleEvent(),
        projection: .full,
        capabilities: TargetCapabilities(supportedCodecs: [.sealedV2], publicKey: nil)
      )
    }
  }

  @Test("A malformed public key is rejected at encode time")
  func invalidKeyFails() async {
    await #expect(throws: SealedPayloadError.invalidPublicKey) {
      _ = try await SealedPayloadCodec().encode(
        sampleEvent(),
        projection: .full,
        capabilities: TargetCapabilities(
          supportedCodecs: [.sealedV2], publicKey: Data(repeating: 0xAB, count: 31)
        )
      )
    }
  }

  /// A key of the right length that no agreement can be made with is still the TARGET's key
  /// at fault. It was reported as `encryptionFailed`, which reads as this server breaking.
  @Test("A low-order public key is the target's fault, not a failure to encrypt")
  func lowOrderKeyIsInvalid() async {
    await #expect(throws: SealedPayloadError.invalidPublicKey) {
      _ = try await SealedPayloadCodec().encode(
        sampleEvent(),
        projection: .full,
        capabilities: TargetCapabilities(
          supportedCodecs: [.sealedV2], publicKey: Data(repeating: 0, count: 32)
        )
      )
    }
  }

  @Test("An envelope missing its ciphertext fields is malformed, not a failed encryption")
  func malformedEnvelopeIsNamed() {
    #expect(throws: SealedPayloadError.malformedEnvelope) {
      _ = try SealedPayloadCodec.open(
        envelope: .object(["v": .int(2)]), using: Curve25519.KeyAgreement.PrivateKey())
    }
  }

  /// The AAD is a dictionary on both sides, and Swift dictionary ordering is arbitrary and
  /// varies between processes. Without canonical encoding every tag check would fail
  /// intermittently, which is the worst possible way for this to break.
  @Test("The authenticated header encodes canonically")
  func authenticatedDataIsCanonical() throws {
    let header: [String: JSONValue] = [
      "v": .int(2), "t": .string("new-message"),
      "alg": .string("x25519-chacha20poly1305"), "ts": .int64(1),
    ]
    let first = try SealedPayloadCodec.authenticatedData(for: header)
    let second = try SealedPayloadCodec.authenticatedData(for: header)
    #expect(first == second)

    let text = String(decoding: first, as: UTF8.self)
    // Sorted, so both sides agree regardless of insertion order.
    #expect(text.hasPrefix("{\"alg\""))
  }

  /// The exact bytes, because a client rebuilds them from a parsed header and has to be able
  /// to implement the form from its specification. The preview carries every case that
  /// differs between JSON encoders: a `/`, quotes, a backslash, a newline, a control
  /// character without a short escape, and non-ASCII text.
  @Test("The authenticated header has a pinned byte form")
  func authenticatedDataVector() throws {
    let header: [String: JSONValue] = [
      "v": .int(2), "t": .string("new-message"),
      "alg": .string("x25519-chacha20poly1305"), "ts": .int64(1_717_243_200_000),
      "p": .string("see a/b \"q\" \\ \n\u{1} é"),
    ]
    let expected =
      #"{"alg":"x25519-chacha20poly1305","p":"see a\/b \"q\" \\ \n\u0001 é","#
      + #""t":"new-message","ts":1717243200000,"v":2}"#
    let aad = try SealedPayloadCodec.authenticatedData(for: header)
    #expect(String(decoding: aad, as: UTF8.self) == expected)

    // The form these bytes were taken from, which is what keeps an implementation written
    // against it working. Should Foundation's defaults ever move, the vector above is the
    // contract and this line is what to delete.
    let foundation = try JSONSerialization.data(
      withJSONObject: JSONValue.object(header).foundationObject, options: [.sortedKeys])
    #expect(aad == foundation)
  }

  /// A preview with a `/` in it is authenticated in its escaped form on both sides, so the
  /// envelope still opens.
  @Test("A preview hint containing a slash still opens")
  func previewWithSlashOpens() throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let payload = JSONValue.object(["text": .string("see example.com/a/b \"now\"")])
    let envelope = try SealedPayloadCodec.seal(
      payload: payload, eventName: "new-message", occurredAt: Date(timeIntervalSince1970: 1),
      to: device.publicKey.rawRepresentation, hint: .senderAndPreview)
    #expect(envelope["p"]?.stringValue == "see example.com/a/b \"now\"")
    #expect(try SealedPayloadCodec.open(envelope: envelope, using: device) == payload)
  }

  /// A header the receiver parsed is rebuilt from its values, so an integer that parses as
  /// either width produces the same bytes, and a value no header carries is refused.
  @Test("The authenticated header is independent of integer width and refuses other values")
  func authenticatedDataValues() throws {
    #expect(
      try SealedPayloadCodec.authenticatedData(for: ["ts": .int(5)])
        == SealedPayloadCodec.authenticatedData(for: ["ts": .int64(5)]))
    #expect(throws: SealedPayloadError.malformedEnvelope) {
      _ = try SealedPayloadCodec.authenticatedData(for: ["ts": .double(1.5)])
    }
  }

  /// A user who chose an encrypted codec has said they do not want content in the clear.
  @Test("Hints default to off and stay out of the plaintext header")
  func hintsDefaultOff() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )
    #expect(encoded.body["s"] == nil)
    #expect(encoded.body["p"] == nil)
  }

  /// When a hint IS enabled it must still be authenticated, or it could be swapped.
  @Test("An enabled hint is authenticated along with the rest of the header")
  func hintsAreAuthenticated() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec(hint: .senderOnly).encode(
      sampleEvent(),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      )
    )
    #expect(encoded.body["s"]?.stringValue == "+12025550143")

    guard case .object(var fields) = encoded.body else {
      Issue.record("expected an object")
      return
    }
    fields["s"] = .string("+12025550199")
    #expect(throws: (any Error).self) {
      _ = try SealedPayloadCodec.open(envelope: .object(fields), using: device)
    }
  }

  /// Replay sequence numbers must enter the authenticated header BEFORE sealing so `open`
  /// verifies the tag and an intermediary cannot rewrite a client's replay high-water mark.
  @Test("A replay sequence is authenticated in the header and survives decryption")
  func replaySequenceIsAuthenticated() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let encoded = try await SealedPayloadCodec().encode(
      sampleEvent(text: "replayed secret"),
      projection: .full,
      capabilities: TargetCapabilities(
        supportedCodecs: [.sealedV2], publicKey: device.publicKey.rawRepresentation
      ),
      sequence: 418
    )

    #expect(encoded.body["seq"]?.intValue == 418)
    let opened = try SealedPayloadCodec.open(envelope: encoded.body, using: device)
    #expect(opened["text"]?.stringValue == "replayed secret")

    guard case .object(var tampered) = encoded.body else {
      Issue.record("expected an object")
      return
    }
    tampered["seq"] = .int64(419)
    #expect(throws: (any Error).self) {
      _ = try SealedPayloadCodec.open(envelope: .object(tampered), using: device)
    }
  }
}
