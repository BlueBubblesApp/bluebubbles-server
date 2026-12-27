//  ToolInstaller
//  Download, verify, unpack, prove it runs, and only then make it the current one.
//
//  The order is the design. Every step happens in a scratch directory, and the `current`
//  symlink moves last, so a download that fails verification, an archive that does not
//  contain what it should, or a binary built for the wrong architecture all leave the
//  previously working install exactly where it was. The failure mode this avoids is specific
//  and bad: the tunnel is the only route to this machine, and a half-applied update to it is
//  not something the user can come and fix.
//
//  An archive the source signed is checked before it is unpacked, because that signature is
//  over the archive and says nothing about a file once it has been taken out of it.
//
//  Running the binary once before adopting it is the step that looks superfluous and is not.
//  It is the only check that covers "the vendor's arm64 asset actually contains an x86_64
//  binary", "the archive contained a wrapper script that needs something we do not have", and
//  every other way a download can be intact, correctly signed, and still not work here. For a
//  rolling source it is also the only way to learn the version at all.

import BBCore
import BBHTTPClient
import BBServiceKit
import Foundation
import Logging

/// What stage an install is at, for the UI.
package enum ToolInstallPhase: Sendable, Equatable {
  case resolving
  case downloading(fraction: Double)
  case verifying
  case unpacking
  case activating
}

package struct ToolInstaller: Sendable {

  private let transport: ToolTransport
  private let store: ToolStore
  private let logger: Logger

  package init(
    transport: any HTTPTransport, store: ToolStore,
    logger: Logger = Logger(label: "bluebubbles.tools")
  ) {
    self.transport = ToolTransport(http: transport)
    self.store = store
    self.logger = logger
  }

  /// Installs `release` and returns what was installed, leaving `state` updated but unsaved,
  /// the caller owns persistence, so a failure mid-flight cannot leave a state file
  /// claiming something that is not there.
  ///
  /// Six phases in a fixed order (see the header) each its own function below, so the
  /// order reads here in twenty lines and the detail of any one phase is in one place.
  package func install(
    _ descriptor: ManagedToolDescriptor,
    release: ResolvedRelease,
    pinnedTeamID: String?,
    progress: @escaping @Sendable (ToolInstallPhase) -> Void
  ) async throws -> InstalledBuild {

    let layout = store.layout(for: descriptor.id)
    let scratch = layout.downloadsDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    // Whatever happens, the scratch space goes. A failed install that leaves 38 MB behind
    // does it again on every retry.
    defer { try? FileManager.default.removeItem(at: scratch) }

    // 1. Download.
    let archive = try await download(release, of: descriptor, into: scratch, progress: progress)

    // 2. Digest, always: it is what gets recorded even when nothing is published to
    //    compare it against, so a later "is this the same binary" has an answer.
    progress(.verifying)
    let digest = try await verifyDigest(of: archive, descriptor: descriptor, release: release)
    if let check = release.archiveSignature {
      try await verifyArchiveSignature(archive, check: check, descriptor: descriptor)
    }

    // 3. Unpack.
    progress(.unpacking)
    let unpacked = scratch.appendingPathComponent("unpacked", isDirectory: true)
    let executable = try await Unpacking.unpack(
      archive.file,
      format: release.build.archive,
      into: unpacked,
      executableName: descriptor.executableName,
      pathInArchive: release.build.pathInArchive,
      toolID: descriptor.id
    )
    // 4. Signature. AFTER unpacking, because the signature is on the executable and not on
    //    the tarball around it, and BEFORE `makeRunnable`, which is the order this file's
    //    header states: "download, verify, unpack, prove it runs".
    //
    //    The two were the other way round. `makeRunnable` chmods 755 and strips the
    //    quarantine flag, so an unverified binary was made executable and de-quarantined,
    //    then verified. The window was small — inside a scratch directory a `defer` removes,
    //    and the EXECUTION (`probeVersion`) did come after verification — but the two lines
    //    are trivially swappable and the order was the thing being claimed.
    progress(.verifying)
    let signature = try verifySignature(
      descriptor, executable: executable, unpacked: unpacked, pinnedTeamID: pinnedTeamID
    )

    try Unpacking.makeRunnable(executable)

    // 5. Run it. For a rolling source this is where the version comes from.
    let probed = try await probeVersion(descriptor, executable: executable)
    let version =
      release.isVersionKnownInAdvance
      ? release.version
      : (probed ?? ResolvedRelease.unknownVersion)

    // 6. Adopt it.
    progress(.activating)
    let installedExecutable = try adopt(
      unpacked, of: descriptor, release: release, version: version, layout: layout
    )

    logger.info(
      "Installed tool",
      metadata: [
        "tool": .string(descriptor.id),
        "version": .string(version),
        "channel": .string(release.channel.rawValue),
        "architecture": .string(release.build.architecture.rawValue),
      ])

    return InstalledBuild(
      version: version,
      architecture: release.build.architecture,
      executablePath: installedExecutable.path,
      sha256: digest,
      sourceURL: release.downloadURL.absoluteString,
      teamID: signature.teamID,
      // What was actually resolved, not what was asked for: a recommended version that
      // had been withdrawn resolves to the latest, and recording it as recommended would
      // mean the next check compared against a version nobody is running.
      channel: release.channel,
      // Of the files as they sit in place, read after the swap: what a later start is
      // compared against is what is on disk, not what was in the scratch directory.
      executableDigests: try ManagedCopyVerifier.digests(
        of: descriptor, executable: installedExecutable)
    )
  }

  // MARK: - The phases

  /// The downloaded archive, and the name it was downloaded under, which is also the name
  /// a vendor's checksums file lists it by.
  private struct DownloadedArchive {
    let file: URL
    let name: String
  }

  /// Phase 1. Fetches the release asset into `scratch`, reporting progress as it goes.
  private func download(
    _ release: ResolvedRelease,
    of descriptor: ManagedToolDescriptor,
    into scratch: URL,
    progress: @escaping @Sendable (ToolInstallPhase) -> Void
  ) async throws -> DownloadedArchive {
    let rawName = release.downloadURL.lastPathComponent
    let isSafeName =
      !rawName.isEmpty && rawName != "." && rawName != ".."
      && !rawName.contains("/") && !rawName.contains("\\") && !rawName.contains("\0")
    let downloadName =
      isSafeName ? rawName : "\(descriptor.executableName).\(release.build.archive.fileExtension)"
    let archiveFile = scratch.appendingPathComponent(downloadName)

    progress(.downloading(fraction: 0))
    let response: ToolHTTPResponse
    do {
      response = try await transport.download(release.downloadURL, to: archiveFile) { fraction in
        progress(.downloading(fraction: fraction))
      }
    } catch {
      throw ToolError.downloadFailed(
        tool: descriptor.id,
        url: release.downloadURL.absoluteString,
        reason: String(describing: error)
      )
    }
    guard response.isSuccess else {
      throw ToolError.downloadFailed(
        tool: descriptor.id,
        url: release.downloadURL.absoluteString,
        reason: "the server answered \(response.statusCode)"
      )
    }
    return DownloadedArchive(file: archiveFile, name: downloadName)
  }

  /// Phase 2. Hashes the archive and holds the digest against every pin that applies,
  /// strongest first. Returns the digest, which is recorded on the install either way.
  private func verifyDigest(
    of archive: DownloadedArchive,
    descriptor: ManagedToolDescriptor,
    release: ResolvedRelease
  ) async throws -> String {
    let digest = try sha256(of: archive.file, toolID: descriptor.id)

    // The plugin's own pin first, where it has one. This is the strongest check available:
    // the digest traveled inside the signed application rather than down the same
    // connection as the file it describes, so unlike a vendor's checksums file it cannot
    // be replaced by whoever replaced the download.
    if let pinned = release.pinnedDigest {
      guard pinned.caseInsensitiveCompare(digest) == .orderedSame else {
        throw ToolError.checksumMismatch(
          tool: descriptor.id, expected: pinned, actual: digest
        )
      }
    }

    if let checksumsURL = release.checksumsURL {
      try await verifyChecksum(
        descriptor, digest: digest, assetName: archive.name, checksumsURL: checksumsURL
      )
    } else if descriptor.signature == .unsigned, release.archiveSignature == nil {
      // Belt and braces against a manifest that got past validation: an unsigned tool
      // with no checksums and no signed archive is bytes from the internet that nothing
      // has checked.
      throw ToolError.checksumMissing(tool: descriptor.id, asset: archive.name)
    }
    return digest
  }

  /// Phase 6. Makes the executable and its companions runnable where they were unpacked,
  /// swaps the finished tree into its version directory, and points `current` at it.
  /// Returns the executable as it is installed.
  ///
  /// Everything that can refuse the install happens BEFORE the version directory is
  /// touched, and the tree goes in by one atomic swap. A reinstall of the version already
  /// installed is the case that needs it: that directory is the live install, `current`
  /// points into it and a running daemon was started from it, so removing it first and
  /// then failing (a companion missing from the new archive, a move that did not complete)
  /// left no working copy at all. Now a failure leaves it exactly as it was.
  private func adopt(
    _ unpacked: URL,
    of descriptor: ManagedToolDescriptor,
    release: ResolvedRelease,
    version: String,
    layout: ToolLayout
  ) throws -> URL {
    try prepareForAdoption(unpacked, of: descriptor, release: release)

    let destination = layout.versionDirectory(
      version: version, architecture: release.build.architecture)
    try FileManager.default.createDirectory(
      at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
    )
    // A reinstall of the same version replaces it rather than failing: that is what
    // "install again" means when someone is trying to fix a broken copy. The copy it
    // replaces ends up at `unpacked`, inside the scratch directory `install` removes.
    try Self.swapIn(unpacked, at: destination, toolID: descriptor.id)

    // Located again inside the destination rather than derived from the staging path by
    // string surgery. `/var` is a symlink to `/private/var` on macOS, so a temporary
    // directory's URL and the path `FileManager` reports for things inside it disagree on
    // their prefix: subtracting one from the other yields `…/privatefaketool`, and the
    // install fails on a file that exists.
    guard
      let installedExecutable = Unpacking.locate(
        executableName: descriptor.executableName,
        pathInArchive: release.build.pathInArchive,
        in: destination
      )
    else {
      throw ToolError.executableNotFoundInArchive(
        tool: descriptor.id, expected: descriptor.executableName
      )
    }

    try activate(destination, layout: layout, toolID: descriptor.id)
    return installedExecutable
  }

  /// Checks the unpacked tree is complete and makes it runnable, where it was unpacked.
  ///
  /// The companions the descriptor declares must sit beside the executable. A tarball can
  /// carry a mode we cannot rely on for these just as for the main one, and a companion that
  /// is not executable fails later, in a service, as a command that would not launch.
  private func prepareForAdoption(
    _ unpacked: URL, of descriptor: ManagedToolDescriptor, release: ResolvedRelease
  ) throws {
    guard
      let executable = Unpacking.locate(
        executableName: descriptor.executableName,
        pathInArchive: release.build.pathInArchive,
        in: unpacked
      )
    else {
      throw ToolError.executableNotFoundInArchive(
        tool: descriptor.id, expected: descriptor.executableName
      )
    }
    try Unpacking.makeRunnable(executable)
    let directory = executable.deletingLastPathComponent()
    for companion in descriptor.companionExecutables {
      let path = directory.appendingPathComponent(companion)
      guard Unpacking.isRegularFile(path), Unpacking.isConfined(path, under: unpacked) else {
        throw ToolError.executableNotFoundInArchive(tool: descriptor.id, expected: companion)
      }
      try Unpacking.makeRunnable(path)
    }
  }

  /// Puts `staged` at `destination` with no instant at which `destination` is missing or
  /// half-written, leaving whatever was there before at `staged`.
  ///
  /// `renamex_np` with `RENAME_SWAP` exchanges the two directories in one step, which is
  /// what makes a reinstall safe: the old tree is never removed until the new one is in
  /// place. With nothing at `destination` yet, a plain `rename` is already atomic. Both
  /// need the two paths on one volume, which the layout guarantees: the scratch directory
  /// lives beside `versions/` for exactly this reason.
  static func swapIn(_ staged: URL, at destination: URL, toolID: String) throws {
    if renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 { return }
    let swapError = errno
    // ENOENT: nothing to swap with, so this is a first install of the version.
    guard swapError == ENOENT, rename(staged.path, destination.path) == 0 else {
      throw ToolError.installFailed(
        tool: toolID, reason: String(cString: strerror(swapError == ENOENT ? errno : swapError))
      )
    }
  }

  /// Points `current` at a version directory.
  ///
  /// Replaced through a temporary link and a rename, so there is no instant at which
  /// `current` does not exist. A service resolving its executable during that instant would
  /// otherwise conclude the tool is not installed and raise an alert about it.
  func activate(_ versionDirectory: URL, layout: ToolLayout, toolID: String) throws {
    let temporary = layout.directory.appendingPathComponent(".current.\(UUID().uuidString)")
    do {
      // Relative, so the whole Tools directory can be moved or restored from a backup
      // without every link pointing at a home directory that may not exist any more.
      try FileManager.default.createSymbolicLink(
        atPath: temporary.path,
        withDestinationPath: "versions/\(versionDirectory.lastPathComponent)"
      )
      // `rename(2)` over an existing symlink is atomic; `FileManager.moveItem` refuses a
      // destination that exists, and removing it first is exactly the gap being avoided.
      guard rename(temporary.path, layout.currentLink.path) == 0 else {
        throw ToolError.installFailed(
          tool: toolID, reason: String(cString: strerror(errno))
        )
      }
    } catch let error as ToolError {
      try? FileManager.default.removeItem(at: temporary)
      throw error
    } catch {
      try? FileManager.default.removeItem(at: temporary)
      throw ToolError.installFailed(tool: toolID, reason: String(describing: error))
    }
  }

  // MARK: - Verification

  /// Phase 2, for a source that signs its archives: the detached signature beside the
  /// download, checked against keys that shipped inside this application.
  ///
  /// A signature file that cannot be fetched refuses the install rather than skipping the
  /// check. For an unsigned program this IS the verification, so "MacPorts did not answer"
  /// and "nothing vouched for these bytes" are the same outcome.
  private func verifyArchiveSignature(
    _ archive: DownloadedArchive, check: ArchiveSignature, descriptor: ManagedToolDescriptor
  ) async throws {
    let (data, response) = try await transport.fetch(check.url)
    guard response.isSuccess else {
      throw ToolError.signatureInvalid(
        tool: descriptor.id,
        reason: "the archive's signature could not be fetched (\(response.statusCode))")
    }
    do {
      try Signify.verify(
        archive.file, signatureFile: String(decoding: data, as: UTF8.self),
        trustedKeys: check.trustedKeys)
    } catch {
      throw ToolError.signatureInvalid(tool: descriptor.id, reason: error.reason)
    }
  }

  private func verifyChecksum(
    _ descriptor: ManagedToolDescriptor,
    digest: String,
    assetName: String,
    checksumsURL: URL
  ) async throws {
    let (data, response) = try await transport.fetch(checksumsURL)
    guard response.isSuccess else {
      throw ToolError.checksumMissing(tool: descriptor.id, asset: assetName)
    }
    guard let expected = Self.digest(for: assetName, in: String(decoding: data, as: UTF8.self))
    else {
      throw ToolError.checksumMissing(tool: descriptor.id, asset: assetName)
    }
    guard expected.caseInsensitiveCompare(digest) == .orderedSame else {
      throw ToolError.checksumMismatch(
        tool: descriptor.id, expected: expected, actual: digest
      )
    }
  }

  /// Pulls one file's digest out of a `sha256  filename` listing.
  ///
  /// The formats in the wild differ in whitespace and in the `*` binary marker GNU coreutils
  /// writes, and the filename is sometimes a path. Matching on the last path component
  /// handles all of them without a format-specific parser per vendor.
  static func digest(for assetName: String, in listing: String) -> String? {
    for line in listing.split(separator: "\n") {
      let parts = line.split(whereSeparator: \.isWhitespace)
      guard parts.count >= 2 else { continue }
      let name = parts[1].hasPrefix("*") ? String(parts[1].dropFirst()) : String(parts[1])
      guard (name as NSString).lastPathComponent == assetName else { continue }
      return String(parts[0])
    }
    return nil
  }

  private func verifySignature(
    _ descriptor: ManagedToolDescriptor,
    executable: URL,
    unpacked: URL,
    pinnedTeamID: String?
  ) throws -> CodeSignatureInfo {
    let information = try CodeSignature.inspect(executable.path, toolID: descriptor.id)

    switch descriptor.signature {
    case .unsigned:
      // Nothing to check; the checksum or the archive's signature above is what stands in
      // for it. Unsigned tools are never held to a Developer ID signature.
      return information

    case .pinnedTeam(let expected):
      guard information.isSigned else { throw ToolError.notSigned(tool: descriptor.id) }
      try CodeSignature.satisfiesDeveloperID(
        executable.path, teamID: expected, toolID: descriptor.id
      )
      try verifyCompanionSignatures(
        descriptor, beside: executable, unpacked: unpacked, teamID: expected
      )
      return information

    case .trustOnFirstUse:
      guard information.isSigned else { throw ToolError.notSigned(tool: descriptor.id) }
      // The team already trusted for this tool, or (on a first install) whoever this
      // one is signed by. Either way the requirement is evaluated by the system rather
      // than by comparing the string we just read.
      let team = pinnedTeamID ?? information.teamID
      if let pinnedTeamID, let found = information.teamID, pinnedTeamID != found {
        throw ToolError.signatureTeamChanged(
          tool: descriptor.id, pinned: pinnedTeamID, found: found
        )
      }
      try CodeSignature.satisfiesDeveloperID(
        executable.path, teamID: team, toolID: descriptor.id
      )
      try verifyCompanionSignatures(
        descriptor, beside: executable, unpacked: unpacked, teamID: team
      )
      return information
    }
  }

  /// Holds every companion executable of a signed tool to the same Developer ID requirement
  /// as its main binary, after checking it is a confined regular file.
  private func verifyCompanionSignatures(
    _ descriptor: ManagedToolDescriptor,
    beside executable: URL,
    unpacked: URL,
    teamID: String?
  ) throws {
    let directory = executable.deletingLastPathComponent()
    for companion in descriptor.companionExecutables {
      let path = directory.appendingPathComponent(companion)
      guard Unpacking.isRegularFile(path), Unpacking.isConfined(path, under: unpacked) else {
        throw ToolError.executableNotFoundInArchive(tool: descriptor.id, expected: companion)
      }
      try CodeSignature.satisfiesDeveloperID(path.path, teamID: teamID, toolID: descriptor.id)
    }
  }

  // MARK: - Digest and version

  /// A read that fails part-way is an error, never the digest of what was read so far:
  /// with no pin, a truncated file's hash would be recorded on the install as fact.
  private func sha256(of file: URL, toolID: String) throws -> String {
    do {
      return try FileDigest.sha256(of: file)
    } catch {
      throw ToolError.installFailed(tool: toolID, reason: "the download could not be read")
    }
  }

  /// Runs the binary and reads a version out of what it says.
  ///
  /// Nil rather than throwing when the output cannot be parsed: a tool that runs and prints
  /// something unexpected has still passed the check that matters (it EXECUTED) and
  /// refusing the install over an unparseable version string would be refusing a working
  /// binary. A tool that cannot run at all does throw.
  ///
  /// The probe itself lives in `ToolVersionProbe`, shared with discovery. What differs here
  /// is only what is done with the answer: this is refusing an install, so a binary that
  /// will not start is fatal.
  private func probeVersion(
    _ descriptor: ManagedToolDescriptor, executable: URL
  ) async throws -> String? {
    switch try await ToolVersionProbe.run(descriptor, executable: executable.path) {
    case .ran(let version): return version
    case .versionUnreadable: return nil
    case .wouldNotRun(let reason):
      throw ToolError.versionProbeFailed(tool: descriptor.id, reason: reason)
    }
  }
}
