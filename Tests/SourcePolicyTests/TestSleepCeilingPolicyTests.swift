//  TestSleepCeilingPolicyTests
//  The fixed sleeps left in the tests can only become fewer.
//
//  A test that sleeps for a guessed interval and then asserts is a race the machine usually
//  wins. The positive kind ("it happened") flakes on a loaded machine; the negative kind
//  ("nothing happened") is worse, because it passes on a slow machine without proving
//  anything: the work it says did not happen may simply not have happened YET. The tests
//  wait for a condition instead (`waitUntil`, `waitFor`), for a quiescence point the code
//  offers (`ServiceRegistry.settled`, `AuditRecorder.drain`), or on a `TestClock` where the
//  code under test sleeps.
//
//  Not every sleep is a guess. A fake standing in for a slow operation sleeps because slowness
//  is what it models, and a timeout's own test has to give it something to time out. So this
//  is a ceiling rather than a ban: the count of `Task.sleep(`, `Thread.sleep(` and `usleep(`
//  in test code may not rise, and when it falls the ceiling has to come down with it, so a
//  sleep removed cannot be quietly spent again elsewhere.

import BBTestCore
import Foundation
import Testing

@Suite("Test sleeps")
struct TestSleepCeilingPolicyTests {

  static let noNewSleeps = PolicyRule(
    rule: "A test waits for a condition, a quiescence point or a test clock, never for a "
      + "guessed interval; the fixed sleeps left under Tests/ may only become fewer.",
    fix: "Replace the sleep with `waitUntil`/`waitFor`, an awaitable point such as "
      + "`ServiceRegistry.settled()`, or a `TestClock` the code under test sleeps on.",
    home: #"docs/TESTING.md, "Waiting for asynchronous work""#)

  /// What counts as a fixed sleep: the task's, and the two that block the thread as well,
  /// which a test reaching for a shorter-looking spelling would otherwise get past the count.
  static let blockingOrSleeping = ["Task.sleep(", "Thread.sleep(", "usleep("]

  /// The number of fixed sleeps in test code. Lower it when you remove one; never raise it.
  static let ceiling = 79

  @Test("The fixed sleeps in the tests only become fewer")
  func sleepsOnlyShrink() throws {
    let files = try SourceScanner.swiftFiles(under: "Tests", minimum: 100)
      .filter { $0.path != "Tests/SourcePolicyTests/TestSleepCeilingPolicyTests.swift" }
    // `unquoted`, so a sleep named inside a string (a policy's own pattern) is not one.
    let sleeps = SourceScanner.offenses(in: files) { _, line in
      Self.blockingOrSleeping.contains(where: line.unquoted.contains)
    }
    #expect(sleeps.count <= Self.ceiling, Self.noNewSleeps.comment(sleeps))
    #expect(
      sleeps.count >= Self.ceiling,
      "\(sleeps.count) fixed sleeps left, under the ceiling of \(Self.ceiling): lower it.")
  }
}
