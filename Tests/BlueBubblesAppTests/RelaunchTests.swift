//  RelaunchTests
//  `AppModel.relaunch`, run for real against a stub server: which way out it takes, and that a
//  relaunch that could not open a new copy leaves this one running.
//
//  The relaunch opened the new copy through `NSWorkspace` and quit through `AppTermination`
//  directly, so the only part a test could reach was the route (`RelaunchRoute`). Both go
//  through `HostEffects` now, and `RecordedEffects` records them instead: nothing here opens a
//  second app or ends the test process.

import BBCore
import BBSystem
import Foundation
import Testing

@testable import BlueBubblesApp
@testable import BlueBubblesAppCore
@testable import BlueBubblesServerCore

@Suite("Relaunch")
@MainActor
struct RelaunchTests {

  private struct Refused: Error {}

  /// A model over a stub server, started and running.
  private static func runningModel(
    _ effects: RecordedEffects,
    onAcquireLock: (@Sendable () -> Void)? = nil,
    onReleaseLock: (@Sendable () -> Void)? = nil
  ) async -> AppModel {
    let model = AppModel(
      factory: ServerFactory(
        acquireInstanceLock: { onAcquireLock?() },
        releaseInstanceLock: { onReleaseLock?() },
        prepareStorage: { _ in try await StubServer.storage() },
        migrationStatus: { _ in MigrationStatus(steps: []) },
        build: { storage, _ in try await StubServer.build(over: storage) }),
      launchOptions: LaunchOptions(), host: effects.effects,
      startMinimizedWindow: StartMinimizedWindow(minimize: { _ in false }, restore: {}))
    model.beginStart()
    await model.settleStart()
    return model
  }

  @Test("Nothing watching: the server stops, releases the lock, opens a new copy, then quits")
  func reopensThenQuits() async throws {
    let effects = RecordedEffects()
    let releases = Locked(0)
    let model = await Self.runningModel(
      effects, onReleaseLock: { releases.withLock { $0 += 1 } })
    #expect(model.phase == .running)

    await model.relaunch()

    #expect(model.phase == .idle, "the server stops first, releasing the instance lock")
    #expect(releases.withLock { $0 } == 1, "the instance lock must be released before relaunch")
    #expect(effects.openedInstances == 1)
    #expect(effects.quits == 1)
    #expect(effects.terminations.isEmpty, "an ordinary quit, not an exit status")
  }

  @Test("A new copy that could not be opened re-acquires the lock and leaves this one running")
  func refusedOpenKeepsRunning() async throws {
    let effects = RecordedEffects()
    effects.openRefusal = Refused()
    let acquires = Locked(0)
    let releases = Locked(0)
    let model = await Self.runningModel(
      effects,
      onAcquireLock: { acquires.withLock { $0 += 1 } },
      onReleaseLock: { releases.withLock { $0 += 1 } })
    #expect(acquires.withLock { $0 } == 1)

    await model.relaunch()
    await model.settleStart()

    #expect(releases.withLock { $0 } == 1)
    #expect(acquires.withLock { $0 } == 2, "failed open must re-acquire the lock on restart")
    #expect(effects.quits == 0, "nothing quits when nothing replaced it")
    #expect(effects.openedInstances == 0)
    #expect(model.phase == .running, "the server this relaunch stopped is started again")
    await model.stop()
  }

  @Test("Started by the agent: the server stops and the exit status asks launchd for a copy")
  func handsToLaunchd() async throws {
    let effects = RecordedEffects()
    effects.isAgentProcess = true
    let model = await Self.runningModel(effects)

    await model.relaunch()

    #expect(model.phase == .idle)
    #expect(effects.terminations == [LaunchAgentContract.restartExitCode])
    #expect(effects.openedInstances == 0, "launchd opens the copy, not this one")
    #expect(effects.quits == 0)
  }

  // MARK: - Reset

  @Test("A reset stops the server, erases, then relaunches")
  func resetErasesThenRelaunches() async throws {
    let effects = RecordedEffects()
    let model = await Self.runningModel(effects)

    await model.resetInstallation()

    #expect(model.phase == .idle)
    #expect(effects.erasures == 1)
    #expect(effects.openedInstances == 1)
    #expect(effects.quits == 1)
  }

  @Test("A reset that could not erase keeps this copy running on what is still there")
  func refusedResetKeepsRunning() async throws {
    let effects = RecordedEffects()
    effects.eraseRefusal = Refused()
    let model = await Self.runningModel(effects)

    await model.resetInstallation()
    await model.settleStart()

    #expect(effects.erasures == 0)
    #expect(effects.openedInstances == 0, "nothing relaunches over a reset that did not happen")
    #expect(effects.quits == 0)
    #expect(model.phase == .running)
    await model.stop()
  }

}
