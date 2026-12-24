//  ActionRunnerTests
//  "A button is working, and here is what it did", asserted once for every screen that runs
//  an action, rather than each writing it by hand.
//
//  The three promises: the body runs as the operator (the one a hand-written copy forgets
//  without anything visible going wrong), the busy flag is up for exactly as long as a body
//  runs, overlapping bodies included, and what the body answers, or what it threw, is the
//  outcome.

import BBCore
import BBTestSupport
import BlueBubblesAppCore
import Testing

@Suite("Action runner")
@MainActor
struct ActionRunnerTests {

  private struct Refusal: BBError {
    var code: String { "test.refusal" }
    var domain: Subsystem { Subsystem(rawValue: "Test") }
    var title: String { "Refused" }
    var body: String { "The server said no." }
  }

  @Test("The body runs as the operator, and what it answers is the outcome")
  func runsAsTheOperator() async {
    let runner = ActionRunner()
    var actor: AuditActor?
    await runner.perform {
      actor = AuditContext.current?.actor
      return .done("Cleared 2 links.")
    }
    #expect(actor == .operator)
    #expect(runner.outcome == .done("Cleared 2 links."))
    #expect(runner.failure == nil)
    #expect(!runner.isRunning)
  }

  @Test("A throw is the error's own sentence, or the failure the caller names")
  func failures() async {
    let runner = ActionRunner()
    await runner.perform { throw Refusal() }
    #expect(runner.outcome == .failed("The server said no."))
    #expect(runner.failure == "The server said no.")

    let likelyCause: @MainActor (any Error) -> ActionOutcome? = { _ in
      .failed("Check Contacts permission.")
    }
    await runner.perform(failure: likelyCause) { throw Refusal() }
    #expect(runner.failure == "Check Contacts permission.")
  }

  @Test("The next action clears what the last one said")
  func outcomeClearsOnTheNextRun() async {
    let runner = ActionRunner()
    await runner.perform { throw Refusal() }
    #expect(runner.outcome != nil)
    await runner.perform { nil }
    #expect(runner.outcome == nil)
  }

  /// The flag is a count: the first of two overlapping actions to finish must not re-enable
  /// the buttons beside the one still running.
  @Test("Overlapping actions keep the flag up until the last one ends")
  func overlappingActions() async throws {
    let runner = ActionRunner()
    let (first, release) = AsyncStream<Void>.makeStream()
    let long = Task { @MainActor in
      await runner.perform {
        for await _ in first { break }
        return nil
      }
    }
    try await waitUntil("the long action to start") { runner.isRunning }
    await runner.perform { nil }
    #expect(runner.isRunning, "the short action ended while the long one runs")
    release.yield()
    await long.value
    #expect(!runner.isRunning)
  }

  @Test("A refusal decided before anything runs is said where the outcome is")
  func report() {
    let runner = ActionRunner()
    runner.report(.failed(ServerNotRunning().body))
    #expect(runner.failure == ServerNotRunning().body)
  }
}
