//  DylibInjectorTests
//  Injection preflight and retry policy, without quitting anyone's Messages.
//
//  The architecture check is the one that matters most and is the least obvious: dyld does
//  not fail loudly on a slice mismatch. It skips the inserted library, prints one line to
//  stderr, and lets Messages start normally, so the only symptom is a helper that never
//  connects. That is why it is caught before the app is killed rather than after.

import BBTestCore
import Foundation
import Testing

@testable import BBPrivateAPI

/// Records what the injector asked the OS to do, and answers however the test needs.
private final class FakeProcessRunner: ProcessRunning, @unchecked Sendable {

  private let lock = NSLock()
  private var _terminations: [String] = []
  private var _launches: [(executable: String, environment: [String: String])] = []

  var architecturesByPath: [String: [String]] = [:]
  var launchError: (any Error)?
  /// Whether the launched app reads as still running. False by default: an app that has gone
  /// gets no slow-launch grace, which keeps the retry tests counting one failure per wait.
  var appKeepsRunning = false
  /// Called after each termination is recorded, so a test can act while the app is quit.
  var onTerminate: (@Sendable () -> Void)?

  var terminations: [String] { lock.withLock { _terminations } }
  var launches: [(executable: String, environment: [String: String])] {
    lock.withLock { _launches }
  }

  func terminate(applicationNamed name: String) async {
    // `withLock` rather than lock/unlock: NSLock's paired calls are unavailable from an
    // async context, because a suspension between them would hold the lock across it.
    lock.withLock { _terminations.append(name) }
    onTerminate?()
  }

  func launch(executable: String, environment: [String: String]) throws {
    if let launchError { throw launchError }
    lock.withLock { _launches.append((executable, environment)) }
  }

  func architectures(of path: String) -> [String] {
    architecturesByPath[path] ?? []
  }

  func isRunning(executable: String) -> Bool { appKeepsRunning }
}

/// A dylib path that exists, so `verify` gets past its file check.
private func temporaryDylib() throws -> String {
  let path = NSTemporaryDirectory() + "bb-injector-test-\(UUID().uuidString).dylib"
  try Data([0xCA, 0xFE, 0xBA, 0xBE]).write(to: URL(fileURLWithPath: path))
  return path
}

/// Messages exists on every machine these tests run on, so it is a safe stand-in for a
/// parent application that resolves.
private func messagesTarget(dylibPath: String) -> DylibInjector.Target {
  DylibInjector.Target(
    applicationName: "Messages",
    bundleIdentifier: "com.apple.MobileSMS",
    dylibPath: dylibPath
  )
}

@Suite("Injection preflight")
struct InjectionPreflightTests {

  @Test("A missing dylib is reported by path")
  func missingDylib() async {
    let injector = DylibInjector(
      target: messagesTarget(dylibPath: "/nope/missing.dylib"),
      processRunner: FakeProcessRunner()
    )
    await #expect(throws: DylibInjectionError.dylibMissing(path: "/nope/missing.dylib")) {
      try await injector.verify()
    }
  }

  @Test("A missing parent application is reported by name")
  func missingParent() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let injector = DylibInjector(
      target: DylibInjector.Target(
        applicationName: "NotAnApplication",
        bundleIdentifier: "com.example.none",
        dylibPath: dylib
      ),
      processRunner: FakeProcessRunner()
    )
    await #expect(throws: DylibInjectionError.parentApplicationMissing(name: "NotAnApplication")) {
      try await injector.verify()
    }
  }

  /// The silent failure. An arm64 dylib cannot load into an arm64e process, and nothing
  /// reports it, so it is caught here, before the user's Messages is quit.
  @Test("An architecture mismatch is caught before anything is killed")
  func architectureMismatch() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let target = messagesTarget(dylibPath: dylib)
    runner.architecturesByPath[dylib] = ["arm64"]
    runner.architecturesByPath[target.executablePath ?? ""] = ["x86_64", "arm64e"]

    let injector = DylibInjector(target: target, processRunner: runner)
    await #expect(
      throws: DylibInjectionError.architectureMismatch(
        dylib: ["arm64"], parent: ["x86_64", "arm64e"]
      )
    ) {
      try await injector.verify()
    }
    // Nothing was touched.
    #expect(runner.terminations.isEmpty)
    #expect(runner.launches.isEmpty)
  }

  /// The same refusal, through the real header reader and the real Messages on this Mac.
  ///
  /// The fake above hands the injector names it chose, so it cannot see the reader naming a
  /// slice wrongly. On macOS 27 Messages ships `arm64e` and `arm64e.x1`, and the reader
  /// once read the second as `arm64`: an arm64 helper then shared a "slice" with Messages and
  /// passed. Only reading the real binary catches that.
  @Test("A thin arm64 helper is refused against the real Messages binary")
  func arm64HelperRefusedAgainstRealMessages() async throws {
    #if arch(arm64)
      let path = NSTemporaryDirectory() + "bb-injector-test-\(UUID().uuidString).dylib"
      // A thin 64-bit little-endian Mach-O header: CPU_TYPE_ARM64, CPU_SUBTYPE_ARM64_ALL.
      var header = Data([0xCF, 0xFA, 0xED, 0xFE])
      header.append(contentsOf: [0x0C, 0x00, 0x00, 0x01])
      header.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
      try header.write(to: URL(fileURLWithPath: path))
      defer { try? FileManager.default.removeItem(atPath: path) }

      let runner = SystemProcessRunner()
      #expect(runner.architectures(of: path) == ["arm64"])
      let target = messagesTarget(dylibPath: path)
      let parent = runner.architectures(of: try #require(target.executablePath))
      #expect(!parent.contains("arm64"), "Messages reported \(parent)")

      let injector = DylibInjector(target: target, processRunner: runner)
      await #expect(throws: DylibInjectionError.self) { try await injector.verify() }
    #endif
  }

  @Test("A shared slice passes")
  func matchingArchitecture() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let target = messagesTarget(dylibPath: dylib)
    runner.architecturesByPath[dylib] = ["x86_64", "arm64", "arm64e"]
    runner.architecturesByPath[target.executablePath ?? ""] = ["x86_64", "arm64e"]

    let injector = DylibInjector(target: target, processRunner: runner)
    await #expect(throws: Never.self) { try await injector.verify() }
  }

  /// Sharing A slice is not enough. An `arm64 x86_64` helper shares `x86_64` with
  /// Messages' `x86_64 arm64e`, and passed, but on Apple silicon Messages runs arm64e and
  /// dyld declines the insert without a word.
  @Test("A helper without the slice the parent runs is refused, even sharing another")
  func sharedSliceIsNotTheRunningSlice() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let target = messagesTarget(dylibPath: dylib)
    runner.architecturesByPath[dylib] = ["arm64", "x86_64"]
    runner.architecturesByPath[target.executablePath ?? ""] = ["x86_64", "arm64e"]

    let injector = DylibInjector(target: target, processRunner: runner)
    await #expect(throws: DylibInjectionError.self) {
      try await injector.verify(hostIsAppleSilicon: true)
    }
    // On Intel the same pair is fine: Messages runs x86_64 there.
    await #expect(throws: Never.self) { try await injector.verify(hostIsAppleSilicon: false) }
  }

  @Test("The slice a parent runs is the most capable one this Mac can run")
  func runningSlice() {
    #expect(DylibInjector.runningSlice(of: ["x86_64", "arm64e"], appleSilicon: true) == "arm64e")
    #expect(DylibInjector.runningSlice(of: ["x86_64", "arm64"], appleSilicon: true) == "arm64")
    #expect(DylibInjector.runningSlice(of: ["x86_64"], appleSilicon: true) == "x86_64")
    #expect(DylibInjector.runningSlice(of: ["x86_64", "arm64e"], appleSilicon: false) == "x86_64")
    #expect(DylibInjector.runningSlice(of: ["arm64e"], appleSilicon: false) == nil)
  }

  /// A header that cannot be read should not block injection; it would turn a diagnostic
  /// into a hard stop on a machine where the check simply could not run.
  @Test("An unreadable architecture list does not block injection")
  func unknownArchitecturesAreNotFatal() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let injector = DylibInjector(
      target: messagesTarget(dylibPath: dylib),
      processRunner: FakeProcessRunner()  // reports no slices for anything
    )
    await #expect(throws: Never.self) { try await injector.verify() }
  }

  @Test("Injected app launch environment forwards only standard session keys and injection overlay")
  func sanitizedLaunchEnvironmentDropsServerSecrets() {
    let base = [
      "HOME": "/Users/tester",
      "PATH": "/usr/bin:/bin",
      "LC_ALL": "en_US.UTF-8",
      "BLUEBUBBLES_SERVER_PASSWORD": "secret",
      "AWS_SECRET_ACCESS_KEY": "secret",
      "SSH_AUTH_SOCK": "/tmp/agent.sock",
    ]
    let overlay = [
      "DYLD_INSERT_LIBRARIES": "/tmp/libBlueBubblesHelper.dylib",
      "BLUEBUBBLES_FACETIME_IDLE_CAMERA_OFF": "1",
    ]
    let sanitized = SystemProcessRunner.sanitizedEnvironment(from: base, overlay: overlay)

    #expect(sanitized["HOME"] == "/Users/tester")
    #expect(sanitized["PATH"] == "/usr/bin:/bin")
    #expect(sanitized["LC_ALL"] == "en_US.UTF-8")
    #expect(sanitized["DYLD_INSERT_LIBRARIES"] == "/tmp/libBlueBubblesHelper.dylib")
    #expect(sanitized["BLUEBUBBLES_FACETIME_IDLE_CAMERA_OFF"] == "1")
    #expect(sanitized["BLUEBUBBLES_SERVER_PASSWORD"] == nil)
    #expect(sanitized["AWS_SECRET_ACCESS_KEY"] == nil)
    #expect(sanitized["SSH_AUTH_SOCK"] == nil)
  }
}

@Suite("Injection retry policy", .serialized)
struct InjectionRetryTests {

  private func injector(
    runner: FakeProcessRunner,
    policy: InjectionPolicy,
    dylib: String
  ) -> DylibInjector {
    DylibInjector(
      target: messagesTarget(dylibPath: dylib), policy: policy, processRunner: runner
    )
  }

  /// Registration is the only positive signal. Messages launching proves nothing, because
  /// dyld carries on without a library it declined.
  @Test("Registration ends the loop after one attempt")
  func registrationSucceeds() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 5,
        failureWindow: .seconds(15),
        registrationTimeout: .milliseconds(50),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )

    try await injector.inject { _ in true }

    #expect(runner.launches.count == 1)
    #expect(runner.terminations == ["Messages"])
    // The dylib goes in through the environment, which is the whole mechanism.
    #expect(runner.launches.first?.environment["DYLD_INSERT_LIBRARIES"] == dylib)
    #expect(await injector.failureCount == 0)
  }

  /// Five consecutive failures means injection is broken (usually SIP still enabled) and
  /// retrying forever would just restart the user's Messages in a loop.
  @Test("It gives up after the configured number of consecutive failures")
  func givesUpAfterLimit() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 3,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )

    await #expect(throws: DylibInjectionError.helperNeverRegistered(attempts: 3)) {
      try await injector.inject { _ in false }
    }
    #expect(runner.launches.count == 3)
  }

  /// `ServiceRegistry` will not start the Private API service unless SIP reads as disabled, so
  /// by the time this can be reported SIP has already been ruled out as far as this server can
  /// tell. Blaming it put "usually SIP still being enabled" directly under a note saying SIP
  /// is disabled.
  @Test("A helper that never registers is not blamed on SIP")
  func neverRegisteredDoesNotBlameSIP() {
    let sentence = DylibInjectionError.helperNeverRegistered(attempts: 3).body
    #expect(sentence.contains("never connected back"))
    #expect(!sentence.contains("System Integrity Protection"))
    #expect(!sentence.contains("SIP"))
  }

  /// A launch that throws counts as a failure too, rather than escaping the loop.
  @Test("A failed launch counts against the limit")
  func launchFailureCounts() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    struct LaunchFailure: Error {}
    let runner = FakeProcessRunner()
    runner.launchError = LaunchFailure()

    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 2,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )

    await #expect(throws: DylibInjectionError.helperNeverRegistered(attempts: 2)) {
      try await injector.inject { _ in false }
    }
  }

  /// The distinction the failure window draws: five instant failures means injection is
  /// broken. One failure every few minutes means the helper ran and then crashed, which is
  /// worth restarting indefinitely.
  @Test("A failure outside the window starts a fresh count")
  func windowResetsTheCount() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let injector = injector(
      runner: runner,
      // A window of effectively zero: every failure looks "old", so the count never
      // accumulates and the loop keeps going.
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 3,
        failureWindow: .nanoseconds(1),
        registrationTimeout: .milliseconds(10),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )

    let attempt = Task { try await injector.inject { _ in false } }
    // Still going after well past three attempts, because the counter keeps resetting. Waited
    // for rather than slept on: how many attempts fit in a fixed sleep is how fast this Mac is.
    try await waitUntil("a fourth launch attempt") { runner.launches.count > 3 }
    #expect(await injector.failureCount < 3)

    // And stopping must actually stop it. The flag has to stay set: the loop only sees it
    // after waking from its inter-attempt sleep, so a stop that cleared the flag on its
    // way out would be missed entirely and the loop would run forever.
    await injector.stop()
    _ = try? await attempt.value
    let afterStop = runner.launches.count
    try await Task.sleep(for: .milliseconds(100))
    #expect(runner.launches.count == afterStop)
  }

  /// The runtime's start deadline cancels an injection still waiting for its helper. Counted
  /// as a failure, the cancellation sent the loop round again: each pass quit the app, the
  /// canceled sleep threw at once, and the loop ran to the failure cap without relaunching,
  /// leaving the app quit and an alert blaming SIP.
  @Test("Canceling the registration wait ends the loop with the app running")
  func canceledWaitEndsTheLoop() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 5,
        failureWindow: .seconds(60),
        registrationTimeout: .seconds(30),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )
    let (waiting, waitStarted) = AsyncStream.makeStream(of: Void.self)

    let attempt = Task {
      try await injector.inject { timeout in
        waitStarted.yield()
        // Cancellation is the only thing that ends this wait early, as it is for
        // `RegistrationLatch.wait`, which answers false when canceled.
        try? await Task.sleep(for: timeout)
        return false
      }
    }
    for await _ in waiting { break }
    attempt.cancel()

    await #expect(throws: CancellationError.self) { try await attempt.value }
    #expect(runner.terminations.count == 1)
    #expect(runner.launches.count == 1)
    #expect(await injector.failureCount == 0)
  }

  /// A cold launch on a slow Mac outlasts `registrationTimeout`, and the helper connects only
  /// once the app has finished launching. Quitting it then starts the slow launch over, and a
  /// relaunch succeeds only because the first attempt warmed the disk cache. An app that is
  /// still running gets the allowance, without being relaunched.
  @Test("A still-running app gets the slow-launch allowance instead of a relaunch")
  func slowLaunchIsWaitedFor() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    runner.appKeepsRunning = true
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 5,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        slowLaunchAllowance: .milliseconds(20),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )
    let waits = WaitLog()

    // Silent for the ordinary wait, registered during the allowance.
    try await injector.inject { timeout in
      await waits.record(timeout)
      return await waits.count > 1
    }

    #expect(await waits.timeouts == [.milliseconds(10), .milliseconds(20)])
    #expect(runner.launches.count == 1)
    #expect(runner.terminations.count == 1)
    #expect(await injector.failureCount == 0)
  }

  /// An app that has exited has nothing left to wait for, so the ordinary retry runs at once.
  @Test("An app that has gone is relaunched without the allowance")
  func exitedAppGetsNoAllowance() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    runner.appKeepsRunning = false
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 2,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        slowLaunchAllowance: .seconds(60),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )
    let waits = WaitLog()

    await #expect(throws: DylibInjectionError.helperNeverRegistered(attempts: 2)) {
      try await injector.inject { timeout in
        await waits.record(timeout)
        return false
      }
    }
    #expect(await waits.timeouts == [.milliseconds(10), .milliseconds(10)])
    #expect(runner.launches.count == 2)
  }

  /// Once per injection. An app that stays running and silent through the whole allowance is
  /// the helper failing, not a slow disk; granting it on every attempt would take five
  /// allowances to say so.
  @Test("The allowance is granted once, not on every attempt")
  func allowanceIsGrantedOnce() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    runner.appKeepsRunning = true
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 3,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        slowLaunchAllowance: .milliseconds(20),
        relaunchDelay: .milliseconds(1)),
      dylib: dylib
    )
    let waits = WaitLog()

    await #expect(throws: DylibInjectionError.helperNeverRegistered(attempts: 3)) {
      try await injector.inject { timeout in
        await waits.record(timeout)
        return false
      }
    }
    #expect(
      await waits.timeouts == [
        .milliseconds(10), .milliseconds(20), .milliseconds(10), .milliseconds(10),
      ])
    #expect(runner.launches.count == 3)
  }

  /// A cancellation that lands while the app is quit relaunches it before ending: honoring
  /// it at once would leave the user's Messages closed.
  @Test("Canceling while the app is quit relaunches it before ending")
  func canceledRelaunchDelayStillLaunches() async throws {
    let dylib = try temporaryDylib()
    defer { try? FileManager.default.removeItem(atPath: dylib) }

    let runner = FakeProcessRunner()
    let injector = injector(
      runner: runner,
      policy: InjectionPolicy(
        maximumConsecutiveFailures: 5,
        failureWindow: .seconds(60),
        registrationTimeout: .milliseconds(10),
        relaunchDelay: .seconds(30)),
      dylib: dylib
    )
    let (terminated, terminatedOnce) = AsyncStream.makeStream(of: Void.self)
    runner.onTerminate = { terminatedOnce.yield() }

    let attempt = Task { try await injector.inject { _ in false } }
    for await _ in terminated { break }
    attempt.cancel()

    await #expect(throws: CancellationError.self) { try await attempt.value }
    #expect(runner.terminations.count == 1)
    #expect(runner.launches.count == 1)
    #expect(runner.launches.first?.environment["DYLD_INSERT_LIBRARIES"] == dylib)
    #expect(await injector.failureCount == 0)
  }
}

/// Every registration wait the injector asked for, in order.
private actor WaitLog {
  private(set) var timeouts: [Duration] = []
  var count: Int { timeouts.count }
  func record(_ timeout: Duration) { timeouts.append(timeout) }
}
