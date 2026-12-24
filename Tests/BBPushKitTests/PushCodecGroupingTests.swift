//  PushCodecGroupingTests
//  Which devices share a push payload, now that each FCM device can declare its codecs.
//
//  The property worth holding is the default: under the `legacy-v1` ceiling every device,
//  whatever it declared, lands in one group, so push is the single multicast of identical
//  bytes it always was. Above the ceiling, devices split by what they resolve to, and each
//  `sealed-v2` device stands alone because its payload is sealed to its own key.
//
//  Tokens here are obvious fakes.

import BBEvents
import BBPushKit
import Foundation
import Testing

@Suite("Push codec grouping")
struct PushCodecGroupingTests {

  private static let keyA = Data(repeating: 0xA1, count: 32)
  private static let keyB = Data(repeating: 0xB2, count: 32)

  private static let fleet: [PushTarget] = [
    PushTarget(token: "fcm-legacy-1"),
    PushTarget(
      token: "fcm-sealed-a",
      capabilities: .declared(codecs: .string("sealed-v2,reference-v2"), publicKey: nil)
        .withKey(keyA)),
    PushTarget(
      token: "fcm-reference",
      capabilities: .declared(codecs: .string("reference-v2"), publicKey: nil)),
    PushTarget(token: "fcm-legacy-2"),
    PushTarget(
      token: "fcm-sealed-b",
      capabilities: .declared(codecs: .string("sealed-v2"), publicKey: nil).withKey(keyB)),
    // Asks for sealed-v2 with no key: the negotiator's documented fallback.
    PushTarget(
      token: "fcm-sealed-keyless",
      capabilities: .declared(codecs: .string("sealed-v2,reference-v2"), publicKey: nil)),
  ]

  private static func negotiator(ceiling: CodecIdentifier) -> CodecNegotiator {
    CodecNegotiator(
      serverPreference: ceiling,
      codecs: [LegacyPayloadCodec(), ReferencePayloadCodec(), SealedPayloadCodec()])
  }

  private static func summary(_ groups: [FirebaseProvider.Group]) -> [String] {
    groups.map { "\($0.codec.identifier.rawValue): \($0.tokens.joined(separator: " "))" }
  }

  @Test("Under the default ceiling every device shares one legacy payload")
  func defaultCeilingIsOneGroup() {
    let groups = FirebaseProvider.groups(
      Self.fleet, negotiator: Self.negotiator(ceiling: .legacyV1))
    #expect(
      Self.summary(groups) == [
        "legacy-v1: fcm-legacy-1 fcm-sealed-a fcm-reference fcm-legacy-2 fcm-sealed-b "
          + "fcm-sealed-keyless"
      ])
  }

  @Test("Under a sealed ceiling each sealed device stands alone and the rest share")
  func sealedCeilingSplits() {
    let groups = FirebaseProvider.groups(
      Self.fleet, negotiator: Self.negotiator(ceiling: .sealedV2))
    #expect(
      Self.summary(groups) == [
        "legacy-v1: fcm-legacy-1 fcm-legacy-2",
        "sealed-v2: fcm-sealed-a",
        "reference-v2: fcm-reference fcm-sealed-keyless",
        "sealed-v2: fcm-sealed-b",
      ])
    let sealedKeys = groups.filter { $0.codec.identifier == .sealedV2 }.map(
      \.capabilities.publicKey)
    #expect(sealedKeys == [Self.keyA, Self.keyB])
  }

  /// A device that declared only `sealed-v2` gets legacy under this ceiling, not
  /// reference-v2: it never said it could read reference-v2.
  @Test("A reference ceiling caps sealed devices at what else they declared")
  func referenceCeilingCaps() {
    let groups = FirebaseProvider.groups(
      Self.fleet, negotiator: Self.negotiator(ceiling: .referenceV2))
    #expect(
      Self.summary(groups) == [
        "legacy-v1: fcm-legacy-1 fcm-legacy-2 fcm-sealed-b",
        "reference-v2: fcm-sealed-a fcm-reference fcm-sealed-keyless",
      ])
  }

  @Test("A stored declaration reads back as the one that was declared")
  func storedRoundTrip() {
    let declared = TargetCapabilities.declared(
      codecs: .array([.string("reference-v2"), .string("future-v9"), .string("sealed-v2")]),
      publicKey: Self.keyA.base64EncodedString())
    #expect(declared.storedCodecList == "sealed-v2,reference-v2,legacy-v1,future-v9")

    let back = TargetCapabilities.stored(
      codecs: declared.storedCodecList, publicKey: declared.publicKey)
    #expect(back.supportedCodecs == declared.supportedCodecs)
    #expect(back.publicKey == Self.keyA)
    #expect(TargetCapabilities.stored(codecs: nil, publicKey: nil).supportedCodecs == [.legacyV1])
    // A stored key of the wrong length is no key, as a declared one is.
    #expect(
      TargetCapabilities.stored(codecs: "sealed-v2", publicKey: Data([1, 2])).publicKey == nil)
  }
}

extension TargetCapabilities {
  fileprivate func withKey(_ key: Data) -> TargetCapabilities {
    TargetCapabilities(supportedCodecs: supportedCodecs, publicKey: key)
  }
}
