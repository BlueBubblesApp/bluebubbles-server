//  CertificateStore
//  Where the server's TLS material lives on disk.
//
//  Same layout as the Electron server, so an existing install's certificates are found where
//  they already are: `~/Library/Application Support/bluebubbles-server/Certs/server.pem` and
//  `server.key`, both PEM, plus an `expiration.txt` marker. The paths are part of the
//  migration surface: someone who pointed their DNS at a certificate they installed by hand
//  must not have to install it again.
//
//  **This is not where the running server keeps its certificate.** The Keychain is;
//  see `CertificateKeychainStore`. What remains here is the READ half: `TLSProvisioning`
//  consults these paths when the Keychain is empty, adopts what it finds, and calls `clear()`.
//  `install` and `recordExpiration` survive for the tests that build such an install, and for
//  nothing else. Do not add a caller that writes here at runtime; a second store means a
//  renewal can update one copy while the reader consults the other.
//
//  The `0700` directory and `0600` key still apply while the files exist, which is the same
//  protection SSH gives `~/.ssh/id_*`: enough against another user, and nothing at all
//  against another process running as this one. That gap is why the material moved.
//
//  See `docs/agents/architecture.md`.

import BBCore
import Darwin
import Foundation
import Logging

package struct CertificateStore: Sendable {

  package enum StoreError: BBError, Equatable, LocalizedError {
    case missing(path: String)
    case unreadable(path: String, reason: String)
    case notAPEM(path: String)

    package var errorDescription: String? {
      switch self {
      case .missing(let path):
        "No certificate at \(path)"
      case .unreadable(let path, let reason):
        "Could not read \(path): \(reason)"
      case .notAPEM(let path):
        "\(path) is not a PEM file: it should begin with -----BEGIN"
      }
    }
  }

  /// A certificate and its key, as PEM text.
  package struct Material: Sendable, Equatable {
    package let certificatePEM: String
    package let privateKeyPEM: String

    package init(certificatePEM: String, privateKeyPEM: String) {
      self.certificatePEM = certificatePEM
      self.privateKeyPEM = privateKeyPEM
    }
  }

  package let directory: URL
  private let logger: Logger

  package init(
    directory: URL? = nil,
    logger: Logger = Logger(label: "bluebubbles.certificates")
  ) {
    self.directory = directory ?? Self.defaultDirectory
    self.logger = logger
  }

  /// The Electron server's own location, unchanged, and this server's too, which is why
  /// material being present here does not by itself mean an install is an upgrade.
  package static var defaultDirectory: URL { ApplicationSupport.certificates }

  package var certificateURL: URL { directory.appendingPathComponent("server.pem") }
  package var privateKeyURL: URL { directory.appendingPathComponent("server.key") }
  package var expirationURL: URL { directory.appendingPathComponent("expiration.txt") }

  package var exists: Bool {
    FileManager.default.fileExists(atPath: certificateURL.path)
      && FileManager.default.fileExists(atPath: privateKeyURL.path)
  }

  // MARK: - Reading

  package func load() throws -> Material {
    let certificate = try read(certificateURL)
    let key = try read(privateKeyURL)
    return Material(certificatePEM: certificate, privateKeyPEM: key)
  }

  private func read(_ url: URL) throws -> String {
    guard FileManager.default.fileExists(atPath: url.path) else {
      throw StoreError.missing(path: url.path)
    }
    let contents: String
    do {
      contents = try String(contentsOf: url, encoding: .utf8)
    } catch {
      throw StoreError.unreadable(path: url.path, reason: String(describing: error))
    }
    // Checked here rather than at bind time. NIOSSL's error for a non-PEM file is
    // opaque, and "your certificate is not a PEM" is a thing a person can act on.
    guard contents.contains("-----BEGIN") else {
      throw StoreError.notAPEM(path: url.path)
    }
    return contents
  }

  // MARK: - Writing

  /// Installs a certificate and key, replacing whatever was there.
  ///
  /// Validated BEFORE anything is written: a half-installed pair (new certificate, old
  /// key) fails the TLS handshake for every client, and the user's next move is to
  /// restart the server, which does not fix it.
  package func install(_ material: Material) throws {
    guard material.certificatePEM.contains("-----BEGIN") else {
      throw StoreError.notAPEM(path: certificateURL.path)
    }
    guard material.privateKeyPEM.contains("-----BEGIN") else {
      throw StoreError.notAPEM(path: privateKeyURL.path)
    }

    try createDirectory()
    // The certificate is public; the key is not, and is written `0600`: the same
    // protection SSH gives a private key.
    try write(material.certificatePEM, to: certificateURL, permissions: 0o644)
    try write(material.privateKeyPEM, to: privateKeyURL, permissions: 0o600)

    logger.info(
      "Installed a TLS certificate",
      metadata: [
        "path": .string(certificateURL.path)
      ])
  }

  /// Records when the certificate expires, so renewal can be checked without parsing it.
  package func recordExpiration(_ date: Date) throws {
    try createDirectory()
    try write(
      String(Int(date.timeIntervalSince1970)),
      to: expirationURL,
      permissions: 0o644
    )
  }

  package func recordedExpiration() -> Date? {
    guard let text = try? String(contentsOf: expirationURL, encoding: .utf8),
      let seconds = TimeInterval(text.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return nil }
    return Date(timeIntervalSince1970: seconds)
  }

  /// Removes the stored material. Used when regenerating a self-signed certificate.
  package func clear() {
    for url in [certificateURL, privateKeyURL, expirationURL] {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private func createDirectory() throws {
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    // Re-applied on an existing directory: `createDirectory` does not change the
    // permissions of one that is already there, and an install upgraded from a build
    // that created it `0755` would otherwise keep them.
    try? FileManager.default.setAttributes(
      [.posixPermissions: 0o700], ofItemAtPath: directory.path
    )
  }

  private func write(_ contents: String, to url: URL, permissions: Int) throws {
    // Create a sibling temp file with explicit permissions via `open` (never mutating the
    // process-wide `umask`), write all bytes, enforce mode in case the process umask masked
    // bits, then atomically rename into place.
    let tempURL = url.deletingLastPathComponent()
      .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(permissions))
    guard fd >= 0 else {
      throw StoreError.unreadable(
        path: url.path, reason: String(cString: strerror(errno)))
    }
    var closed = false
    var renamed = false
    defer {
      if !closed { close(fd) }
      if !renamed { unlink(tempURL.path) }
    }
    do {
      let data = Data(contents.utf8)
      try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
          let result = Darwin.write(fd, base.advanced(by: written), raw.count - written)
          if result < 0 {
            if errno == EINTR { continue }
            throw StoreError.unreadable(path: url.path, reason: String(cString: strerror(errno)))
          }
          written += result
        }
      }
      if fchmod(fd, mode_t(permissions)) != 0 {
        throw StoreError.unreadable(path: url.path, reason: String(cString: strerror(errno)))
      }
      close(fd)
      closed = true
      guard rename(tempURL.path, url.path) == 0 else {
        throw StoreError.unreadable(path: url.path, reason: String(cString: strerror(errno)))
      }
      renamed = true
    } catch let error as StoreError {
      throw error
    } catch {
      throw StoreError.unreadable(path: url.path, reason: String(describing: error))
    }
  }
}

extension CertificateStore.StoreError {
  package var code: String {
    switch self {
    case .missing: "certificate.missing"
    case .unreadable: "certificate.unreadable"
    case .notAPEM: "certificate.not_a_p_e_m"
    }
  }

  package var domain: Subsystem { .tls }

  package var title: String { "The configured certificate could not be used" }

  package var body: String { errorDescription ?? "This failed and reported no reason." }
}
