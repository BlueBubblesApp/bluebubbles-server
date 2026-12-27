//  AppTermination
//  The one door out of the app, and the one way back in.
//
//  Every quit goes through `NSApplication.terminate`, so that it reaches
//  `applicationShouldTerminate`: the shutdown with a hard deadline, and the sweep for daemons
//  a lost race abandoned. The menu bar's Quit stopped the
//  server ITSELF and then terminated, so the delegate found no server and quit at once: a
//  service that hung on stop hung Quit for ever, and a tunnel's daemon outlived the app.
//  `SharedComponentPolicyTests` refuses this app's `terminate` anywhere in the app but here.
//
//  **A sheet goes first, whoever asked.** With a sheet attached to a window, `terminate`
//  never reaches the delegate: measured on a dev bundle in first-launch setup, a `SIGTERM`
//  logged that it was quitting and the process stayed up, and an Apple Event quit came back
//  "User canceled", which on a Mac in setup is a logout BlueBubbles cancels. Any sheet does it,
//  not only setup's: the same measurement with the Add Contact sheet open. So `quit` closes
//  every window presenting a sheet and terminates on the next run-loop turn, and every route
//  out comes
//  here: the menu bar's Quit, ⌘Q (the `.appTermination` command group), the quit Apple Event
//  (`installQuitHandler`), a signal, and the setup sheets' own Quit buttons.

import AppKit
import Logging

enum AppTermination {

  /// Whether the quit in progress began with a termination signal rather than a person.
  /// `LaunchAgentContract.marksQuitRequest` is why it matters.
  @MainActor
  private(set) static var initiatedBySignal = false

  /// Quits through the delegate's shutdown, ending any sheet first; see the header.
  @MainActor
  static func quit() {
    let route = QuitRoute.choose(endedASheet: closeWindowsPresentingSheets())
    // `debug`: the line that tells "Quit did nothing" from "Quit was never asked".
    Logger(label: "bluebubbles.app").debug(
      "Quit asked", metadata: ["route": "\(route)"])
    switch route {
    case .now:
      NSApplication.shared.terminate(nil)
    case .nextTurn:
      DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
    }
  }

  /// Closes every window that is presenting a sheet, and says whether there was one.
  ///
  /// The WINDOW, not the sheet: SwiftUI presents a sheet from state (a model's `isPresented`,
  /// a view's `@State`), and puts one that AppKit's `endSheet` took down straight back while
  /// that state is still true, measured with both the setup sheet and the Add Contact sheet.
  /// No state needs telling when the window is gone, and the process follows a turn later.
  @MainActor
  private static func closeWindowsPresentingSheets() -> Bool {
    let presenting = NSApplication.shared.windows.filter { $0.attachedSheet != nil }
    for window in presenting { window.close() }
    return !presenting.isEmpty
  }

  /// Makes the quit Apple Event (a logout, a restart, `tell application … to quit`) take
  /// `quit`, rather than AppKit's handler, which calls `terminate` over an open sheet.
  @MainActor
  static func installQuitHandler() {
    NSAppleEventManager.shared().setEventHandler(
      quitEventHandler,
      andSelector: #selector(QuitEventHandler.handle(_:withReply:)),
      forEventClass: AEEventClass(kCoreEventClass),
      andEventID: AEEventID(kAEQuitApplication))
  }

  /// Quits through the delegate's shutdown because a termination signal arrived.
  @MainActor
  static func quitForSignal() {
    initiatedBySignal = true
    quit()
  }

}

/// Whether a quit can terminate now or has to wait a turn for a sheet to come down.
enum QuitRoute: Equatable {
  case now
  case nextTurn

  static func choose(endedASheet: Bool) -> QuitRoute {
    endedASheet ? .nextTurn : .now
  }
}

/// The target of the quit Apple Event; an `NSObject` because the event manager takes a
/// selector.
private final class QuitEventHandler: NSObject {
  @objc func handle(_: NSAppleEventDescriptor, withReply _: NSAppleEventDescriptor) {
    // Apple Events are delivered on the main thread.
    MainActor.assumeIsolated { AppTermination.quit() }
  }
}

/// How a relaunch reaches a fresh process, decided off the model so it can be tested.
enum RelaunchRoute: Equatable {
  /// launchd started this copy as the agent: stop the server, then exit with
  /// `LaunchAgentContract.restartExitCode`, and launchd starts the new copy. Opening one
  /// ourselves would end this process with the 0 of an ordinary quit, which launchd reads as
  /// "stay down", and the copy it did not start would be supervised by nothing.
  case handToLaunchd
  /// Nothing is watching: stop the server first, which releases the single-instance lock
  /// the new copy has to take, then open it, then quit. Opened while this copy still held
  /// the lock, the new one started as "already running". The new copy hands itself to the
  /// agent if one is registered (`LaunchAtLogin.shouldHandOver`).
  case reopenAfterStopping

  static func choose(isAgentProcess: Bool) -> RelaunchRoute {
    isAgentProcess ? .handToLaunchd : .reopenAfterStopping
  }
}

/// Held for the life of the process, because the event manager does not retain its handler:
/// a file-scope `let`, as `terminationSignals` is, for process-wide event handling.
@MainActor
private let quitEventHandler = QuitEventHandler()
