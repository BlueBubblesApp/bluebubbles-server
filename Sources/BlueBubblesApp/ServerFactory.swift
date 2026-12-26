//  ServerFactory
//  What `AppModel.start` calls to bring a server into existence, and what it does to the
//  process and the Mac on the way.
//
//  Both are injected so the start can run in a test. Called directly, the start takes the
//  Mac-wide single-instance lock (and so contends with a server running on the same Mac),
//  opens the real `app.db`, reads the real support directory for an install to migrate,
//  sets the process's activation policy, and can `exit` the process or lock the screen. A
//  test hands it a factory that builds over in-memory storage and effects that record what
//  they were asked to do, and so drives the real sequence: the order of the attaches, every
//  failure path, and the stop.
//
//  `live` is what the app runs; nothing else is.

import AppKit
import BBCore
import BBSettings
import BBSystem
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation

/// How a server is opened and assembled.
struct ServerFactory: Sendable {

  /// Refuses a second copy on this Mac; throws `SingleInstanceLock.AlreadyRunning`.
  var acquireInstanceLock: @Sendable () throws -> Void
  /// Drops the single-instance lock before spawning a replacement copy during relaunch.
  var releaseInstanceLock: @Sendable () -> Void = {}
  /// Opens storage and nothing else; see `ServerComposition.prepareStorage(options:)`.
  var prepareStorage:
    @Sendable (ServerComposition.Options) async throws -> ServerComposition.Storage
  /// Whether an earlier installation is waiting to be adopted; see `MigrationStateStore`.
  var migrationStatus: @Sendable (SettingsStore) async -> MigrationStatus
  /// Assembles the server over storage already open; see
  /// `ServerComposition.build(storage:options:)`.
  var build:
    @Sendable (ServerComposition.Storage, ServerComposition.Options) async throws -> RunningServer

  static let live = ServerFactory(
    acquireInstanceLock: { try SingleInstanceLock.acquire() },
    releaseInstanceLock: { SingleInstanceLock.release() },
    prepareStorage: { try await ServerComposition.prepareStorage(options: $0) },
    migrationStatus: { await MigrationStateStore.status(in: $0) },
    build: { try await ServerComposition.build(storage: $0, options: $1) }
  )
}

/// What a start does to the process and the Mac beyond the server: the Dock, FindMy, the
/// screen lock, and ending the process with a status launchd reads; and what a relaunch does,
/// opening a second copy and quitting this one. A quit a person asked for from a menu is not
/// this; it is `AppTermination.quit()`, which `quit` here calls.
///
/// A seam rather than calls, because each of these is something a test process must never
/// do: `NSApp` is nil in one, an `exit` ends the test run, and locking the screen ends the
/// remote session the tests may be running under.
struct HostEffects {

  /// Whether launchd started this process as the launch agent; see `LaunchAgentContract`.
  var isAgentProcess: @MainActor () -> Bool
  /// Ends the process with `code`. Never returns in the app; a test records the code.
  var exitProcess: @MainActor (Int32) -> Void
  /// The Dock icon's visibility and its badge; see `AppBehavior.applyDockVisibility`.
  var applyDock: @MainActor (_ hidden: Bool, _ badgeCount: Int, _ badgeEnabled: Bool) -> Void
  /// Launches FindMy, so the caches the FindMy endpoints read are refreshed.
  var openFindMy: @MainActor () -> Void
  /// Locks the screen; see `ScreenLock`.
  var lockScreen: @MainActor () async throws -> Void
  /// How long this Mac has been up.
  var systemUptime: @MainActor () -> TimeInterval
  /// Opens a new copy of this app beside the running one; see `AppModel.relaunch`. Throws
  /// when LaunchServices refuses, and the relaunch then keeps this copy running.
  var openNewInstance: @MainActor () async throws -> Void
  /// Quits through the delegate's shutdown; see `AppTermination.quit()`.
  var quit: @MainActor () -> Void
  /// Erases this installation's configuration; see `InstallationReset`.
  var eraseInstallation: @MainActor () async throws -> Void

  static var live: HostEffects {
    HostEffects(
      isAgentProcess: { LaunchAgentContract.isAgentProcess() },
      exitProcess: { exit($0) },
      applyDock: { hidden, count, enabled in
        AppBehavior.applyDockVisibility(hidden: hidden)
        AppBehavior.applyDockBadge(count: count, enabled: enabled)
      },
      openFindMy: { _ = AppBehavior.openFindMy() },
      lockScreen: { try await ScreenLock.lock() },
      systemUptime: { AppBehavior.systemUptime },
      openNewInstance: {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        // A copy LaunchServices opens starts with the login environment, not this one, so a
        // run redirected to another support directory would relaunch onto the real one: a
        // reset of a scratch install would come back as the person's own server.
        configuration.environment = ApplicationSupport.redirectionEnvironment
        _ = try await NSWorkspace.shared.openApplication(
          at: Bundle.main.bundleURL, configuration: configuration)
      },
      quit: { AppTermination.quit() },
      eraseInstallation: { try InstallationReset.live.run() }
    )
  }
}
