//  SecretsEnvelope
//  The only way secrets leave this server, and the reason they can.
//
//  **The server password is both the gate and the key.** Exporting secrets requires typing
//  the password this server accepts, and the archive is encrypted with a key
//  derived from it. That is one decision doing two jobs on purpose:
//
//    - it proves the person exporting already has the credential that owns the server, so
//      the export grants them nothing they did not have;
//    - and it means the file is useless to whoever finds it later, which matters because a
//      ZIP is a thing people email themselves and leave in Downloads.
//
//  **A server with no password cannot export secrets at all.** Not "exports them in the
//  clear", not "asks for a different passphrase": refused. An empty password is the shipped
//  default and the state a fresh install sits in, so allowing it would mean the least
//  configured servers produce the most dangerous files. `PasswordPolicy` exempts the empty
//  string for its own good reasons; this is where that exemption stops.
//
//  The iteration count is stored in each envelope rather than assumed, so raising it does
//  not strand archives written under the old one. It is READ from a file that came from
//  outside this server, though, so `open` holds it to `acceptedIterations` before deriving
//  anything: a crafted archive asking for two billion rounds would hold an import for hours
//  on the hardware this targets, and one asking for a single round would be accepted as if
//  it were protection.
//
//  PBKDF2 rather than HKDF, and this is the distinction that matters when a KEY comes from
//  a PASSWORD: HKDF is a fast extract-and-expand over material that is already
//  high-entropy, and applying it to something a person typed hands an attacker an offline
//  guessing oracle at the speed of a hash. PBKDF2's work factor is the whole point. The salt
//  is random per export, so two exports of the same server under the same password do not
//  produce the same key.

import BBCore
import Crypto
import CryptoExtras
import Foundation

/// The encrypted `secrets.enc` member of an archive.
package struct SecretsEnvelope: Codable, Sendable {

  /// Bumped if the derivation, AAD binding, or cipher changes. Envelopes outside `1...currentVersion`
  /// are refused rather than attempted; see `open`.
  package static let currentVersion = 2

  /// Named in the file rather than implied by the version, so somebody reading an archive
  /// later can see what they are holding without this source.
  package static let algorithm = "PBKDF2-HMAC-SHA256+AES-256-GCM"

  /// 600,000, the OWASP recommendation for PBKDF2-HMAC-SHA256.
  ///
  /// Stored in the file rather than assumed, so raising it later does not strand archives
  /// made under an older count: `open` uses whatever the envelope says within
  /// `acceptedIterations`.
  package static let iterations = 600_000

  /// Floor for `acceptedIterations`: the earlier OWASP baseline for PBKDF2-HMAC-SHA256.
  package static let minimumIterations = 210_000

  /// Shortest salt `open` accepts before running PBKDF2. `seal` always writes 32 bytes.
  package static let minimumSaltBytes = 16

  /// The counts `open` will derive a key with.
  ///
  /// Leaves headroom to raise `iterations` without stranding archives while keeping the
  /// worst case an archive can ask for to a few seconds rather than hours.
  package static let acceptedIterations = minimumIterations...(iterations * 4)

  package let version: Int
  package let algorithm: String
  package let iterations: Int
  /// Base64. Random per export, so the same password over the same server twice yields two
  /// different keys.
  package let salt: Data
  package let nonce: Data
  package let ciphertext: Data
  package let tag: Data

  package enum Failure: BBError, Equatable, CustomStringConvertible {
    /// This server has no password, so there is nothing to gate the export with.
    case noServerPassword
    /// The password given is not the one this server accepts.
    case wrongPassword
    /// The archive carries an envelope version this build does not support.
    case unsupportedVersion(Int)
    /// The envelope names a cipher or KDF this build does not implement.
    case unsupportedAlgorithm(String)
    /// The envelope will not open with the password given. AES-GCM fails the same way for a
    /// wrong key and for an altered or truncated file, so this is either, and says so.
    case wrongPasswordOrDamaged
    /// The envelope asks for a key-derivation count outside `acceptedIterations`: no export
    /// of this format carries one, so the file was made or edited by something else.
    case implausibleIterations(Int)
    /// The system's secure random generator refused, so there is no salt to seal with.
    /// Carries the `OSStatus`.
    case randomUnavailable(Int32)

    package var code: String {
      switch self {
      case .noServerPassword: "export.no_server_password"
      case .wrongPassword: "export.wrong_password"
      case .unsupportedVersion: "export.unsupported_secrets_version"
      case .unsupportedAlgorithm: "export.unsupported_secrets_algorithm"
      case .wrongPasswordOrDamaged: "export.secrets_unopenable"
      case .implausibleIterations: "export.secrets_implausible_iterations"
      case .randomUnavailable: "export.random_unavailable"
      }
    }
    package var domain: Subsystem { .export }
    package var title: String { "The passwords and keys could not be read" }
    /// The CLI prints this, so it is the same sentence the app shows.
    package var description: String { body }

    package var body: String {
      switch self {
      case .noServerPassword:
        "This server has no password, so secrets cannot be exported. Set a server password "
          + "first: it is what the export is encrypted with."
      case .wrongPassword:
        "That is not this server's password."
      case .unsupportedVersion(let version):
        "This archive's secrets use an unsupported envelope format (version \(version)). "
          + "Update BlueBubbles or re-export the archive."
      case .unsupportedAlgorithm(let algorithm):
        "This archive's encrypted section uses an unsupported algorithm (\(algorithm))."
      case .wrongPasswordOrDamaged:
        "This password does not open the archive's encrypted sections. Use the password the "
          + "exporting server had when the archive was made; if that is the one you typed, the "
          + "file was damaged or changed after it was made."
      case .implausibleIterations(let count):
        "This archive's encrypted section asks for \(count) key-derivation rounds, which no "
          + "BlueBubbles export uses. The file was not made by this app or was modified."
      case .randomUnavailable(let status):
        "macOS could not provide secure random bytes to encrypt the export with (status "
          + "\(status)). Nothing was written; try again."
      }
    }
  }

  /// Encrypts `payload` under a key derived from the server password, binding the envelope
  /// header and `section` into AES-GCM associated data.
  ///
  /// - Parameter password: the password this server accepts. Refused when empty;
  ///   see the header.
  package static func seal(
    _ payload: Data, for section: ExportSection? = nil, withServerPassword password: String
  ) throws -> SecretsEnvelope {
    try seal(payload, for: section, withServerPassword: password, randomBytes: systemRandomBytes)
  }

  /// Fills a buffer from the system's CSPRNG and answers its status.
  ///
  /// The system generator, not `SystemRandomNumberGenerator` over a loop: this is key
  /// material and the platform's CSPRNG is the thing to ask.
  static func systemRandomBytes(_ buffer: UnsafeMutableRawBufferPointer) -> OSStatus {
    guard let base = buffer.baseAddress else { return errSecAllocate }
    return SecRandomCopyBytes(kSecRandomDefault, buffer.count, base)
  }

  /// `seal` with the random source named, so a test can make it refuse.
  static func seal(
    _ payload: Data, for section: ExportSection? = nil, withServerPassword password: String,
    randomBytes: (UnsafeMutableRawBufferPointer) -> OSStatus
  ) throws -> SecretsEnvelope {
    guard !password.isEmpty else { throw Failure.noServerPassword }

    // The status is CHECKED: a refusal leaves the buffer as it was, all zeroes, and sealing
    // under a zero salt would write a file that looks protected and derives the same key as
    // every other such file sealed under the same password.
    var salt = Data(count: 32)
    let status = salt.withUnsafeMutableBytes(randomBytes)
    guard status == errSecSuccess else { throw Failure.randomUnavailable(status) }

    let key = try derive(password: password, salt: salt, iterations: iterations)
    let aad = associatedData(
      version: currentVersion, algorithm: algorithm, iterations: iterations, salt: salt,
      section: section)
    let sealed = try AES.GCM.seal(payload, using: key, authenticating: aad)
    return SecretsEnvelope(
      version: currentVersion,
      algorithm: algorithm,
      iterations: iterations,
      salt: salt,
      nonce: Data(sealed.nonce),
      ciphertext: sealed.ciphertext,
      tag: sealed.tag
    )
  }

  /// Decrypts, validating the envelope header, algorithm, salt length, and iteration count
  /// before deriving the key and authenticating the header + `section` via AES-GCM AAD.
  ///
  /// A wrong password and a damaged file are one failure, because AES-GCM cannot tell them
  /// apart: a bad key and a bad ciphertext both fail the tag. Nothing can check the password
  /// first either, since the key is the EXPORTING server's password, which an import onto
  /// another Mac has no copy of. So the sentence names both causes rather than guessing one.
  package func open(withPassword password: String, for section: ExportSection? = nil) throws
    -> Data
  {
    guard version == Self.currentVersion else {
      throw Failure.unsupportedVersion(version)
    }
    guard algorithm == Self.algorithm else {
      throw Failure.unsupportedAlgorithm(algorithm)
    }
    guard salt.count >= Self.minimumSaltBytes else {
      throw Failure.wrongPasswordOrDamaged
    }
    // Before the derivation, which is the expensive part: the count is the file's to state
    // and this server's to bound. See the header.
    guard Self.acceptedIterations.contains(iterations) else {
      throw Failure.implausibleIterations(iterations)
    }
    let key = try Self.derive(password: password, salt: salt, iterations: iterations)
    let aad = Self.associatedData(
      version: version, algorithm: algorithm, iterations: iterations, salt: salt, section: section)
    do {
      let box = try AES.GCM.SealedBox(
        nonce: AES.GCM.Nonce(data: nonce), ciphertext: ciphertext, tag: tag)
      return try AES.GCM.open(box, using: key, authenticating: aad)
    } catch {
      throw Failure.wrongPasswordOrDamaged
    }
  }

  /// Authenticated associated data binding the envelope header and archive section so a
  /// ciphertext cannot be transplanted across sections or have its header fields altered.
  private static func associatedData(
    version: Int, algorithm: String, iterations: Int, salt: Data, section: ExportSection?
  ) -> Data {
    var data = Data()
    func appendField(_ value: Data) {
      var length = UInt32(value.count).bigEndian
      withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
      data.append(value)
    }
    appendField(Data("bb-secrets-envelope".utf8))
    appendField(Data(String(version).utf8))
    appendField(Data(algorithm.utf8))
    appendField(Data(String(iterations).utf8))
    appendField(Data((section?.rawValue ?? "").utf8))
    appendField(salt)
    return data
  }

  private static func derive(password: String, salt: Data, iterations: Int) throws
    -> SymmetricKey
  {
    try KDF.Insecure.PBKDF2.deriveKey(
      from: Data(password.utf8),
      salt: salt,
      using: .sha256,
      outputByteCount: 32,
      rounds: iterations
    )
  }
}
