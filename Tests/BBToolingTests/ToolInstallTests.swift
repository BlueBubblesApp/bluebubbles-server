//  ToolInstallTests
//  The install pipeline, end to end, against real archives and a real filesystem.
//
//  Four properties matter here and each has cost someone a day somewhere:
//
//    1. A failed install leaves the working one alone. The tunnel is the only route to the
//       machine; a half-applied update to it is unrecoverable remotely.
//    2. Revert is a symlink repoint, so it works with no network.
//    3. A digest that does not match the published one is refused, and nothing is adopted.
//    4. The binary is RUN before it is adopted, which is the only check that catches a
//       download that is intact, correctly named, and built for the wrong architecture.

import BBServiceKit
import BBTooling
import Foundation
import Testing

@Suite("Managed tool installs", .serialized)
struct ToolInstallTests {

  /// Builds a release of `version` and the transport that serves it.
  private func release(
    version: String,
    descriptor: ManagedToolDescriptor,
    corruptChecksum: Bool = false,
    omittingCompanions: Bool = false
  ) throws -> (transport: StubToolTransport, assetURL: String) {
    let staging = try ToolFixtures.temporaryDirectory()
    let payload = staging.appendingPathComponent("payload", isDirectory: true)
    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
    _ = try ToolFixtures.fakeExecutable(
      named: descriptor.executableName, version: version, in: payload
    )
    if !omittingCompanions {
      for companion in descriptor.companionExecutables {
        _ = try ToolFixtures.fakeExecutable(named: companion, version: version, in: payload)
      }
    }

    let assetName = ToolFixtures.assetName(id: descriptor.id, version: version)
    let archive = staging.appendingPathComponent(assetName)
    try ToolFixtures.tarGzip(contentsOf: payload, to: archive)

    let assetURL = "https://example.test/\(assetName)"
    let checksumsURL = "https://example.test/checksums.txt"
    let digest =
      corruptChecksum
      ? String(repeating: "0", count: 64)
      : try ToolFixtures.sha256Hex(of: archive)

    var transport = StubToolTransport()
    transport.bodies["https://api.github.com/repos/example/example/releases/latest"] =
      ToolFixtures.gitHubRelease(
        tag: "v\(version)",
        assets: [
          (assetName, assetURL),
          ("checksums.txt", checksumsURL),
        ]
      )
    transport.bodies[assetURL] = try Data(contentsOf: archive)
    transport.bodies[checksumsURL] = Data("\(digest)  \(assetName)\n".utf8)
    return (transport, assetURL)
  }

  @Test("An install lands under versions/ with current pointing at it")
  func installsAndActivates() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let descriptor = ToolFixtures.unsignedDescriptor()
    let (transport, _) = try release(version: "1.2.3", descriptor: descriptor)

    let manager = ToolManager(store: ToolStore(root: root), transport: transport)
    await manager.register(descriptor)
    let installed = try await manager.install(descriptor.toolID)

    #expect(installed.version == "1.2.3")
    #expect(installed.architecture == ToolArchitecture.runnable.first)
    #expect(FileManager.default.isExecutableFile(atPath: installed.executablePath))

    // `current` is a symlink, and it resolves to the version that was just installed,
    // the property revert depends on.
    let currentLink = root.appendingPathComponent("\(descriptor.id)/current")
    let target = try FileManager.default.destinationOfSymbolicLink(atPath: currentLink.path)
    #expect(target == "versions/1.2.3-\(installed.architecture.rawValue)")

    // And the manager hands that path out.
    let resolved = await manager.executablePath(for: descriptor.toolID)
    #expect(resolved == installed.executablePath)
    let status = await manager.status(of: descriptor.toolID)
    #expect(status?.origin == .managed)
  }

  @Test("An install records the digest of each executable it put in place")
  func installRecordsExecutableDigests() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let descriptor = ToolFixtures.unsignedDescriptor(companions: ["fakecli"])
    let (transport, _) = try release(version: "1.2.3", descriptor: descriptor)

    let manager = ToolManager(store: ToolStore(root: root), transport: transport)
    await manager.register(descriptor)
    let installed = try await manager.install(descriptor.toolID)

    // Of the files in place, not the archive: `sha256` is the archive's and is something else.
    let executable = URL(fileURLWithPath: installed.executablePath)
    let companion = executable.deletingLastPathComponent().appendingPathComponent("fakecli")
    #expect(
      installed.executableDigests == [
        descriptor.executableName: try ToolFixtures.sha256Hex(of: executable),
        "fakecli": try ToolFixtures.sha256Hex(of: companion),
      ])
    #expect(installed.executableDigests?[descriptor.executableName] != installed.sha256)
    // And the record survives the round trip a later launch reads it through.
    #expect(ToolStore(root: root).load(descriptor.id).installed?.executableDigests != nil)
    #expect(await manager.executablePath(for: descriptor.toolID) == installed.executablePath)
  }

  @Test("A second install keeps the first, and revert goes back to it without a network")
  func revertRepointsTheSymlink() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let store = ToolStore(root: root)
    let descriptor = ToolFixtures.unsignedDescriptor()

    let first = try release(version: "1.0.0", descriptor: descriptor)
    let manager = ToolManager(store: store, transport: first.transport)
    await manager.register(descriptor)
    let old = try await manager.install(descriptor.toolID)

    // A second manager over the same store, serving a newer release: the shape an update
    // actually takes across launches.
    let second = try release(version: "2.0.0", descriptor: descriptor)
    let updater = ToolManager(store: store, transport: second.transport)
    await updater.register(descriptor)
    let new = try await updater.install(descriptor.toolID)
    #expect(new.version == "2.0.0")
    #expect(await updater.status(of: descriptor.toolID)?.canRevert == true)

    // The old version is still on disk, which is what makes the next line offline.
    #expect(FileManager.default.isExecutableFile(atPath: old.executablePath))

    try await updater.revert(descriptor.toolID)
    let reverted = await updater.status(of: descriptor.toolID)
    #expect(reverted?.installedVersion == "1.0.0")
    #expect(await updater.executablePath(for: descriptor.toolID) == old.executablePath)
    // And forward again: reverting sets the version just left as the one to go back to.
    #expect(reverted?.canRevert == true)
  }

  @Test("A download whose digest does not match is refused, and nothing is installed")
  func checksumMismatchIsRefused() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let descriptor = ToolFixtures.unsignedDescriptor()
    let (transport, _) = try release(
      version: "1.0.0", descriptor: descriptor, corruptChecksum: true
    )

    let manager = ToolManager(store: ToolStore(root: root), transport: transport)
    await manager.register(descriptor)

    await #expect(throws: ToolError.self) { try await manager.install(descriptor.toolID) }
    #expect(await manager.executablePath(for: descriptor.toolID) == nil)
    // Nothing adopted means no `current` at all, rather than one pointing at a rejected
    // download.
    #expect(
      !FileManager.default.fileExists(
        atPath: root.appendingPathComponent("\(descriptor.id)/current").path
      ))
  }

  @Test("A failed update leaves the working install exactly where it was")
  func failedUpdateDoesNotDisturbTheCurrentInstall() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let store = ToolStore(root: root)
    let descriptor = ToolFixtures.unsignedDescriptor()

    let good = try release(version: "1.0.0", descriptor: descriptor)
    let manager = ToolManager(store: store, transport: good.transport)
    await manager.register(descriptor)
    let installed = try await manager.install(descriptor.toolID)

    let bad = try release(version: "2.0.0", descriptor: descriptor, corruptChecksum: true)
    let updater = ToolManager(store: store, transport: bad.transport)
    await updater.register(descriptor)
    await #expect(throws: ToolError.self) { try await updater.install(descriptor.toolID) }

    // The whole point: the tunnel still has a binary to run.
    #expect(await updater.executablePath(for: descriptor.toolID) == installed.executablePath)
    #expect(await updater.status(of: descriptor.toolID)?.installedVersion == "1.0.0")
  }

  /// Reinstalling the version already installed writes into the LIVE version directory.
  /// Removing it before the new copy had passed its checks left nothing to run when the
  /// reinstall then failed.
  @Test("A failed reinstall of the same version leaves the working copy in place")
  func failedReinstallKeepsTheLiveCopy() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let store = ToolStore(root: root)
    let descriptor = ToolFixtures.unsignedDescriptor(companions: ["fakecli"])

    let good = try release(version: "1.0.0", descriptor: descriptor)
    let manager = ToolManager(store: store, transport: good.transport)
    await manager.register(descriptor)
    let installed = try await manager.install(descriptor.toolID)
    let companion = URL(fileURLWithPath: installed.executablePath)
      .deletingLastPathComponent().appendingPathComponent("fakecli")
    #expect(FileManager.default.isExecutableFile(atPath: companion.path))

    // The same version again, from an archive that is missing the declared companion.
    let broken = try release(version: "1.0.0", descriptor: descriptor, omittingCompanions: true)
    let reinstaller = ToolManager(store: store, transport: broken.transport)
    await reinstaller.register(descriptor)
    await #expect(throws: ToolError.self) { try await reinstaller.install(descriptor.toolID) }

    #expect(FileManager.default.isExecutableFile(atPath: installed.executablePath))
    #expect(FileManager.default.isExecutableFile(atPath: companion.path))
    #expect(await reinstaller.executablePath(for: descriptor.toolID) == installed.executablePath)
  }

  @Test("A successful reinstall of the same version replaces the copy in place")
  func reinstallReplacesInPlace() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let store = ToolStore(root: root)
    let descriptor = ToolFixtures.unsignedDescriptor()

    let first = try release(version: "1.0.0", descriptor: descriptor)
    let manager = ToolManager(store: store, transport: first.transport)
    await manager.register(descriptor)
    let installed = try await manager.install(descriptor.toolID)
    // A marker in the live copy, which the reinstall must replace rather than merge into.
    let marker = URL(fileURLWithPath: installed.executablePath)
      .deletingLastPathComponent().appendingPathComponent("stale-marker")
    try Data().write(to: marker)

    let again = try release(version: "1.0.0", descriptor: descriptor)
    let reinstaller = ToolManager(store: store, transport: again.transport)
    await reinstaller.register(descriptor)
    let reinstalled = try await reinstaller.install(descriptor.toolID)

    #expect(reinstalled.executablePath == installed.executablePath)
    #expect(FileManager.default.isExecutableFile(atPath: reinstalled.executablePath))
    #expect(!FileManager.default.fileExists(atPath: marker.path))
  }

  @Test("An unsigned binary is refused when the vendor is supposed to sign its builds")
  func unsignedBuildIsRefusedUnderASignaturePolicy() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    // Same fixture, but declared as a vendor that signs, which the shell script does not.
    let signed = ManagedToolDescriptor(
      id: "signedtool",
      displayName: "signedtool",
      summary: "A test program that claims to be signed.",
      executableName: "signedtool",
      source: .gitHubReleases(owner: "example", repository: "example"),
      builds: ToolArchitecture.allCases.map {
        ToolBuild(
          architecture: $0,
          download: .releaseAsset(
            namePattern: "signedtool_*_darwin_\($0 == .arm64 ? "arm64" : "amd64").tar.gz"
          ),
          archive: .tarGzip
        )
      },
      signature: .trustOnFirstUse,
      checksums: .releaseAsset(namePattern: "*checksums*.txt"),
      versionProbe: VersionProbe(arguments: ["version"], timeoutSeconds: 5)
    )
    let (transport, _) = try release(version: "1.0.0", descriptor: signed)

    let manager = ToolManager(store: ToolStore(root: root), transport: transport)
    await manager.register(signed)
    await #expect(throws: ToolError.self) { try await manager.install(signed.toolID) }
    #expect(await manager.executablePath(for: signed.toolID) == nil)
  }

  @Test("Old versions are pruned; the current one and its predecessor are kept")
  func pruningKeepsTwo() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let store = ToolStore(root: root)
    let descriptor = ToolFixtures.unsignedDescriptor()

    for version in ["1.0.0", "2.0.0", "3.0.0"] {
      let published = try release(version: version, descriptor: descriptor)
      let manager = ToolManager(store: store, transport: published.transport)
      await manager.register(descriptor)
      _ = try await manager.install(descriptor.toolID)
    }

    let versions = try FileManager.default.contentsOfDirectory(
      atPath: root.appendingPathComponent("\(descriptor.id)/versions").path
    )
    #expect(versions.count == 2)
    #expect(versions.contains { $0.hasPrefix("3.0.0-") })
    #expect(versions.contains { $0.hasPrefix("2.0.0-") })
  }

  @Test("A symlinked companion executable pointing outside the archive is refused")
  func symlinkedCompanionIsRefused() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let outsideDir = try ToolFixtures.temporaryDirectory()
    let outsideTarget = outsideDir.appendingPathComponent("victim")
    try Data("untouched".utf8).write(to: outsideTarget)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o600], ofItemAtPath: outsideTarget.path)

    let descriptor = ToolFixtures.unsignedDescriptor(companions: ["fakecli"])
    let staging = try ToolFixtures.temporaryDirectory()
    let payload = staging.appendingPathComponent("payload", isDirectory: true)
    try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
    _ = try ToolFixtures.fakeExecutable(
      named: descriptor.executableName, version: "1.0.0", in: payload)
    // Put a symlink where the companion goes, pointing outside the unpacked tree.
    try FileManager.default.createSymbolicLink(
      at: payload.appendingPathComponent("fakecli"), withDestinationURL: outsideTarget)

    let assetName = ToolFixtures.assetName(id: descriptor.id, version: "1.0.0")
    let archive = staging.appendingPathComponent(assetName)
    try ToolFixtures.tarGzip(contentsOf: payload, to: archive)
    let assetURL = "https://example.test/\(assetName)"
    let checksumsURL = "https://example.test/checksums.txt"
    let digest = try ToolFixtures.sha256Hex(of: archive)

    var transport = StubToolTransport()
    transport.bodies["https://api.github.com/repos/example/example/releases/latest"] =
      ToolFixtures.gitHubRelease(
        tag: "v1.0.0", assets: [(assetName, assetURL), ("checksums.txt", checksumsURL)])
    transport.bodies[assetURL] = try Data(contentsOf: archive)
    transport.bodies[checksumsURL] = Data("\(digest)  \(assetName)\n".utf8)

    let manager = ToolManager(store: ToolStore(root: root), transport: transport)
    await manager.register(descriptor)
    await #expect(throws: ToolError.self) { try await manager.install(descriptor.toolID) }

    // Outside target must not have been chmodded to 0755.
    let mode =
      try FileManager.default.attributesOfItem(atPath: outsideTarget.path)[
        .posixPermissions] as? NSNumber
    #expect(mode?.intValue == 0o600)
  }
}
