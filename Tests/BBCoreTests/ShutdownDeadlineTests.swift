//  ShutdownDeadlineTests
//  A shutdown that hangs is abandoned at its deadline, and an operator who insists is heard.
//
//  The CLI waited for its stop with no deadline at all, and ignored every signal after the
//  first, so a stop wedged behind an endpoint that never answered ended only with `kill -9`.
//  What is pinned here is the shared door both binaries stop through, and the rule that tells
//  a supervisor's SIGINT-then-SIGTERM pair from an operator pressing Ctrl-C again.

import Foundation
import Testing

@testable import BBCore

@Suite("Shutdown deadline")
struct ShutdownDeadlineTests {

  @Test("A stop that finishes in time is reported as finished")
  func finishes() async {
    #expect(await abandoning(after: .seconds(30)) {} == .finished)
  }

  /// The operation ignores cancellation on purpose: that is what `withTimeout` waits out in
  /// full, and what this must not.
  @Test("A stop that never returns is abandoned at the deadline, not awaited")
  func deadlinePasses() async {
    let gate = OnceContinuation<Void>()
    let outcome = await abandoning(after: .milliseconds(100)) {
      // `value()` throws only an error it was resumed with, and the gate is only opened.
      try? await gate.value()
    }
    #expect(outcome == .deadlinePassed)
    gate.resume(returning: ())
  }

  @Test("An interrupt ends the wait at once, whatever the deadline")
  func interrupted() async {
    let gate = OnceContinuation<Void>()
    let outcome = await abandoning(
      after: .seconds(600),
      interruptible: { interrupt in interrupt() },
      operation: {
        // `value()` throws only an error it was resumed with, and the gate is only opened.
        try? await gate.value()
      }
    )
    #expect(outcome == .interrupted)
    gate.resume(returning: ())
  }

  @Test("The first signal is the request to stop")
  func firstSignal() async {
    let requests = StopRequests(gap: .seconds(1))
    requests.receive(SIGINT, at: .now)
    #expect(await requests.first() == SIGINT)
  }

  /// A terminal's SIGINT and a supervisor's SIGTERM arrive together and are one request; a
  /// second signal a moment later is somebody insisting.
  @Test("A second signal inside the gap is the same request; one after it insists")
  func insistence() {
    let requests = StopRequests(gap: .seconds(1))
    let insisted = Locked(0)
    requests.onInsistence { insisted.withLock { $0 += 1 } }

    let start = ContinuousClock.now
    requests.receive(SIGINT, at: start)
    requests.receive(SIGTERM, at: start.advanced(by: .milliseconds(200)))
    #expect(insisted.value == 0)

    requests.receive(SIGINT, at: start.advanced(by: .seconds(2)))
    #expect(insisted.value == 1)
    // Once is enough, and a late registration is told at once.
    requests.receive(SIGINT, at: start.advanced(by: .seconds(3)))
    requests.onInsistence { insisted.withLock { $0 += 1 } }
    #expect(insisted.value == 2)
  }
}
