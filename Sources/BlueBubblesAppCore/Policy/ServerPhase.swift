//  ServerPhase
//  How far along the server is, and what a start is doing while it does it.
//
//  Out of `AppModel.swift` because neither is the model's state machine so much as a
//  vocabulary every placement reads: the status bar, the menu bar, Home and every stopped
//  notice say what the phase says. Their words live beside them here, and what a page shows
//  in place of its content is `ServerAvailability.swift`.

import Foundation

/// How far along the server is.
///
/// A real state machine rather than a Bool, because "starting" is a state the user sees:
/// building the context opens two databases and probes the schema, which is not instant on a
/// large chat.db, and a UI that shows "stopped" during it looks broken.
package enum ServerPhase: Hashable {
  case idle
  case starting
  /// Honoring the configured startup delay. Distinct from `.starting` so the UI can say
  /// WHY nothing is happening: a silent thirty-second pause reads as a hang.
  case waiting(Duration)
  case running
  case stopping
  case failed(String)
  /// An Electron installation was found that has not been adopted. The server is NOT built,
  /// deliberately; see `MigrationStep.isBlocking`.
  ///
  /// Carries no payload. `ServerPhase` is `Hashable` and `HomeView` keys its visit on
  /// `model.phase`; a plan value holding `@Sendable` closures would kill the synthesized
  /// conformance and take `phase != .idle` with it. The plan lives on `AppModel.migration`
  /// instead.
  case migrationRequired

  package var isRunning: Bool { self == .running }

  /// Whether `AppModel.start` may begin from here.
  ///
  /// `.migrationRequired` is in the set, and must be: it is the phase the wizard leaves
  /// behind, so without it the "I am done, start now" call returns silently and the user is
  /// left looking at a finished wizard and a stopped server.
  package var canStart: Bool {
    switch self {
    case .idle, .failed, .migrationRequired: true
    case .starting, .waiting, .running, .stopping: false
    }
  }

  /// Mid-transition: the Start/Stop button has nothing useful to do. `.waiting` counts:
  /// the server is on its way up, and offering Start again during the delay would look
  /// like the first press was ignored.
  package var isBusy: Bool {
    switch self {
    case .starting, .waiting, .stopping: true
    // NOT busy: there is something to do, and the button that does it must be pressable.
    case .idle, .running, .failed, .migrationRequired: false
    }
  }

  package var label: String {
    switch self {
    case .idle: "Stopped"
    case .starting: "Starting…"
    case .waiting(let delay):
      "Starting in \(delay.components.seconds)s…"
    case .running: "Running"
    case .stopping: "Stopping…"
    case .failed: "Failed"
    case .migrationRequired: "Setup required"
    }
  }
}

/// What `start()` is doing, while it is doing it.
///
/// `.starting` is one phase and, on a Mac with a large `chat.db` or a spinning disk, several
/// minutes of work: a schema probe, two databases, a migration check, the whole service
/// graph. A single "Starting…" for all of it is what a user reported as "no indication of
/// what was going on", and the natural conclusion from a spinner that does not move is that
/// the app has hung.
///
/// Separate from `ServerPhase` rather than a payload on `.starting`, on purpose: `HomeView`
/// and `RootView` both key a `.task` on the phase, and a phase that changed five times on
/// the way up would re-run those reads five times.
package enum StartupStage: Equatable {
  case checkingForAnotherCopy
  case openingStorage
  case checkingForAnExistingInstall
  case assembling
  /// Services are coming up, one at a time in dependency order, and this is the one the
  /// registry is on.
  ///
  /// A NAME rather than "3 of 12", and the difference is not cosmetic. A service that has
  /// not been reached yet and one that is deliberately switched off both report
  /// `.inactive`, and the only thing separating them is the sentence inside it, so a count
  /// of "how many are done" could only be arrived at by matching on that prose: the exact
  /// habit `ConnectionActivity` exists to avoid. What IS structural is which service the
  /// registry has in flight, and it is also the more useful answer: "Starting
  /// Private API…" says which step is slow, where a fraction only says that one is.
  case startingServices(name: String?)

  package var label: String {
    switch self {
    case .checkingForAnotherCopy: "Checking for another copy…"
    case .openingStorage: "Opening the database…"
    case .checkingForAnExistingInstall: "Looking for an existing installation…"
    // Named for what takes the time. This step opens `chat.db` and probes its schema, which
    // is the step that is slow on an old Mac with years of messages in it.
    case .assembling: "Reading the Messages database…"
    // The name goes after a colon rather than after "Starting": service names are nouns
    // chosen for the Integrations list, and one of them is "Start at Login", which made
    // "Starting Start at Login…".
    case .startingServices(let name):
      name.map { "Starting services: \($0)…" } ?? "Starting services…"
    }
  }

  /// The sentence under the label on Home: why THIS step can be slow.
  ///
  /// Per stage, because one sentence for all of them blamed "a Mac with a lot of messages"
  /// for steps that never open the Messages database, so someone watching "Start at Login"
  /// was left asking what messages had to do with it.
  package var detail: String {
    switch self {
    case .checkingForAnotherCopy, .openingStorage, .checkingForAnExistingInstall:
      "This takes longer the first time."
    case .assembling:
      "This takes longer on a Mac with years of messages, or on a hard disk."
    case .startingServices:
      "Services start one at a time, and the first start is the slowest."
    }
  }
}
