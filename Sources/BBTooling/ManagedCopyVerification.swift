//  ManagedCopyVerification
//  Whether the program this server downloaded is still the program it downloaded.
//
//  An install is verified once, when it arrives: the archive's digest, then the executable's
//  signature. After that the file sits in Application Support, which anything running as the
//  user can write, and the server runs it at every start with the user's access. Without a
//  second look, replacing that one file is how a foothold that can write a file becomes a
//  program that runs at every launch, under a name the person installed on purpose.
//
//  So a managed copy is checked again before it is handed to a service, by the same rule
//  that admitted it:
//
//  - A tool whose vendor signs (`.pinnedTeam`, `.trustOnFirstUse`) must still satisfy the
//    Developer ID requirement for that team. That answer is anchored in Apple's root, not in
//    anything stored beside the file.
//  - Every file whose digest was recorded at install must still hash to it. For a vendor
//    that does not sign, this is the whole check. It is weaker, and the header says so
//    rather than implying otherwise: the record lives in the same directory as the file, so
//    it stops a replaced binary and not somebody who also rewrites the record.
//
//  Only the managed copy. A copy found on this Mac or one the person pointed at was never
//  this server's to vouch for: a Homebrew build is signed by nobody in particular, so there
//  is no identity to hold it to.
//
//  The verdict is remembered against what `stat` says about the files, change time included,
//  so the steady state is one `stat` per file and a replaced file is always looked at again.

import BBCore
import BBDiagnostics
import BBServiceKit
import Crypto
import Foundation

/// What `stat` says about a file, as far as "has this changed" goes.
///
/// The change time is the member that matters: writing a file, replacing it or restoring its
/// modification date all move it, and nothing short of setting the clock moves it back.
struct FileStamp: Sendable, Equatable {
  let device: Int64
  let inode: UInt64
  let size: Int64
  let modified: Int64
  let modifiedNanoseconds: Int64
  let changed: Int64
  let changedNanoseconds: Int64

  /// Nil when the file cannot be read, which is a change in itself.
  init?(path: String) {
    var information = stat()
    guard stat(path, &information) == 0 else { return nil }
    device = Int64(information.st_dev)
    inode = UInt64(information.st_ino)
    size = Int64(information.st_size)
    modified = Int64(information.st_mtimespec.tv_sec)
    modifiedNanoseconds = Int64(information.st_mtimespec.tv_nsec)
    changed = Int64(information.st_ctimespec.tv_sec)
    changedNanoseconds = Int64(information.st_ctimespec.tv_nsec)
  }
}

/// A file's SHA-256, streamed.
enum FileDigest {
  /// Throws on a read error rather than hashing what was read so far: a digest of a
  /// truncated file is a digest of a file that never existed.
  static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
      hasher.update(data: chunk)
    }
    return hasher.finalize().hexString()
  }
}

/// Checks a managed install against the rule that admitted it.
///
/// A value with one closure, so a test can stand in for a Developer ID signature it has no
/// way to produce.
package struct ManagedCopyVerifier: Sendable {

  /// Why the copy must not be run, as the end of a sentence, or nil when it is intact.
  package let failure:
    @Sendable (
      _ descriptor: ManagedToolDescriptor, _ installed: InstalledBuild, _ pinnedTeamID: String?
    ) -> String?

  package init(
    failure: @escaping @Sendable (ManagedToolDescriptor, InstalledBuild, String?) -> String?
  ) {
    self.failure = failure
  }

  /// The executable and the companions installed beside it: everything a service is handed.
  static func files(of descriptor: ManagedToolDescriptor, installed: InstalledBuild) -> [String] {
    let directory = (installed.executablePath as NSString).deletingLastPathComponent
    let companions = descriptor.companionExecutables.map { directory + "/" + $0 }
    return [installed.executablePath]
      + companions.filter { FileManager.default.fileExists(atPath: $0) }
  }

  /// The digests to record for an install that has just been put in place.
  static func digests(
    of descriptor: ManagedToolDescriptor, executable: URL
  ) throws -> [String: String] {
    var digests: [String: String] = [:]
    let directory = executable.deletingLastPathComponent()
    let names = [executable.lastPathComponent] + descriptor.companionExecutables
    for name in names {
      let file = directory.appendingPathComponent(name)
      guard FileManager.default.fileExists(atPath: file.path) else { continue }
      digests[name] = try FileDigest.sha256(of: file)
    }
    return digests
  }

  package static let standard = ManagedCopyVerifier { descriptor, installed, pinnedTeamID in
    if let reason = signatureFailure(descriptor, installed: installed, pinnedTeamID: pinnedTeamID) {
      return reason
    }
    return digestFailure(descriptor, installed: installed)
  }

  /// The vendor's signature, where the vendor signs. Checked for the main executable and
  /// every installed companion; unsigned tools skip this check.
  private static func signatureFailure(
    _ descriptor: ManagedToolDescriptor, installed: InstalledBuild, pinnedTeamID: String?
  ) -> String? {
    let team: String?
    switch descriptor.signature {
    case .unsigned: return nil
    case .pinnedTeam(let expected): team = expected
    case .trustOnFirstUse: team = pinnedTeamID ?? installed.teamID
    }
    for path in files(of: descriptor, installed: installed) {
      do {
        try CodeSignature.satisfiesDeveloperID(path, teamID: team, toolID: descriptor.id)
      } catch ToolError.signatureInvalid(_, let reason) {
        return "its code signature is no longer the vendor's (\(reason))"
      } catch {
        return "its code signature could not be checked"
      }
    }
    return nil
  }

  /// Every file recorded at install still hashes to what was recorded.
  ///
  /// An install recorded before digests were kept has nothing to compare and passes; it
  /// gains them the next time it is installed or updated.
  private static func digestFailure(
    _ descriptor: ManagedToolDescriptor, installed: InstalledBuild
  ) -> String? {
    guard let recorded = installed.executableDigests else { return nil }
    for path in files(of: descriptor, installed: installed) {
      let name = (path as NSString).lastPathComponent
      guard let expected = recorded[name] else {
        return "'\(name)' is not a file this server installed"
      }
      do {
        if try FileDigest.sha256(of: URL(fileURLWithPath: path)) != expected {
          return "'\(name)' has been changed since it was installed"
        }
      } catch {
        return "'\(name)' could not be read"
      }
    }
    return nil
  }
}

/// The verdicts on the managed installs, remembered, and the refusals nobody has been told.
///
/// A value the tool manager owns. Resolution is synchronous and reached constantly, and an
/// alert is neither, so a refusal is noted here when it is found and taken by the next
/// caller that can raise one.
struct ManagedCopyChecks {
  private let verifier: ManagedCopyVerifier
  /// By executable path: what `stat` said about the install's files, and the verdict then.
  private var verdicts: [String: (stamps: [FileStamp?], failure: String?)] = [:]
  private var refused: [String: String] = [:]

  init(verifier: ManagedCopyVerifier) { self.verifier = verifier }

  /// Whether the managed copy still passes the check that admitted it.
  ///
  /// Answered from memory while `stat` reads the same for the executable and its
  /// companions. The first look after a launch, and any look after a file changed, checks
  /// the signature or hashes the file: tens of megabytes read once, never a process.
  mutating func isIntact(
    _ descriptor: ManagedToolDescriptor, installed: InstalledBuild, pinnedTeamID: String?
  ) -> Bool {
    let stamps = ManagedCopyVerifier.files(of: descriptor, installed: installed)
      .map { FileStamp(path: $0) }
    if let known = verdicts[installed.executablePath], known.stamps == stamps {
      return known.failure == nil
    }
    let failure = verifier.failure(descriptor, installed, pinnedTeamID)
    verdicts[installed.executablePath] = (stamps, failure)
    refused[descriptor.id] = failure
    return failure == nil
  }

  /// The refusals found since the last call, by tool, each reported once.
  mutating func takeRefusals() -> [(toolID: String, reason: String)] {
    defer { refused = [:] }
    return refused.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
  }

  /// Critical, and an alert as well as a log line: a downloaded program that changed on disk
  /// is a damaged install or somebody's replacement, and a person has to be told which tool
  /// and handed the way to put it right.
  static func alert(for descriptor: ManagedToolDescriptor, reason: String) -> UserAlert {
    UserAlert(
      severity: .critical,
      title: "\(descriptor.displayName) was changed after it was installed",
      body: "The copy of \(descriptor.displayName) this server downloaded is no longer the "
        + "program it installed: \(reason). It was not run. Install it again to replace it; "
        + "if you did not change it yourself, treat this Mac as worth checking.",
      source: .programs,
      actions: [.installTool(id: descriptor.id)],
      dedupeKey: .toolInstalledCopyChanged(descriptor.id)
    )
  }
}
