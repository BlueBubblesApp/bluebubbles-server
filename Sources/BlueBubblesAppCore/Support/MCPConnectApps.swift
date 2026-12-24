//  MCPConnectApps
//  The connect panel's buttons on this Mac: open Terminal, show a folder in Finder, open or
//  restart Claude Desktop, and know whether Claude Desktop is installed and running.
//
//  Everything goes through `NSWorkspace` and `NSRunningApplication`; no program is started
//  by path and no `Process` is built. An app is found by its bundle identifier, so one moved
//  out of /Applications is still found, and one that is not installed is said to be missing
//  rather than guessed at.
//
//  A restart asks Claude Desktop to quit, the way the Dock's Quit does, waits a bounded time
//  for it to be gone, and opens it again. One that does not quit in that time is left
//  running and said so: a force quit could lose what the person had open.

import AppKit
import BBAuth
import BBCore
import Foundation

package enum MCPConnectApps {

  /// Claude Desktop's bundle identifier, as its Info.plist gives it.
  package static let claudeDesktopBundleID = "com.anthropic.claudefordesktop"
  static let terminalBundleID = "com.apple.Terminal"

  /// How long a restart waits for Claude Desktop to quit.
  static let quitWait = RetrySchedule.every(.milliseconds(250), attempts: 40)

  /// The panel's doors on this Mac, reading the token's row through `client`.
  @MainActor
  package static func doors(
    client: @escaping @MainActor (Int64) async throws -> MCPClientRecord?
  ) -> MCPConnectGuideModel.Doors {
    MCPConnectGuideModel.Doors(
      client: client,
      home: URL(filePath: ApplicationSupport.realHomeDirectory, directoryHint: .isDirectory),
      exists: { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) },
      claudeDesktop: { claudeDesktopState() },
      followApplications: { changed in await followApplications(changed) },
      perform: { control in try await perform(control) })
  }

  @MainActor
  static func claudeDesktopState() -> ClaudeDesktopState {
    if !NSRunningApplication.runningApplications(withBundleIdentifier: claudeDesktopBundleID)
      .isEmpty
    {
      return .running
    }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: claudeDesktopBundleID)
      == nil ? .notInstalled : .notRunning
  }

  /// Calls `changed` on every launch and quit until canceled.
  @MainActor
  static func followApplications(_ changed: @escaping @MainActor () -> Void) async {
    let center = NSWorkspace.shared.notificationCenter
    let (launchesAndQuits, continuation) = AsyncStream<Void>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    let observers = [
      NSWorkspace.didLaunchApplicationNotification,
      NSWorkspace.didTerminateApplicationNotification,
    ].map { name in
      center.addObserver(forName: name, object: nil, queue: nil) { _ in continuation.yield() }
    }
    defer { observers.forEach(center.removeObserver) }
    // Ends when the caller's task is canceled, which is the panel going away.
    for await _ in launchesAndQuits { changed() }
  }

  @MainActor
  static func perform(_ control: MCPConnectStep.Control) async throws {
    switch control {
    case .allowClaudeDesktop:
      // A setting, written by the model; nothing to open.
      return
    case .openTerminal:
      try await open(bundleID: terminalBundleID, name: "Terminal")
    case .revealFile(let file):
      NSWorkspace.shared.activateFileViewerSelecting([file])
    case .openFolder(let folder):
      NSWorkspace.shared.open(folder)
    case .openClaudeDesktop:
      try await open(bundleID: claudeDesktopBundleID, name: "Claude Desktop")
    case .restartClaudeDesktop:
      try await restartClaudeDesktop()
    }
  }

  @MainActor
  private static func restartClaudeDesktop() async throws {
    let running = NSRunningApplication.runningApplications(
      withBundleIdentifier: claudeDesktopBundleID)
    for app in running { app.terminate() }
    let quit = try await poll(quitWait) { _ in
      running.allSatisfy(\.isTerminated) ? true : nil
    }
    guard quit != nil else { throw AppDidNotQuit(name: "Claude Desktop") }
    try await open(bundleID: claudeDesktopBundleID, name: "Claude Desktop")
  }

  @MainActor
  private static func open(bundleID: String, name: String) async throws {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
      throw AppNotInstalled(name: name)
    }
    _ = try await NSWorkspace.shared.openApplication(
      at: url, configuration: NSWorkspace.OpenConfiguration())
  }
}

/// An app a button opens is not on this Mac.
package struct AppNotInstalled: BBError {
  package let name: String
  package var code: String { "app.connect.not_installed" }
  package var domain: Subsystem { .app }
  package var title: String { "\(name) is not installed" }
  package var body: String { "\(name) is not installed on this Mac." }
}

/// An app asked to quit for a restart is still running.
package struct AppDidNotQuit: BBError {
  package let name: String
  package var code: String { "app.connect.did_not_quit" }
  package var domain: Subsystem { .app }
  package var title: String { "\(name) did not quit" }
  package var body: String {
    "\(name) did not quit, so it was not restarted. Quit it yourself, then open it again."
  }
}
