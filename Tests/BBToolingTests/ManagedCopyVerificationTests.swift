//  ManagedCopyVerificationTests
//  A program this server downloaded is checked again before a service is handed it.
//
//  The failure these hold off is silent by construction: the file is in Application Support,
//  it has the right name and it runs. Nothing but a second look tells a replaced program from
//  the installed one, so what is pinned here is that the look happens, that a refused copy is
//  not handed out, that a person is told, and that an untouched copy costs no second
//  verification.

import BBCore
import BBDiagnostics
import BBServiceKit
import BBTestSupport
import Foundation
import Testing

@testable import BBTooling

@Suite("Managed copy verification")
struct ManagedCopyVerificationTests {

  /// A managed install of `faketool`, recorded the way the installer records one.
  private func installed(
    companions: [String] = [], recordingDigests: Bool = true
  ) throws -> (store: ToolStore, descriptor: ManagedToolDescriptor, executable: URL) {
    let descriptor = ToolFixtures.unsignedDescriptor(companions: companions)
    let directory = try ToolFixtures.temporaryDirectory()
    let executable = try ToolFixtures.fakeExecutable(
      named: descriptor.executableName, version: "1.2.0", in: directory)
    for companion in companions {
      _ = try ToolFixtures.fakeExecutable(named: companion, version: "1.2.0", in: directory)
    }
    let store = ToolStore(root: try ToolFixtures.temporaryDirectory())
    var state = ToolState(toolID: descriptor.id)
    state.installed = InstalledBuild(
      version: "1.2.0", architecture: .host, executablePath: executable.path,
      sourceURL: "https://example.test/x",
      executableDigests: recordingDigests
        ? try ManagedCopyVerifier.digests(of: descriptor, executable: executable) : nil)
    try store.save(state)
    return (store, descriptor, executable)
  }

  private func replace(_ file: URL) throws {
    try Data("#!/bin/sh\necho replaced\n".utf8).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
  }

  @Test("An untouched install is handed out")
  func intactCopyResolves() async throws {
    let (store, descriptor, executable) = try installed()
    let alerts = RecordingAlerts()
    let manager = ToolManager(store: store, transport: StubToolTransport(), alerts: alerts)
    await manager.register(descriptor)

    #expect(await manager.executablePath(for: descriptor.toolID) == executable.path)
    #expect(await manager.status(of: descriptor.toolID)?.origin == .managed)
    #expect(await alerts.alerts.isEmpty)
  }

  @Test("A replaced program is not handed out, and a critical alert offers the reinstall")
  func replacedCopyIsRefused() async throws {
    let (store, descriptor, executable) = try installed()
    try replace(executable)
    let alerts = RecordingAlerts()
    let manager = ToolManager(store: store, transport: StubToolTransport(), alerts: alerts)
    await manager.register(descriptor)

    #expect(await manager.executablePath(for: descriptor.toolID) == nil)
    #expect(await manager.status(of: descriptor.toolID)?.origin == .missing)

    let raised = await alerts.alerts
    #expect(raised.count == 1)
    let alert = try #require(raised.first)
    #expect(alert.severity == .critical)
    #expect(alert.dedupeKey == AlertKey.toolInstalledCopyChanged(descriptor.id))
    #expect(alert.actions == [.installTool(id: descriptor.id)])
    #expect(alert.body.contains("has been changed since it was installed"))

    // Asked again, refused again, and said once.
    #expect(await manager.executablePath(for: descriptor.toolID) == nil)
    #expect(await alerts.alerts.count == 1)
  }

  @Test("A program replaced while the server runs is caught at the next resolution")
  func replacementAfterTheFirstLookIsCaught() async throws {
    let (store, descriptor, executable) = try installed()
    let manager = ToolManager(store: store, transport: StubToolTransport())
    await manager.register(descriptor)
    #expect(await manager.executablePath(for: descriptor.toolID) == executable.path)

    try replace(executable)
    #expect(await manager.executablePath(for: descriptor.toolID) == nil)
  }

  @Test("A replaced companion refuses the install it sits in")
  func replacedCompanionIsRefused() async throws {
    let (store, descriptor, executable) = try installed(companions: ["fakecli"])
    let manager = ToolManager(store: store, transport: StubToolTransport())
    await manager.register(descriptor)
    #expect(
      await manager.companionExecutablePath(for: descriptor.toolID, named: "fakecli") != nil)

    try replace(executable.deletingLastPathComponent().appendingPathComponent("fakecli"))
    #expect(await manager.executablePath(for: descriptor.toolID) == nil)
    #expect(
      await manager.companionExecutablePath(for: descriptor.toolID, named: "fakecli") == nil)
  }

  @Test("The launch scan reports a replaced program nobody has asked for yet")
  func theScanReports() async throws {
    let (store, descriptor, executable) = try installed()
    try replace(executable)
    let alerts = RecordingAlerts()
    let manager = ToolManager(
      store: store, transport: StubToolTransport(), alerts: alerts,
      discovery: ToolDiscovery(prefixes: []))
    await manager.register(descriptor)

    await manager.scanForExistingCopies()
    #expect(await alerts.alerts.map(\.dedupeKey) == [.toolInstalledCopyChanged(descriptor.id)])
  }

  @Test("An install recorded before digests were kept is still handed out")
  func anOlderRecordPasses() async throws {
    let (store, descriptor, executable) = try installed(recordingDigests: false)
    let manager = ToolManager(store: store, transport: StubToolTransport())
    await manager.register(descriptor)
    #expect(await manager.executablePath(for: descriptor.toolID) == executable.path)
  }

  @Test("An unchanged file is verified once; a changed one is verified again")
  func theVerdictIsRemembered() async throws {
    let (store, descriptor, executable) = try installed()
    let calls = Locked(0)
    let verifier = ManagedCopyVerifier { _, _, _ in
      calls.withLock { $0 += 1 }
      return nil
    }
    let manager = ToolManager(
      store: store, transport: StubToolTransport(), verifier: verifier)
    await manager.register(descriptor)

    for _ in 0..<5 { _ = await manager.executablePath(for: descriptor.toolID) }
    _ = await manager.status(of: descriptor.toolID)
    #expect(calls.value == 1)

    try replace(executable)
    _ = await manager.executablePath(for: descriptor.toolID)
    #expect(calls.value == 2)
  }

  @Test("A vendor that signs is held to its signature, not to the record beside the file")
  func aSigningVendorIsHeldToItsSignature() throws {
    // The digests are recorded from the file as it is, so the record agrees with it: what
    // refuses this copy is that a shell script carries no Developer ID signature at all.
    let (_, unsigned, executable) = try installed()
    let signing = ManagedToolDescriptor(
      id: unsigned.id, displayName: unsigned.displayName, summary: unsigned.summary,
      executableName: unsigned.executableName, source: unsigned.source, builds: unsigned.builds,
      signature: .pinnedTeam("ABCDE12345"), checksums: unsigned.checksums,
      versionProbe: unsigned.versionProbe)
    let build = InstalledBuild(
      version: "1.2.0", architecture: .host, executablePath: executable.path,
      sourceURL: "https://example.test/x",
      executableDigests: try ManagedCopyVerifier.digests(of: signing, executable: executable))

    let failure = ManagedCopyVerifier.standard.failure(signing, build, nil)
    #expect(failure?.contains("code signature") == true)
    #expect(ManagedCopyVerifier.standard.failure(unsigned, build, nil) == nil)
  }

  @Test("A signed tool checks companion signatures while an unsigned tool skips them")
  func companionSignatureFollowsDescriptorPolicy() throws {
    let (_, unsigned, executable) = try installed(companions: ["fakecli"])
    let signing = ManagedToolDescriptor(
      id: unsigned.id, displayName: unsigned.displayName, summary: unsigned.summary,
      executableName: unsigned.executableName, companionExecutables: ["fakecli"],
      source: unsigned.source, builds: unsigned.builds,
      signature: .pinnedTeam("ABCDE12345"), checksums: unsigned.checksums,
      versionProbe: unsigned.versionProbe)
    let build = InstalledBuild(
      version: "1.2.0", architecture: .host, executablePath: executable.path,
      sourceURL: "https://example.test/x",
      executableDigests: try ManagedCopyVerifier.digests(of: signing, executable: executable))

    #expect(
      ManagedCopyVerifier.standard.failure(signing, build, nil)?.contains("code signature") == true)
    #expect(ManagedCopyVerifier.standard.failure(unsigned, build, nil) == nil)
  }

  @Test("A program signed by somebody other than the pinned team is refused")
  func anotherSignerIsRefused() throws {
    // A real, validly signed program that is not a Developer ID build from this team.
    let (_, unsigned, _) = try installed()
    let signing = ManagedToolDescriptor(
      id: unsigned.id, displayName: unsigned.displayName, summary: unsigned.summary,
      executableName: "ls", source: unsigned.source, builds: unsigned.builds,
      signature: .pinnedTeam("ABCDE12345"), checksums: unsigned.checksums,
      versionProbe: unsigned.versionProbe)
    let build = InstalledBuild(
      version: "1.2.0", architecture: .host, executablePath: "/bin/ls",
      sourceURL: "https://example.test/x")
    #expect(ManagedCopyVerifier.standard.failure(signing, build, nil) != nil)
  }

  @Test("A file's stamp moves when the file is rewritten, and is absent when the file is")
  func stampsFollowTheFile() throws {
    let directory = try ToolFixtures.temporaryDirectory()
    let file = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.0.0", in: directory)
    let before = try #require(FileStamp(path: file.path))
    #expect(FileStamp(path: file.path) == before)
    try replace(file)
    #expect(FileStamp(path: file.path) != before)
    #expect(FileStamp(path: directory.appendingPathComponent("absent").path) == nil)
  }
}
