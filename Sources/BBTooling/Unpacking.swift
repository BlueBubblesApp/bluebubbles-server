//  Unpacking
//  Getting an executable out of what the vendor published, and making it runnable.
//
//  Three of the four formats are archives (ngrok ships a zip, cloudflared and zrok ship
//  gzipped tarballs, MacPorts ships bzip2 tarballs) and one is the bare executable.
//  `/usr/bin/unzip` and `/usr/bin/tar` are on every Mac, handle all three, and are the same
//  tools the user would use by hand; a Swift
//  archive library here would be a dependency to avoid duplicating what the system already
//  does correctly.
//
//  The part that is easy to skip and not optional is `com.apple.quarantine`. Anything that
//  arrives from the network can carry it, it is inherited by files extracted from a quarantined
//  archive, and a quarantined executable launched by a background server does not prompt; it
//  simply fails, with a message about the developer not being verified that no one is present
//  to read. Stripping it is a deliberate act and it is recorded here as one.

import BBCore
import BBServiceKit
import Darwin
import Foundation

package enum Unpacking {

  /// Unpacks `archive` into `directory` and returns the executable inside it.
  package static func unpack(
    _ archive: URL,
    format: ArchiveFormat,
    into directory: URL,
    executableName: String,
    pathInArchive: String?,
    toolID: String
  ) async throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

    switch format {
    case .executable:
      // Not an archive: the download IS the program, under whatever name the vendor
      // gave it (`cloudflared-darwin-arm64`). Renamed on the way in, so what ends up
      // installed is called what the service asks for.
      let destination = directory.appendingPathComponent(executableName)
      try? FileManager.default.removeItem(at: destination)
      try FileManager.default.moveItem(at: archive, to: destination)
      return destination

    case .zip:
      // The `..` protection here is a DEFAULT rather than a flag, which is why it was worth
      // writing down beside the tar branch's explicit one. Info-ZIP's `unzip` strips leading
      // slashes and drops `..` components unless it is given `-:`, so the safety comes from
      // NOT passing that option. The post-extraction check below is what does not depend on
      // either tool behaving as documented.
      try await run(
        "/usr/bin/unzip",
        // `-o` overwrite, `-q` quiet, `-j`-free: some archives have a directory and
        // flattening them would collide.
        ["-o", "-q", archive.path, "-d", directory.path],
        toolID: toolID
      )

    case .tarGzip:
      // No `-P`: without it both bsdtar and GNU tar strip leading slashes and refuse
      // `..` components, which is what keeps a hostile archive from writing outside
      // this directory.
      try await run(
        "/usr/bin/tar", ["-xzf", archive.path, "-C", directory.path], toolID: toolID)

    case .tarBzip2:
      // The same `tar`, the same protection; `-j` because MacPorts compresses with bzip2.
      try await run(
        "/usr/bin/tar", ["-xjf", archive.path, "-C", directory.path], toolID: toolID)
    }

    guard
      let executable = locate(
        executableName: executableName, pathInArchive: pathInArchive, in: directory
      ),
      // Confined AFTER the archiver has run, and deliberately not instead of the archiver's
      // own protection. Both `tar` and `unzip` refuse a `..` component by default, which is
      // two vendors' documented behavior standing between a downloaded archive and an
      // arbitrary write — and the next thing `makeRunnable` does to whatever comes back is
      // `chmod 0755` and strip its quarantine. That is not a step to point at a path this
      // process has not checked for itself.
      isConfined(executable, under: directory)
    else {
      throw ToolError.executableNotFoundInArchive(
        tool: toolID, expected: pathInArchive ?? executableName
      )
    }
    return executable
  }

  /// Whether `candidate` really sits inside `root`, symlinks resolved on both sides.
  ///
  /// Resolving both is the part that matters: a prefix test against an unresolved path is
  /// defeated by a `..` that survived, and on macOS the unpack directory can itself sit under
  /// `/var`, which IS a symlink to `/private/var`, so resolving only one side would reject
  /// every legitimate path instead. Same rule, and the same reasoning, as
  /// `UploadStore.confined(_:extraRoots:)`.
  static func isConfined(_ candidate: URL, under root: URL) -> Bool {
    let resolved = candidate.standardizedFileURL.resolvingSymlinksInPath().path
    let base = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
    return resolved.hasPrefix(base)
  }

  /// Whether `candidate` is a regular file on disk, never a symlink. Checked with `lstat`
  /// so a symlink pointing outside an unpacked archive cannot pass `fileExists` and get
  /// `chmod 0755` / `removexattr` applied to its target.
  static func isRegularFile(_ candidate: URL) -> Bool {
    var info = stat()
    guard lstat(candidate.path, &info) == 0 else { return false }
    return (info.st_mode & S_IFMT) == S_IFREG
  }

  /// Finds the executable inside an unpacked archive.
  ///
  /// Searched rather than assumed, because vendors disagree about depth: zrok's tarball puts
  /// the binary at the root, others nest it under a versioned directory. A declared
  /// `pathInArchive` wins when the manifest supplies one.
  static func locate(
    executableName: String,
    pathInArchive: String?,
    in directory: URL
  ) -> URL? {
    if let pathInArchive {
      let candidate = directory.appendingPathComponent(pathInArchive)
      return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    let enumerator = FileManager.default.enumerator(
      at: directory,
      includingPropertiesForKeys: [.isRegularFileKey],
      options: [.skipsHiddenFiles]
    )
    // Shallowest match wins, so `zrok` at the root beats a `zrok` in some `docs/`
    // subdirectory of a tarball that happens to contain both.
    var best: (depth: Int, url: URL)?
    while let entry = enumerator?.nextObject() as? URL {
      guard entry.lastPathComponent == executableName else { continue }
      let values = try? entry.resourceValues(forKeys: [.isRegularFileKey])
      guard values?.isRegularFile == true else { continue }
      let depth = entry.pathComponents.count
      if best == nil || depth < best!.depth { best = (depth, entry) }
    }
    return best?.url
  }

  /// Makes a freshly unpacked file executable and removes its quarantine.
  ///
  /// Both, and in this order, because either alone leaves a program that will not run: a
  /// tarball can preserve a mode we cannot rely on, and a quarantined binary is refused
  /// before its mode is ever consulted.
  package static func makeRunnable(_ executable: URL) throws {
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: executable.path
    )
    removeQuarantine(executable)
  }

  /// Strips `com.apple.quarantine`, recursively.
  ///
  /// `removexattr` rather than shelling out to `xattr`: it is one syscall, it cannot be
  /// confused by a path with a space in it, and `ENOATTR` (the overwhelmingly common case,
  /// since a `URLSession` download does not set the attribute at all) is not an error worth
  /// reporting.
  package static func removeQuarantine(_ url: URL) {
    var paths: [String] = [url.path]
    if let enumerator = FileManager.default.enumerator(
      at: url, includingPropertiesForKeys: nil
    ) {
      while let entry = enumerator.nextObject() as? URL { paths.append(entry.path) }
    }
    for path in paths {
      _ = path.withCString { removexattr($0, "com.apple.quarantine", XATTR_NOFOLLOW) }
    }
  }

  // MARK: - Running the unpackers

  /// - Parameter timeout: five minutes, and NOT optional. An unpacker that decides to
  ///   prompt hangs the install with no way out: `unzip` does exactly that when an archive
  ///   contains a name that already exists. Generous, because a large archive on a slow disk
  ///   is legitimate; the point is only that it ends.
  ///
  /// Asynchronous, and that matters at this length: an unpack runs inside an install, which
  /// is async code, and the blocking form would hold a cooperative-pool thread for as long
  /// as the archiver ran, up to the whole five minutes. Draining and the detached stdin are
  /// `Subprocess`'s job.
  private static func run(
    _ executable: String, _ arguments: [String], toolID: String,
    timeout: Duration = .seconds(300)
  ) async throws {
    let result: Subprocess.Result
    do {
      result = try await Subprocess.run(
        executable, arguments, output: .merged, timeout: timeout
      )
    } catch {
      throw ToolError.unpackFailed(tool: toolID, reason: String(describing: error))
    }

    guard result.succeeded else {
      let text = result.trimmedText
      throw ToolError.unpackFailed(
        tool: toolID,
        reason: text.isEmpty
          ? "\(executable) exited with \(result.status)"
          : String(text.suffix(400))
      )
    }
  }
}
