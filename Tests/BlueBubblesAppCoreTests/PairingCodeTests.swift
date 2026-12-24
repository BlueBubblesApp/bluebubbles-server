//  PairingCodeTests
//  The code decodes to what the phone app's scanner expects, and is not offered when it could
//  not sign a phone in.

import BBSettings
import BlueBubblesAppCore
import CoreImage
import Foundation
import Testing

@Suite("Pairing code")
struct PairingCodeTests {

  private let address = "https://bb.example.com/path"

  @Test("The payload is [password, address], with plain slashes")
  func payloadShape() throws {
    let data = try PairingCode.payload(password: SecureString("dev-password"), address: address)
    let expected = #"["dev-password","https://bb.example.com/path"]"#
    #expect(String(decoding: data, as: UTF8.self) == expected)
  }

  @Test("A password that needs escaping survives as JSON")
  func escaping() throws {
    let password = #"p"a\ss/wörd"#
    let data = try PairingCode.payload(password: SecureString(password), address: address)
    let decoded = try #require(try JSONSerialization.jsonObject(with: data) as? [String])
    #expect(decoded == [password, address])
  }

  @Test("The image scans back to the payload")
  func roundTrip() throws {
    let data = try PairingCode.payload(password: SecureString("dev-password"), address: address)
    let image = try #require(PairingCode.image(encoding: data))
    let detector = try #require(
      CIDetector(
        ofType: CIDetectorTypeQRCode, context: nil,
        options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
    let features = detector.features(in: CIImage(cgImage: image))
    let scanned = try #require((features.first as? CIQRCodeFeature)?.messageString)
    #expect(scanned == String(decoding: data, as: UTF8.self))
  }

  @Test("Token-only auth refuses a password, so there is no code")
  func tokenOnly() {
    #expect(PairingCode.unavailable(authMode: .token, address: address) == .passwordsRefused)
    #expect(PairingCode.unavailable(authMode: .password, address: address) == nil)
    #expect(PairingCode.unavailable(authMode: .both, address: address) == nil)
  }

  @Test("No address, no code")
  func noAddress() {
    #expect(PairingCode.unavailable(authMode: .password, address: "") == .noAddress)
    #expect(PairingCode.unavailable(authMode: .password, address: "  ") == .noAddress)
  }
}

@Suite("Pairing code content")
struct PairingCodeContentTests {

  /// Counts the password reads, so a test can say none happened.
  private actor Reads {
    var count = 0
    func read(_ value: String?) -> SecureString? {
      count += 1
      return value.map(SecureString.init)
    }
  }

  @Test("A server that refuses passwords is never asked for one")
  func tokenOnlyReadsNothing() async throws {
    let reads = Reads()
    let content = try await PairingCode.content(
      authMode: .token, address: "https://bb.example.com", password: { await reads.read("x") })
    guard case .unavailable(.passwordsRefused) = content else {
      Issue.record("expected passwordsRefused, got \(content)")
      return
    }
    #expect(await reads.count == 0)
  }

  @Test("No address reads no password either")
  func noAddressReadsNothing() async throws {
    let reads = Reads()
    let content = try await PairingCode.content(
      authMode: .password, address: "", password: { await reads.read("x") })
    guard case .unavailable(.noAddress) = content else {
      Issue.record("expected noAddress, got \(content)")
      return
    }
    #expect(await reads.count == 0)
  }

  @Test("No password, or an empty one, is no code", arguments: [nil, ""] as [String?])
  func noPassword(_ stored: String?) async throws {
    let reads = Reads()
    let content = try await PairingCode.content(
      authMode: .both, address: "https://bb.example.com", password: { await reads.read(stored) })
    guard case .unavailable(.noPassword) = content else {
      Issue.record("expected noPassword, got \(content)")
      return
    }
  }

  @Test("A password and an address make a code")
  func code() async throws {
    let content = try await PairingCode.content(
      authMode: .password, address: "https://bb.example.com",
      password: { SecureString("dev-password") })
    guard case .code = content else {
      Issue.record("expected a code, got \(content)")
      return
    }
  }
}
