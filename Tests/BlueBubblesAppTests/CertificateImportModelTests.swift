//  CertificateImportModelTests
//  The TLS certificate section's read, staging and install, through faked doors.
//
//  What is asserted: the Keychain decides what is installed and the legacy files are only the
//  fallback; a dropped file is classified by its contents; the install stores, THEN records
//  provenance, as the operator, and is refused in words with no server; and a refusal is said
//  beside what is still installed rather than in place of it.

import BBCore
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore

@Suite("Certificate import model")
@MainActor
struct CertificateImportModelTests {

  private struct Refused: Error, LocalizedError {
    var errorDescription: String? { "The key does not match the certificate." }
  }

  /// What the doors were asked, in order.
  @MainActor
  final class Script {
    var calls: [String] = []
    var actors: [AuditActor?] = []
    var expirySeconds: Int? = 0
    var keychainHolds: Bool? = false
    var legacy: Date?? = nil
    var canStore = true
    var storeFails = false
    var files: [String: String] = [:]
  }

  private static let certificate = "-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----"
  private static let key = "-----BEGIN PRIVATE KEY-----\nBBBB\n-----END PRIVATE KEY-----"

  private func model(_ script: Script) -> CertificateImportModel {
    CertificateImportModel(
      doors: .init(
        recordedExpiry: {
          guard let seconds = script.expirySeconds else { throw ServerNotRunning() }
          return seconds
        },
        keychainHolds: { script.keychainHolds },
        legacyCertificate: { script.legacy },
        canStore: { script.canStore },
        store: { _ in
          script.calls.append("store")
          script.actors.append(AuditContext.current?.actor)
          if script.storeFails { throw Refused() }
        },
        recordProvenance: {
          script.calls.append("provenance")
          script.actors.append(AuditContext.current?.actor)
        },
        readFile: { script.files[$0.lastPathComponent] }))
  }

  private func url(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(name)
  }

  // MARK: - Reading

  @Test("A Keychain certificate with a recorded renewal date is the server's own")
  func keychainGenerated() async {
    let script = Script()
    script.keychainHolds = true
    script.expirySeconds = 2_000_000_000
    let page = model(script)
    await page.refresh()
    #expect(page.installed == .init(expires: Date(timeIntervalSince1970: 2_000_000_000)))
  }

  @Test("A Keychain certificate with no renewal date is the user's")
  func keychainImported() async {
    let script = Script()
    script.keychainHolds = true
    let page = model(script)
    await page.refresh()
    #expect(page.installed == .init(expires: nil))
  }

  @Test("The legacy files are the fallback, with their own expiry")
  func legacyFallback() async {
    let script = Script()
    let marker = Date(timeIntervalSince1970: 1_900_000_000)
    script.legacy = .some(marker)
    let page = model(script)
    await page.refresh()
    #expect(page.installed == .init(expires: marker))
  }

  @Test("Nothing in the Keychain and nothing on disk is nothing installed")
  func nothingInstalled() async {
    let script = Script()
    script.expirySeconds = nil
    script.keychainHolds = nil
    let page = model(script)
    await page.refresh()
    #expect(page.installed == nil)
  }

  // MARK: - Staging

  @Test("Each dropped file is classified by what it contains, whatever its order")
  func stagesByContents() {
    let script = Script()
    script.files = ["a.pem": Self.key, "b.pem": Self.certificate]
    let page = model(script)

    page.stage([url("a.pem"), url("b.pem")])

    #expect(page.privateKeyPEM == Self.key)
    #expect(page.certificatePEM == Self.certificate)
    #expect(page.canInstall)
    #expect(page.runner.outcome == nil)
  }

  @Test("A file that is not PEM, or cannot be read, is refused by name")
  func refusesNonPEM() {
    let script = Script()
    script.files = ["notes.txt": "hello"]
    let page = model(script)

    page.stage([url("notes.txt")])
    #expect(page.runner.failure?.contains("notes.txt is not a PEM file") == true)

    page.stage([url("missing.pem")])
    #expect(page.runner.failure == "missing.pem could not be read.")
    #expect(!page.hasStagedFile)
  }

  // MARK: - Installing

  @Test("Install stores, then records provenance, as the operator")
  func installOrder() async {
    let script = Script()
    script.files = ["c.pem": Self.certificate, "k.pem": Self.key]
    let page = model(script)
    page.stage([url("c.pem"), url("k.pem")])

    await page.install()

    #expect(script.calls == ["store", "provenance"])
    #expect(script.actors == [.operator, .operator])
    #expect(page.installed == .init(expires: nil))
    #expect(!page.hasStagedFile)
    #expect(page.runner.outcome == nil)
  }

  @Test("With no server the install is refused in words, and nothing is stored")
  func installWithoutServer() async {
    let script = Script()
    script.canStore = false
    script.files = ["c.pem": Self.certificate, "k.pem": Self.key]
    let page = model(script)
    page.stage([url("c.pem"), url("k.pem")])

    await page.install()

    #expect(script.calls.isEmpty)
    #expect(page.runner.failure?.contains("The server is not running") == true)
    #expect(page.hasStagedFile)
  }

  @Test("A refused install is said beside what is still installed, and keeps the files")
  func refusedInstall() async {
    let script = Script()
    script.keychainHolds = true
    script.storeFails = true
    script.files = ["c.pem": Self.certificate, "k.pem": Self.key]
    let page = model(script)
    await page.refresh()
    page.stage([url("c.pem"), url("k.pem")])

    await page.install()

    #expect(script.calls == ["store"])
    #expect(page.runner.failure == "The key does not match the certificate.")
    #expect(page.installed == .init(expires: nil))
    #expect(page.hasStagedFile)
  }
}
