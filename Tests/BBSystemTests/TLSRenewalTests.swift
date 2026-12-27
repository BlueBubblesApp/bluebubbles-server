//  TLSRenewalTests
//  What a renewal writes, and the two loops that happen when it writes only half of it.
//
//  Neither failure these cover is visible from the outside: every renewal SUCCEEDS, the
//  server binds TLS, and nothing is logged as wrong.
//
//    - A renewal handed only the disk store replaces Keychain-resident material on disk and
//      leaves it alone in the Keychain, which is the store read first. The server goes on
//      serving the certificate it has just decided to replace.
//    - A renewal that does not advance `tls_certificate_expires_at` leaves the renewal clock
//      at the previous value, so `needsRenewal` stays true for the life of the install.
//
//  The invariant that catches both, and the one worth stating: after a renewal, EVERY store
//  holds the new material and the recorded expiry is the new certificate's.

import BBBuiltIns
import BBCertificates
import BBCore
import BBPersistence
import BBServiceKit
import BBSettings
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BBSystem

@Suite("TLS renewal")
struct TLSRenewalTests {

  private func makeScope(_ secrets: InMemorySecretStore) async throws -> (
    ScopedSettings, SettingsStore
  ) {
    let store = try await TestSettings.store(secrets: secrets)
    try await store.set(Settings.useCustomCertificate, to: true)
    return (
      ScopedSettings(
        store: store, manifest: BuiltInManifests.http, secretKeys: Settings.secretKeys),
      store
    )
  }

  private func diskStore() -> CertificateStore {
    CertificateStore(
      directory: URL(fileURLWithPath: NSTemporaryDirectory())
        .appendingPathComponent("bb-tls-renew-\(UUID().uuidString)", isDirectory: true))
  }

  private func material() throws -> CertificateStore.Material {
    let generated = try CertificateAuthority.selfSigned(hostnames: ["localhost"])
    return CertificateStore.Material(
      certificatePEM: generated.certificatePEM, privateKeyPEM: generated.privateKeyPEM)
  }

  /// Marks the installed certificate as ours and already due, which is what makes the
  /// renewer act. A past date is deliberate: `needsRenewal` compares against a window, so
  /// "expired" and "due" take the same branch and the past one cannot be mistaken for luck.
  private func markDue(_ settings: SettingsStore) async throws {
    try await settings.set(
      Settings.tlsCertificateOrigin, to: TLSCertificateOrigin.selfSigned.rawValue)
    try await settings.set(
      Settings.tlsCertificateExpiresAt, to: Int(Date().timeIntervalSince1970) - 60)
  }

  @Test("A renewal replaces the material in the Keychain, not only on disk")
  func renewalWritesThroughToTheKeychain() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    let original = try material()
    try await keychain.install(original)
    try await markDue(store)

    let bound = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    let renewed = try #require(bound)
    #expect(renewed != original, "the certificate was due and should have been replaced")
    // The store that is read FIRST has to hold it, or the next start serves the previous
    // one.
    #expect(try await keychain.load() == renewed)
    // Nothing was written back to disk. The files are an adoption source, not a second store.
    #expect(disk.exists == false)
  }

  /// The SAN is the whole point of a certificate this server generates, so the renewal must
  /// keep it.
  ///
  /// `generate` passes the published address into `hostnames(publishedAddress:)`; a renewal
  /// calling `hostnames()` with no argument covers `localhost` and the Mac's `.local` name and
  /// nothing else. On the one deployment this feature exists for (dynamic DNS, where the
  /// server terminates TLS itself rather than a tunnel doing it) the certificate would stop
  /// matching the name clients dial at the moment it renewed, and nothing would say so:
  /// renewal logs success and the server binds TLS.
  @Test("A renewed certificate still covers the published address")
  func renewalKeepsThePublishedAddress() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    try await store.set(Settings.serverAddress, to: "https://bb.example.com")
    try await keychain.install(try material())
    try await markDue(store)

    let renewed = try #require(
      await TLSProvisioning.material(
        settings: scope, store: disk, keychain: keychain, alerts: nil,
        logger: Logger(label: "test")))

    let names = try CertificateAuthority.subjectAlternativeNames(
      certificatePEM: renewed.certificatePEM)
    #expect(
      names.contains("bb.example.com"),
      "a renewed certificate must still match the address clients dial; got \(names)")
    // And the local names are not lost in the process.
    #expect(names.contains("localhost"))
  }

  @Test("A renewal advances the clock, so the next start does not renew again")
  func renewalAdvancesTheRecordedExpiry() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    try await keychain.install(try material())
    try await markDue(store)

    let first = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    let recorded = await store.get(Settings.tlsCertificateExpiresAt)
    #expect(
      recorded > Int(Date().timeIntervalSince1970),
      "the recorded expiry is still in the past, so every start will renew again")

    // The actual symptom, asserted as a symptom: run it again and nothing should change.
    let second = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))
    #expect(first == second, "a second start renewed a certificate that was not due")
    #expect(await store.get(Settings.tlsCertificateExpiresAt) == recorded)
  }

  /// The one-way door. Files left by an older build (or by the Electron server, which used
  /// the same directory) are read once, moved in, and removed.
  @Test("Material found on disk is adopted into the Keychain and the files are removed")
  func diskMaterialIsAdopted() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    let existing = try material()
    try disk.install(existing)
    // No marker: the rule an older build used for "the user installed this".

    let bound = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    #expect(bound == existing, "adoption must not change what is served")
    #expect(try await keychain.load() == existing)
    #expect(disk.exists == false)
    // Provenance has to be carried across, or the renewer loses the one rule that protects a
    // certificate somebody paid for.
    #expect(
      await store.get(Settings.tlsCertificateOrigin) == TLSCertificateOrigin.imported.rawValue)
  }

  /// A marker present means this server generated it, and that has to survive the move too;
  /// otherwise an adopted self-signed certificate is recorded as the user's own and is never
  /// renewed again.
  @Test("Adoption carries the expiry marker across as self-signed")
  func adoptionCarriesSelfSignedProvenance() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    try disk.install(try material())
    // Far enough out that it is not also due for renewal, which would confuse the assertion.
    let expiry = Date().addingTimeInterval(60 * 60 * 24 * 365)
    try disk.recordExpiration(expiry)

    _ = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    #expect(
      await store.get(Settings.tlsCertificateOrigin) == TLSCertificateOrigin.selfSigned.rawValue)
    #expect(
      await store.get(Settings.tlsCertificateExpiresAt) == Int(expiry.timeIntervalSince1970))
    #expect(disk.exists == false)
  }

  /// A record written by the import view or the migration runner is better evidence than a
  /// file that may predate either, so adoption must not overwrite one.
  @Test("Adoption does not overwrite provenance that is already recorded")
  func adoptionRespectsAnExistingRecord() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    try disk.install(try material())
    // A marker on disk says "self-signed"…
    try disk.recordExpiration(Date().addingTimeInterval(60 * 60 * 24 * 365))
    // …but the settings say the user imported it, and those win.
    try await store.set(
      Settings.tlsCertificateOrigin, to: TLSCertificateOrigin.imported.rawValue)
    try await store.set(Settings.tlsCertificateExpiresAt, to: 1)

    _ = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    #expect(
      await store.get(Settings.tlsCertificateOrigin) == TLSCertificateOrigin.imported.rawValue)
  }

  /// A store that accepts nothing, standing in for the failure this cannot afford to get
  /// wrong: a signed build whose provisioning profile did not embed, a locked Keychain, a
  /// `keychain-access-groups` mismatch. All of them surface here as a throwing `set`.
  private final class RefusingSecretStore: SecretStore, @unchecked Sendable {
    struct Refused: Error {}
    func get(_ key: String) throws -> String? { nil }
    func set(_ key: String, value: String) throws { throw Refused() }
    func delete(_ key: String) throws {}
  }

  /// The failure that must not cost the user their HTTPS.
  ///
  /// Adoption is an optimization: the certificate already works where it is. A Keychain that
  /// refuses the write leaves the server exactly where it was, which means serving TLS from
  /// the files, not falling back to plaintext over a certificate it just read successfully.
  @Test("A Keychain that refuses the write keeps the files and still serves TLS")
  func failedAdoptionKeepsTheFilesAndBinds() async throws {
    let (scope, _) = try await makeScope(InMemorySecretStore())
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: RefusingSecretStore())

    let existing = try material()
    try disk.install(existing)

    let bound = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    #expect(bound == existing, "HTTPS must not be dropped over a store that refused a copy")
    #expect(disk.exists, "the files are the only copy and must survive")
    #expect(try disk.load() == existing)
  }

  @Test("Generating a certificate populates the Keychain, not just the files")
  func generationPopulatesTheKeychain() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    // Nothing anywhere: the fresh-install path.
    #expect(disk.exists == false)
    #expect(await keychain.exists() == false)

    let generated = try #require(
      await TLSProvisioning.material(
        settings: scope, store: disk, keychain: keychain, alerts: nil,
        logger: Logger(label: "test")))

    #expect(try await keychain.load() == generated)
    #expect(disk.exists == false, "generation must not create files")
    // And it says what it is, so the renewer may act on it later.
    #expect(
      await store.get(Settings.tlsCertificateOrigin) == TLSCertificateOrigin.selfSigned.rawValue)
    #expect(await store.get(Settings.tlsCertificateExpiresAt) > Int(Date().timeIntervalSince1970))
  }

  /// The direction that must never invert, asserted through the whole path rather than on
  /// the origin enum alone: a certificate somebody paid for is not ours to replace, however
  /// close to expiry it is.
  @Test("An imported certificate is never renewed, even when it is due")
  func importedIsNeverRenewed() async throws {
    let secrets = InMemorySecretStore()
    let (scope, store) = try await makeScope(secrets)
    let disk = diskStore()
    defer { disk.clear() }
    let keychain = CertificateKeychainStore(secrets: secrets)

    let theirs = try material()
    try await keychain.install(theirs)
    try await store.set(
      Settings.tlsCertificateOrigin, to: TLSCertificateOrigin.imported.rawValue)
    try await store.set(
      Settings.tlsCertificateExpiresAt, to: Int(Date().timeIntervalSince1970) - 60)

    let bound = await TLSProvisioning.material(
      settings: scope, store: disk, keychain: keychain, alerts: nil,
      logger: Logger(label: "test"))

    #expect(bound == theirs)
    #expect(try await keychain.load() == theirs)
  }
}

@Suite("Certificate provenance")
struct CertificateProvenanceTests {

  /// An imported certificate records an expiry of 0, so "a positive expiry" could not see its
  /// record, and adopting files over it replaced the user's own certificate's provenance.
  @Test("A recorded origin is never overwritten, an imported one included")
  func recordedOriginWins() {
    let marker = Date(timeIntervalSince1970: 1_900_000_000)
    #expect(CertificateProvenance.toRecord(marker: marker, recordedOrigin: "imported") == nil)
    #expect(CertificateProvenance.toRecord(marker: nil, recordedOrigin: "self-signed") == nil)
  }

  @Test("With nothing recorded, the marker decides")
  func markerDecides() throws {
    let marker = Date(timeIntervalSince1970: 1_900_000_000)
    let generated = try #require(CertificateProvenance.toRecord(marker: marker, recordedOrigin: ""))
    #expect(generated.origin == .selfSigned)
    #expect(generated.expiresAt == 1_900_000_000)
    let own = try #require(CertificateProvenance.toRecord(marker: nil, recordedOrigin: ""))
    #expect(own.origin == .imported)
    #expect(own.expiresAt == 0)
  }

  @Test("Published IPv4 and IPv6 addresses become IP SANs rather than DNS SANs")
  func subjectAlternativeNamesSplitAddressesFromHostnames() throws {
    let ipv4 = TLSProvisioning.subjectAlternativeNames(publishedAddress: "https://192.0.2.10:1234")
    #expect(ipv4.addresses.contains("192.0.2.10"))
    #expect(!ipv4.hostnames.contains("192.0.2.10"))

    let ipv6 = TLSProvisioning.subjectAlternativeNames(
      publishedAddress: "https://[2001:db8::42]:1234")
    #expect(ipv6.addresses.contains("2001:db8::42"))
    #expect(!ipv6.hostnames.contains("2001:db8::42"))

    let dns = TLSProvisioning.subjectAlternativeNames(
      publishedAddress: "https://bb.example.test:1234")
    #expect(dns.hostnames.contains("bb.example.test"))
    #expect(!dns.addresses.contains("bb.example.test"))

    // Confirm IPv4 and IPv6 addresses encode cleanly into a generated self-signed cert.
    let generated = try CertificateAuthority.selfSigned(
      hostnames: ["localhost"], addresses: ["127.0.0.1", "::1", "2001:db8::42"])
    #expect(generated.certificatePEM.contains("BEGIN CERTIFICATE"))
  }
}
