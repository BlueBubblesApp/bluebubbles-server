//  ServerAvailability
//  What a page says where its content would be, while there is no running server to read
//  it from.
//
//  Two different things can be true while the server is not running, and a page can show
//  both at once. The settings door (`model.settings`) is attached BEFORE the start delay, so
//  the settings screen opens while the server waits to start, and a tab can draw live setting
//  rows; the sections under them that need the running server (access control, the archive)
//  cannot. The sentence under those rows is the one decided here, from the phase, so it
//  says the server is on its way up during a start rather than "not running" under rows
//  that plainly work.
//
//  Not a View, so the sentences can be asserted; touching a SwiftUI `View` type from a test
//  process traps.

import Foundation

extension ServerPhase {

  /// Whether the server is on its way up, so a page should say "starting" rather than
  /// offer a Start button that would do nothing.
  package var isComingUp: Bool {
    switch self {
    case .starting, .waiting: true
    case .idle, .running, .stopping, .failed, .migrationRequired: false
    }
  }

  /// The headline a page shows in place of content that needs the running server.
  package var unavailableHeadline: String {
    switch self {
    case .starting, .waiting: "Server starting"
    case .stopping: "Server stopping"
    case .idle, .running, .failed, .migrationRequired: "Server not running"
    }
  }

  /// The sentence under it, ending in what the page is for: "view contacts".
  package func unavailableExplanation(purpose: String) -> String {
    switch self {
    case .starting, .waiting: "This fills in once the server is up, to \(purpose)."
    case .stopping: "Start the server again to \(purpose)."
    case .idle, .running, .failed, .migrationRequired: "Start the server to \(purpose)."
    }
  }

  /// What a section says in its body, where the explanation is its subtitle.
  package var unavailableDetail: String {
    switch self {
    case .starting, .waiting: "The server is starting, so there is nothing to show yet."
    case .stopping: "The server is stopping."
    case .idle, .running, .failed, .migrationRequired:
      "The server is not running, so there is nothing to show yet."
    }
  }
}

// MARK: - The Start button

/// What the one button beside the server's state does, decided from the phase.
///
/// Three buttons offer it (the sidebar's status strip, the menu-bar menu and
/// `ServerStoppedNotice`), and while each decided for itself they disagreed: in
/// `.migrationRequired` two of them said "Set Up…" or "Finish Setup…" and opened the
/// migration sheet, and the notice said "Start Server" and opened it too. Starting is exactly
/// what that phase has refused, so a button that promises it and does something else reads as
/// broken. One decision, with a title per placement because the three have different room
/// and different neighbors. `AppModel.performPrimaryAction` is what pressing it does.
package enum ServerPrimaryAction: Equatable {
  /// Begin a start attempt (`AppModel.beginStart`).
  case start
  /// Stop the running server.
  case stop
  /// Re-open the migration sheet: an Electron install is waiting to be adopted, and the
  /// server will not start until it is.
  case finishSetup

  /// Where the button is drawn.
  package enum Placement: CaseIterable {
    /// The sidebar's status strip: small, beside the status dot, so a verb alone.
    case sidebar
    /// The menu-bar menu, read without the window, so it names the server.
    case menuBar
    /// `ServerStoppedNotice`, standing in for content that needs the server.
    case notice
  }

  /// Whether the button is the loudest thing beside it.
  ///
  /// A button that brings the server up, or finishes the setup it is waiting on, is what a
  /// person looking at a stopped server came for. Stop is the opposite: it is there all the
  /// time the server is healthy, it is the one press that takes every client offline, and
  /// drawn prominent it was the most emphasized control in the window for as long as nothing
  /// was wrong. So it is offered, quietly.
  package var isProminent: Bool {
    switch self {
    case .start, .finishSetup: true
    case .stop: false
    }
  }

  package func title(in placement: Placement) -> String {
    switch (self, placement) {
    case (.start, .sidebar): "Start"
    case (.start, .menuBar), (.start, .notice): "Start Server"
    case (.stop, .sidebar): "Stop"
    case (.stop, .menuBar), (.stop, .notice): "Stop Server"
    case (.finishSetup, .sidebar): "Set Up…"
    case (.finishSetup, .menuBar), (.finishSetup, .notice): "Finish Setup…"
    }
  }
}

extension ServerPhase {

  /// What the Start button does from here. Mid-transition it is still `.start` or `.stop`,
  /// drawn disabled (`isBusy`): the button keeps its place rather than vanishing under the
  /// pointer for the length of a start.
  package var primaryAction: ServerPrimaryAction {
    switch self {
    case .migrationRequired: .finishSetup
    case .running: .stop
    case .idle, .starting, .waiting, .stopping, .failed: .start
    }
  }
}
