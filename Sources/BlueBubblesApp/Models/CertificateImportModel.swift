//  CertificateImportModel
//  What the TLS certificate section reads and stages, and the install, off the view.
//
//  Three things that sat on `CertificateImportView` as `private func`s with a status enum of
//  its own beside an `ActionRunner`:
//
//  - **What is installed.** The Keychain is where the server reads from, so it decides; disk is
//    consulted only as the fallback, the same order `TLSProvisioning` uses, so this screen
//    cannot report "none" for a server that is happily serving TLS. An expiry is recorded
//    only for a certificate this server generated, and nil is "yours, and not ours to renew".
//  - **Which dropped file is which**, decided by reading it, never by extension or drop order:
//    a certificate and a key are both PEM, and installing them the wrong way round fails the
//    handshake with nothing useful reported anywhere.
//  - **The install**: validated, stored and verified by reading back, then the provenance that
//    stops the renewer replacing it, last. The order is `ImportedCertificate`'s; this runs it.
//
//  What a drop or an install REFUSED is the runner's outcome, said under the section; what is
//  installed is `installed`. They were one `Status` enum, so a refused drop replaced the line
//  saying a certificate was installed, which it still was. `CertificateImportModelTests`
//  drives all three through doors a test supplies.

import BBCertificates
import BBSettings
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation
import Observation

@MainActor
@Observable
final class CertificateImportModel {

  /// A certificate the server holds, and the renewal date when it is one the server made.
  struct Installed: Equatable {
    /// Nil for a certificate the user installed: the server will not replace it.
    let expires: Date?
  }

  struct Doors {
    /// The recorded renewal date, in seconds; zero for an imported certificate. Throws with no
    /// server.
    let recordedExpiry: @MainActor () async throws -> Int
    /// Whether the Keychain holds a certificate; nil with no server.
    let keychainHolds: @MainActor () async -> Bool?
    /// What an older build left in `Certs/`: nil when nothing is there, otherwise the expiry
    /// its marker recorded, if any.
    let legacyCertificate: @MainActor () -> Date??
    /// Whether there is anywhere to store a certificate: the Keychain and the settings store
    /// both exist only with a server.
    let canStore: @MainActor () -> Bool
    /// Validates and stores the material in the Keychain, clearing the legacy files.
    let store: @MainActor (CertificateStore.Material) async throws -> Void
    /// Records that the certificate is the user's own, so the renewer leaves it alone.
    let recordProvenance: @MainActor () async throws -> Void
    /// A dropped file's text, or nil when it is too large or cannot be read as UTF-8.
    var readFile: @MainActor (URL) -> String? = CertificateImportModel.readBoundedPEM
  }

  private let doors: Doors

  /// The install's busy flag, and what a drop or an install refused, run as the operator.
  let runner = ActionRunner()

  private(set) var certificatePEM: String?
  private(set) var privateKeyPEM: String?
  /// Nil when no certificate is installed, or before the first read.
  private(set) var installed: Installed?

  init(doors: Doors) {
    self.doors = doors
  }

  var hasStagedFile: Bool { certificatePEM != nil || privateKeyPEM != nil }

  /// Install needs both halves, and is refused while one is already running: a second click
  /// would write the same material twice and clear the files under the first write.
  var canInstall: Bool { certificatePEM != nil && privateKeyPEM != nil && !runner.isRunning }

  // MARK: - Reading

  /// Reads what is installed: the Keychain first, the legacy files as the fallback.
  func refresh() async {
    // A glance at the renewal date, not the content: with no server it is unknown, and the
    // Keychain read below says on its own whether anything is installed.
    let seconds = try? await doors.recordedExpiry()
    let recorded = seconds.flatMap { $0 > 0 ? Date(timeIntervalSince1970: TimeInterval($0)) : nil }
    if await doors.keychainHolds() == true {
      installed = Installed(expires: recorded)
      return
    }
    guard let legacyExpiry = doors.legacyCertificate() else {
      installed = nil
      return
    }
    installed = Installed(expires: recorded ?? legacyExpiry)
  }

  // MARK: - Staging

  /// Stages each dropped file as the certificate or the key, by what it contains.
  func stage(_ urls: [URL]) {
    for url in urls { stage(url) }
  }

  /// Maximum size accepted for a dropped PEM file (1 MiB) so an accidental large drop never
  /// blocks the main actor.
  private static let maximumPEMBytes = 1_048_576

  private static func readBoundedPEM(at url: URL) -> String? {
    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
      values.isRegularFile == true,
      let size = values.fileSize, size > 0, size <= maximumPEMBytes
    else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }

  private func stage(_ url: URL) {
    guard let contents = doors.readFile(url) else {
      runner.report(.failed("\(url.lastPathComponent) could not be read."))
      return
    }
    let hasKey = contents.contains("PRIVATE KEY-----")
    let hasCertificate = contents.contains("BEGIN CERTIFICATE-----")
    if hasKey { privateKeyPEM = contents }
    if hasCertificate { certificatePEM = contents }
    if !hasKey && !hasCertificate {
      runner.report(
        .failed("\(url.lastPathComponent) is not a PEM file. It should start with -----BEGIN."))
    }
  }

  // MARK: - Installing

  func install() async {
    guard let certificatePEM, let privateKeyPEM else { return }
    // Refused rather than half-done. The Keychain is the only store, so with no server there
    // is nowhere to put this: writing the files instead would produce a certificate that the
    // next start adopts and the user never sees confirmed.
    guard doors.canStore() else {
      runner.report(
        .failed(
          "The server is not running, so the certificate cannot be stored. Start it and "
            + "import again."))
      return
    }
    let material = CertificateStore.Material(
      certificatePEM: certificatePEM, privateKeyPEM: privateKeyPEM)
    await runner.perform {
      try await doors.store(material)
      try await doors.recordProvenance()
      self.certificatePEM = nil
      self.privateKeyPEM = nil
      installed = Installed(expires: nil)
      // The installed line says it; nothing more to add under it.
      return nil
    }
  }
}

extension CertificateImportModel.Doors {

  /// The running app's Keychain store, settings and legacy files.
  @MainActor
  static func live(_ model: AppModel) -> Self {
    let legacyFiles = CertificateStore()
    return Self(
      recordedExpiry: { try await model.settings.get(Settings.tlsCertificateExpiresAt) },
      keychainHolds: {
        guard let keychain = model.security.certificates else { return nil }
        return await keychain.exists()
      },
      legacyCertificate: { legacyFiles.exists ? .some(legacyFiles.recordedExpiration()) : nil },
      canStore: { model.security.certificates != nil && model.settings.isAvailable },
      store: { material in
        try await ImportedCertificate.install(
          material, keychain: model.security.certificates.orServerNotRunning(),
          legacyFiles: legacyFiles)
      },
      recordProvenance: { try await model.settings.write(ImportedCertificate.provenance) })
  }
}
