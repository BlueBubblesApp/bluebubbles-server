//  ToolDiscoveryTests
//  Using a copy of a program that was already on this Mac, and refusing the ones that would
//  not work.
//
//  Nothing is stubbed. `ToolFixtures` explains why for the installer and the same reasoning
//  is sharper here: discovery touches no network at all, and every step it takes is a real
//  filesystem question — is this executable, is its directory writable by anyone, does the
//  companion sit beside it, what does the binary say when it is run. A double would answer
//  all of those from a dictionary and prove nothing. So the prefixes are real directories in
//  a temporary tree, and the "binaries" are real scripts that really execute.
//
//  Two of these tests exist because the natural, prudent-looking version of a rule silently
//  switches the whole feature off rather than failing loudly. They are marked where they sit.

import BBCore
import BBDiagnostics
import BBServiceKit
import BBTestSupport
import BBTooling
import Foundation
import Testing

@Suite("Programs already on this Mac", .serialized)
struct ToolDiscoveryTests {

  // MARK: - Helpers

  /// A tool shaped like zrok: a floor, and a ceiling that excludes a published major.
  private func descriptor(
    id: String = "faketool",
    executableName: String? = nil,
    companions: [String] = [],
    compatible: ToolVersionRange? = ToolVersionRange(atLeast: "1.1.11", below: "2.0.0")
  ) -> ManagedToolDescriptor {
    ManagedToolDescriptor(
      id: id,
      displayName: id,
      summary: "A test program.",
      executableName: executableName ?? id,
      companionExecutables: companions,
      source: .rollingURL,
      builds: ToolArchitecture.allCases.map {
        ToolBuild(architecture: $0, download: .url("https://example.test/x"), archive: .zip)
      },
      signature: .trustOnFirstUse,
      compatible: compatible,
      versionProbe: VersionProbe(arguments: ["version"], timeoutSeconds: 5)
    )
  }

  private func manager(
    prefixes: [String], root: URL, alerts: RecordingAlerts? = nil,
    isInUse: @escaping @Sendable (String) async -> Bool = { _ in true }
  ) -> ToolManager {
    ToolManager(
      store: ToolStore(root: root),
      transport: StubToolTransport(),
      alerts: alerts,
      discovery: ToolDiscovery(prefixes: prefixes),
      isInUse: isInUse
    )
  }

  // MARK: - Finding one

  @Test("A usable copy on this Mac is used, and nothing is downloaded")
  func usesWhatIsAlreadyHere() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let binary = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.1.11", in: prefix)

    let tool = descriptor()
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(tool)

    // Before the scan there is nothing to hand a service: resolution is synchronous and
    // cannot go looking on its own.
    #expect(await manager.executablePath(for: "faketool") == nil)

    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == binary.path)
    #expect(await manager.status(of: "faketool")?.origin == .discovered)
    #expect(
      await manager.status(of: "faketool")?.copyOnThisMac
        == .usable(path: binary.path, version: "1.1.11"))
  }

  @Test("A copy older than the declared floor is refused, and says so")
  func refusesTooOld() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.0.4", in: prefix)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
    guard
      case .incompatible(_, let version, let requirement)? =
        await manager.status(of: "faketool")?.copyOnThisMac
    else {
      Issue.record("expected an incompatible copy")
      return
    }
    #expect(version == "1.0.4")
    // The sentence names the bar, because "not being used" without it sends someone hunting.
    #expect(requirement == "1.1.11 or newer, below 2.0.0")
  }

  /// **The zrok test, and the reason a floor alone is not enough.**
  ///
  /// zrok 2 removed `zrok share reserved`, which the connection method invokes. A 2.0.4 in
  /// /opt/homebrew/bin clears any floor and then fails when a reserved share is opened — at
  /// runtime, on a machine nobody is sitting at.
  @Test("A copy at or above the exclusive ceiling is refused, though it clears the floor")
  func refusesAboveCeiling() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "2.0.4", in: prefix)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(ToolVersionRange(atLeast: "1.1.11", below: "2.0.0").contains("2.0.4") == false)
    #expect(await manager.executablePath(for: "faketool") == nil)
  }

  @Test("A daemon with no companion beside it is not adopted")
  func requiresCompanions() async throws {
    // The shape `/usr/local/bin/tailscale` has on a Mac with the Tailscale app: a CLI, with
    // no daemon anywhere near it. Here it is the other way round, which is the case the scan
    // actually meets, since the descriptor's executable IS the daemon.
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "fakedaemon", version: "1.2.0", in: prefix)

    let tool = descriptor(
      id: "fakedaemon", companions: ["fakecli"],
      compatible: ToolVersionRange(atLeast: "1.0.0")
    )
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(tool)
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "fakedaemon") == nil)

    // With the companion beside it, the same directory is fine.
    _ = try ToolFixtures.fakeExecutable(named: "fakecli", version: "1.2.0", in: prefix)
    await manager.scanForExistingCopy("fakedaemon")
    #expect(await manager.executablePath(for: "fakedaemon") != nil)
    #expect(
      await manager.companionExecutablePath(for: "fakedaemon", named: "fakecli") != nil)
  }

  @Test("A tool that declares no compatible range is never adopted from disk")
  func noRangeMeansNoDiscovery() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "9.9.9", in: prefix)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor(compatible: nil))
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
    #expect(await manager.status(of: "faketool")?.copyOnThisMac == .notConsidered)
  }

  // MARK: - The two rules that fail silently when written the natural way

  /// **Measured, not reasoned about.** `/opt/homebrew/bin` is `drwxrwxr-x`, group `admin`,
  /// on every Apple Silicon Mac. A "not group-writable" rule reads as prudent and refuses
  /// Homebrew everywhere — the exact case this feature exists for — with no error anywhere.
  @Test("A group-writable prefix owned by this user is accepted: the Homebrew layout")
  func acceptsGroupWritablePrefix() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o775], ofItemAtPath: prefix.path)
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.1.11", in: prefix)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") != nil)
  }

  @Test("A world-writable directory is refused: anyone could have put that there")
  func refusesWorldWritablePrefix() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.1.11", in: prefix)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o777], ofItemAtPath: prefix.path)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
  }

  /// **Also measured.** Every entry in `/opt/homebrew/bin` is a symlink into
  /// `../Cellar/<formula>/<version>/bin/`. Resolving the link and then requiring the TARGET
  /// to sit inside an allowed prefix refuses every Homebrew install; the allowlist is about
  /// the path we look up.
  @Test("A symlink out of the prefix, the way Homebrew lays them out, is followed")
  func followsHomebrewShapedSymlink() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let cellar = try ToolFixtures.temporaryDirectory()
    let real = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.5.0", in: cellar)
    let link = prefix.appendingPathComponent("faketool")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == link.path)
  }

  @Test("A symlink pointing into a world-writable directory is refused")
  func refusesSymlinkToWorldWritableDirectory() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let writableTargetDir = try ToolFixtures.temporaryDirectory()
    let real = try ToolFixtures.fakeExecutable(
      named: "faketool", version: "1.5.0", in: writableTargetDir)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o777], ofItemAtPath: writableTargetDir.path)
    let link = prefix.appendingPathComponent("faketool")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()
    #expect(await manager.executablePath(for: "faketool") == nil)

    await #expect(throws: ToolError.self) {
      _ = try await manager.adoptExternalBinary(at: link.path, for: "faketool")
    }
  }

  @Test("A companion binary pointing into a world-writable directory is refused")
  func refusesWorldWritableCompanion() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let writableDir = try ToolFixtures.temporaryDirectory()
    let binary = try ToolFixtures.fakeExecutable(named: "fakedaemon", version: "1.2.0", in: prefix)
    let realCompanion = try ToolFixtures.fakeExecutable(
      named: "fakecli", version: "1.2.0", in: writableDir)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o777], ofItemAtPath: writableDir.path)
    try FileManager.default.createSymbolicLink(
      at: prefix.appendingPathComponent("fakecli"), withDestinationURL: realCompanion)

    let tool = descriptor(
      id: "fakedaemon", companions: ["fakecli"], compatible: ToolVersionRange(atLeast: "1.0.0"))
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(tool)
    await manager.scanForExistingCopies()
    #expect(await manager.executablePath(for: "fakedaemon") == nil)

    await #expect(throws: ToolError.self) {
      _ = try await manager.adoptExternalBinary(at: binary.path, for: "fakedaemon")
    }
  }

  // MARK: - Order

  @Test("The prefixes are searched in order, and a candidate that fails does not stop it")
  func searchesInOrderAndKeepsGoing() async throws {
    let first = try ToolFixtures.temporaryDirectory()
    let second = try ToolFixtures.temporaryDirectory()
    // In the first prefix: a file with the execute bit that cannot actually run. This is
    // the wrong-architecture case, which must not hide a working copy further down.
    let broken = first.appendingPathComponent("faketool")
    try Data([0x00, 0x01, 0x02]).write(to: broken)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: broken.path)
    let working = try ToolFixtures.fakeExecutable(
      named: "faketool", version: "1.4.0", in: second)

    let manager = manager(
      prefixes: [first.path, second.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == working.path)
  }

  // MARK: - Resolution order

  @Test("A managed install is not displaced by a copy found on this Mac")
  func managedWins() async throws {
    let root = try ToolFixtures.temporaryDirectory()
    let installDirectory = try ToolFixtures.temporaryDirectory()
    let managed = try ToolFixtures.fakeExecutable(
      named: "faketool", version: "1.2.0", in: installDirectory)

    let store = ToolStore(root: root)
    var state = ToolState(toolID: "faketool")
    state.installed = InstalledBuild(
      version: "1.2.0", architecture: .host, executablePath: managed.path,
      sourceURL: "https://example.test/x"
    )
    try store.save(state)

    let prefix = try ToolFixtures.temporaryDirectory()
    let onDisk = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.9.0", in: prefix)

    // The fixture declares a vendor that signs and stands a shell script in for its build,
    // which the launch check rightly refuses; this is about the ORDER, so the copy is vouched
    // for here. `ManagedCopyVerificationTests` holds the check itself.
    let manager = ToolManager(
      store: store, transport: StubToolTransport(),
      discovery: ToolDiscovery(prefixes: [prefix.path]),
      verifier: ManagedCopyVerifier { _, _, _ in nil }
    )
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    // Found, reported, and deliberately not used: discovery fills the empty slot, it does
    // not change what a working server runs.
    #expect(await manager.executablePath(for: "faketool") == managed.path)
    #expect(await manager.status(of: "faketool")?.origin == .managed)
    #expect(
      await manager.status(of: "faketool")?.copyOnThisMac
        == .usable(path: onDisk.path, version: "1.9.0"))
  }

  @Test("Asking for a dedicated install ignores what is on this Mac, and clears any choice")
  func dedicatedPreference() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let onDisk = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.3.0", in: prefix)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()
    #expect(await manager.executablePath(for: "faketool") == onDisk.path)

    // Also point at it explicitly, so the clearing below is actually doing something.
    _ = try await manager.adoptExternalBinary(at: onDisk.path, for: "faketool")
    #expect(await manager.status(of: "faketool")?.origin == .external)

    try await manager.setPreference(.dedicated, for: "faketool")
    #expect(await manager.executablePath(for: "faketool") == nil)
    // Cleared at the write, so it cannot reappear when the preference flips back.
    #expect(await manager.status(of: "faketool")?.state.externalPath == nil)

    try await manager.setPreference(.automatic, for: "faketool")
    #expect(await manager.executablePath(for: "faketool") == onDisk.path)
    #expect(await manager.status(of: "faketool")?.origin == .discovered)
  }

  // MARK: - Adoption

  @Test("An explicit choice runs the same checks, and names what is wrong")
  func explicitChoiceIsChecked() async throws {
    let directory = try ToolFixtures.temporaryDirectory()
    let tooOld = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.0.0", in: directory)

    let manager = manager(prefixes: [], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await #expect(throws: ToolError.self) {
      _ = try await manager.adoptExternalBinary(at: tooOld.path, for: "faketool")
    }
    #expect(await manager.executablePath(for: "faketool") == nil)
  }

  @Test("A chosen program with no readable version is refused, then allowed when confirmed")
  func unreadableVersionNeedsConfirming() async throws {
    let directory = try ToolFixtures.temporaryDirectory()
    let mute = directory.appendingPathComponent("faketool")
    try "#!/bin/sh\necho nothing useful here\n".write(to: mute, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mute.path)

    let manager = manager(prefixes: [], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await #expect(throws: ToolError.self) {
      _ = try await manager.adoptExternalBinary(at: mute.path, for: "faketool")
    }
    // The person pointed at this exact file, so they may overrule the check they cannot pass.
    _ = try await manager.adoptExternalBinary(
      at: mute.path, for: "faketool", ifVersionUnreadable: .accept)
    #expect(await manager.executablePath(for: "faketool") == mute.path)
  }

  @Test("A scan never adopts a copy whose version it could not read")
  func scanRefusesUnreadableVersion() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let mute = prefix.appendingPathComponent("faketool")
    try "#!/bin/sh\necho nothing useful here\n".write(to: mute, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mute.path)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
    #expect(
      await manager.status(of: "faketool")?.copyOnThisMac == .unreadableVersion(path: mute.path))
  }

  // MARK: - Drift

  @Test("A copy that is upgraded out of range stops being used, and says so out loud")
  func driftIsReported() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.1.11", in: prefix)

    let alerts = RecordingAlerts()
    let manager = manager(
      prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory(), alerts: alerts)
    await manager.register(descriptor())
    await manager.scanForExistingCopies()
    #expect(await manager.status(of: "faketool")?.origin == .discovered)

    // `brew upgrade faketool`, landing zrok 2's equivalent.
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "2.0.4", in: prefix)
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
    let titles = await alerts.titles
    #expect(titles.contains { $0.contains("has changed") })
  }

  /// The same upgrade under a connection method that does not run this program: recorded,
  /// so its page is right, and not announced, because nothing the server runs has changed.
  @Test("A copy nothing enabled uses changes quietly: recorded, not announced")
  func driftOfAToolNotInUseIsQuiet() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.1.11", in: prefix)

    let alerts = RecordingAlerts()
    let manager = manager(
      prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory(), alerts: alerts,
      isInUse: { _ in false })
    await manager.register(descriptor())
    await manager.scanForExistingCopies()
    #expect(await manager.status(of: "faketool")?.origin == .discovered)

    _ = try ToolFixtures.fakeExecutable(named: "faketool", version: "2.0.4", in: prefix)
    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == nil)
    #expect(await manager.status(of: "faketool")?.state.discovered?.version == "2.0.4")
    #expect(await alerts.alerts.isEmpty)
  }

  // MARK: - A record that cannot be saved

  /// Puts a directory where the state file goes, which no atomic write can rename over.
  private func blockStateFile(for toolID: String, root: URL) throws {
    let file = ToolStore(root: root).layout(for: toolID).stateFile
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
  }

  @Test("A choice that cannot be saved is refused, and nothing changes")
  func unsavedChoiceIsRefused() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let onDisk = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.3.0", in: prefix)
    let root = try ToolFixtures.temporaryDirectory()
    let alerts = RecordingAlerts()
    let manager = manager(prefixes: [prefix.path], root: root, alerts: alerts)
    await manager.register(descriptor())
    try blockStateFile(for: "faketool", root: root)

    await #expect(throws: (any Error).self) {
      _ = try await manager.adoptExternalBinary(at: onDisk.path, for: "faketool")
    }
    #expect(await manager.status(of: "faketool")?.state.externalPath == nil)
    // The person is told by the failure itself, so there is nothing to alert about.
    #expect(await alerts.titles.isEmpty)
  }

  @Test("An observation that cannot be saved is kept, and says so out loud")
  func unsavedObservationIsReported() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let onDisk = try ToolFixtures.fakeExecutable(named: "faketool", version: "1.3.0", in: prefix)
    let root = try ToolFixtures.temporaryDirectory()
    let alerts = RecordingAlerts()
    let manager = manager(prefixes: [prefix.path], root: root, alerts: alerts)
    await manager.register(descriptor())
    try blockStateFile(for: "faketool", root: root)

    await manager.scanForExistingCopies()

    #expect(await manager.executablePath(for: "faketool") == onDisk.path)
    #expect(await alerts.titles.contains { $0.contains("Could not save") })
  }

  @Test("An unchanged binary is not run a second time")
  func steadyStateSpawnsNothing() async throws {
    // The fake records every run, so "was it probed again" is a real observation rather
    // than an assumption about caching.
    let prefix = try ToolFixtures.temporaryDirectory()
    let ledger = prefix.appendingPathComponent("runs.txt")
    let binary = prefix.appendingPathComponent("faketool")
    try """
    #!/bin/sh
    echo ran >> "\(ledger.path)"
    echo "faketool version 1.1.11"
    """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: binary.path)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await manager.scanForExistingCopies()
    let afterFirst =
      (try? String(contentsOf: ledger, encoding: .utf8))?
      .split(separator: "\n").count ?? 0
    #expect(afterFirst == 1)

    await manager.scanForExistingCopies()
    await manager.scanForExistingCopies()
    let afterMore =
      (try? String(contentsOf: ledger, encoding: .utf8))?
      .split(separator: "\n").count ?? 0
    #expect(afterMore == 1, "an unchanged binary was probed \(afterMore) times")
  }

  // MARK: - A probe that did not finish, and asking again

  /// A program whose answer depends on a marker file, so the verdict can change while the
  /// binary's fingerprint does not: the shape of a probe that failed once for a reason that
  /// has nothing to do with the file.
  private func moodyExecutable(in prefix: URL) throws -> (binary: URL, marker: URL, runs: URL) {
    let marker = prefix.appendingPathComponent("answers")
    let runs = prefix.appendingPathComponent("runs.txt")
    let binary = prefix.appendingPathComponent("faketool")
    try """
    #!/bin/sh
    echo ran >> "\(runs.path)"
    if [ -f "\(marker.path)" ]; then echo "faketool version 1.1.11"; else echo "starting up"; fi
    """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: binary.path)
    return (binary, marker, runs)
  }

  private func runCount(_ ledger: URL) -> Int {
    (try? String(contentsOf: ledger, encoding: .utf8))?.split(separator: "\n").count ?? 0
  }

  @Test("A scan that is cut short records nothing, and the next one reads the copy")
  func interruptedScanRecordsNothing() async throws {
    // The failure: the startup scan's bound canceled a slow first probe, the
    // killed child's empty output was recorded as "no readable version", and a copy that
    // answers perfectly well was refused from then on.
    let prefix = try ToolFixtures.temporaryDirectory()
    let binary = prefix.appendingPathComponent("faketool")
    try """
    #!/bin/sh
    sleep 1
    echo "faketool version 1.1.11"
    """.write(to: binary, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o755], ofItemAtPath: binary.path)

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await #expect(throws: TimedOut.self) {
      try await withTimeout(.milliseconds(200)) { await manager.scanForExistingCopies() }
    }
    #expect(await manager.status(of: "faketool")?.copyOnThisMac == .notLookedYet)
    #expect(await manager.status(of: "faketool")?.state.discovered == nil)

    await manager.scanForExistingCopies()
    #expect(
      await manager.status(of: "faketool")?.copyOnThisMac
        == .usable(path: binary.path, version: "1.1.11"))
  }

  @Test("A scan that is cut short keeps what the tools that did answer said")
  func interruptedScanKeepsFinishedAnswers() async throws {
    // The launch waits on this scan for five seconds. One probe that outlasts the bound must
    // not cost the others their answers, or every launch would probe all of them again; only
    // the probe that was cut short is asked again, by the next scan.
    let prefix = try ToolFixtures.temporaryDirectory()
    for (name, delay) in [("quicktool", 0), ("slowtool", 30)] {
      let binary = prefix.appendingPathComponent(name)
      try """
      #!/bin/sh
      sleep \(delay)
      echo "\(name) version 1.1.11"
      """.write(to: binary, atomically: true, encoding: .utf8)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: binary.path)
    }

    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor(id: "quicktool"))
    await manager.register(descriptor(id: "slowtool"))

    // Four seconds: the quick tool's probe is one shell script, which answers far inside that
    // on any Mac, and the slow tool's thirty outlasts it on any Mac. Under the descriptor's
    // own five-second probe timeout, so the scan's bound is what cuts the slow probe short.
    await #expect(throws: TimedOut.self) {
      try await withTimeout(.seconds(4)) { await manager.scanForExistingCopies() }
    }
    #expect(
      await manager.status(of: "quicktool")?.copyOnThisMac
        == .usable(path: prefix.appendingPathComponent("quicktool").path, version: "1.1.11"))
    #expect(await manager.status(of: "slowtool")?.copyOnThisMac == .notLookedYet)
  }

  @Test("A refused copy is asked again by the next scan, though the file has not changed")
  func refusalIsNotSettled() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let tool = try moodyExecutable(in: prefix)
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await manager.scanForExistingCopies()
    #expect(
      await manager.status(of: "faketool")?.copyOnThisMac
        == .unreadableVersion(path: tool.binary.path))

    try Data().write(to: tool.marker)
    await manager.scanForExistingCopies()
    #expect(await manager.executablePath(for: "faketool") == tool.binary.path)
    #expect(runCount(tool.runs) == 2)
  }

  @Test("Check Again runs an unchanged copy again, where a scan would trust its record")
  func checkAgainReprobes() async throws {
    let prefix = try ToolFixtures.temporaryDirectory()
    let tool = try moodyExecutable(in: prefix)
    try Data().write(to: tool.marker)
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())

    await manager.scanForExistingCopies()
    await manager.scanForExistingCopies()
    #expect(runCount(tool.runs) == 1)

    await manager.scanForExistingCopy("faketool")
    #expect(runCount(tool.runs) == 2)
    #expect(await manager.status(of: "faketool")?.activity == .idle)
  }

  @Test("Choosing the file a scan refused replaces what the scan recorded about it")
  func choosingReplacesTheScansRecord() async throws {
    // Otherwise one page said "using 1.104.4, which you chose" above "there is a copy at
    // that path that does not report a version", about the same file.
    let prefix = try ToolFixtures.temporaryDirectory()
    let tool = try moodyExecutable(in: prefix)
    let manager = manager(prefixes: [prefix.path], root: try ToolFixtures.temporaryDirectory())
    await manager.register(descriptor())
    await manager.scanForExistingCopies()

    try Data().write(to: tool.marker)
    _ = try await manager.adoptExternalBinary(at: tool.binary.path, for: "faketool")

    let status = try #require(await manager.status(of: "faketool"))
    #expect(status.origin == .external)
    #expect(status.copyOnThisMac == .usable(path: tool.binary.path, version: "1.1.11"))
    #expect(status.activity == .idle)
  }
}
