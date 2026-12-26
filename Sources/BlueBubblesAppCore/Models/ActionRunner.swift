//  ActionRunner
//  "A button is working, and here is what it did", once.
//
//  A one-off action (install a Shortcut, clear FaceTime links, import a certificate, save a
//  webhook) needs three things beside the call itself: a flag that disables the button while
//  it runs, a sentence saying what happened, and the person named as the one who did it, so
//  the audit log does not record the change as nobody's. Written per view, each copy had to
//  remember all three, and the one most often forgotten is the attribution, because
//  forgetting it changes nothing anybody can see.
//
//  So this is `ScreenModel.perform` without the re-read: the body runs inside `asOperator`
//  by construction, the flag is up for exactly as long as a body is running, and what the
//  body answers is the outcome. `OperatorAttributionPolicyTests` accepts a write inside
//  `runner.perform` (or `…Runner.perform`) for that reason, and reads this definition to
//  check it still opens `asOperator`.
//
//  NOT a reader. A page whose content is a server read composes a `ScreenModel`, whose
//  `perform` re-reads after the action; this is for an action with no page state to change.
//  It lives wherever the action's state should live: `@State` on a view for an action whose
//  answer is only worth showing while the view is up, a property of a page model otherwise.

import BBCore
import Observation

@MainActor
@Observable
package final class ActionRunner {

  /// How many bodies are running. A count rather than a flag, so two overlapping actions
  /// (a switch flipped while a removal is in flight) do not clear each other's: the first to
  /// finish would otherwise re-enable buttons beside one still running.
  private var running = 0

  /// True while any action started here is running. Every button the action belongs to
  /// disables on it: a second click on a two-step action would run both steps again.
  package var isRunning: Bool { running > 0 }

  /// What the last action said, if it said anything. Cleared when the next one starts, so a
  /// failure from an earlier attempt is never drawn beside the attempt that replaced it.
  package private(set) var outcome: ActionOutcome?

  /// The outcome's sentence when it is a failure, for a host that draws only failures (a
  /// sheet's error line).
  package var failure: String? {
    guard let outcome, outcome.isFailure else { return nil }
    return outcome.text
  }

  package init() {}

  /// Runs `body` as the operator, and records what it answers.
  ///
  /// - Parameters:
  ///   - failure: What a thrown error becomes. The error's own sentence by default; an
  ///     action whose likely cause the error does not name says it here instead.
  ///   - body: The action. Returns the outcome to show, or nil for an action whose success
  ///     needs no words (the page itself shows the change).
  package func perform(
    failure: @MainActor (any Error) -> ActionOutcome? = ActionRunner.inItsOwnWords,
    _ body: @MainActor () async throws -> ActionOutcome?
  ) async {
    outcome = nil
    running += 1
    defer { running -= 1 }
    do {
      // Recorded as the person's, whatever the body changes; see `asOperator`.
      outcome = try await asOperator { try await body() }
    } catch is CancellationError {
      // Nobody is waiting for an answer from an action that was called off.
      outcome = nil
    } catch {
      outcome = failure(error)
    }
  }

  /// The default failure: the error's own sentence, which is more use than any generic one.
  package static func inItsOwnWords(_ error: any Error) -> ActionOutcome? {
    .failed(DiagnosticText.sentence(for: error))
  }

  /// Says something without running anything: a refusal decided before the action could
  /// start (no server, a field that is empty), drawn where the action's own outcome is.
  package func report(_ outcome: ActionOutcome?) {
    self.outcome = outcome
  }
}
