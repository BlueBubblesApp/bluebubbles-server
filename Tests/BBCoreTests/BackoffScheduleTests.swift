//  BackoffScheduleTests
//  `RetrySchedule.backoff`: the wait after each failure, growing and capped.
//
//  The case that is not obvious from the assertions: backoff arithmetic once read its bounds
//  through `Duration.components.seconds`, an INTEGER count, so a `.milliseconds(500)` base
//  truncated to a ZERO delay. A supervised service with a sub-second policy then retried in a
//  tight loop (the exact failure backoff exists to prevent) while its health reported fine and
//  it burned a core. Any change to this arithmetic has to keep the fractional cases, because a
//  `Duration` that reads correctly in whole seconds can still be zero.

import BBCore
import Foundation
import Testing

@Suite("Backoff schedule")
struct BackoffScheduleTests {

  @Test("Doubles after each failure, and is capped")
  func backoffGrowsAndCaps() {
    let schedule = RetrySchedule.backoff(from: .seconds(1), upTo: .seconds(8))
    #expect(schedule.delay(afterFailures: 1) == .seconds(1))
    #expect(schedule.delay(afterFailures: 2) == .seconds(2))
    #expect(schedule.delay(afterFailures: 3) == .seconds(4))
    #expect(schedule.delay(afterFailures: 4) == .seconds(8))
    #expect(schedule.delay(afterFailures: 8) == .seconds(8))
    // Far past the cap, where the growth overflows to infinity: still the cap.
    #expect(schedule.delay(afterFailures: 2_000) == .seconds(8))
  }

  @Test("With an attempt budget, the schedule is spent once the attempts are")
  func attemptBudget() {
    let schedule = RetrySchedule.backoff(from: .seconds(1), upTo: .seconds(8), attempts: 3)
    #expect(schedule.delay(afterFailures: 2) == .seconds(2))
    #expect(schedule.delay(afterFailures: 3) == nil)
  }

  @Test("A sub-second base delay is not truncated to zero")
  func subSecondBaseSurvives() {
    let schedule = RetrySchedule.backoff(from: .milliseconds(500), upTo: .seconds(60))
    #expect(schedule.delay(afterFailures: 1) == .milliseconds(500))
    #expect(schedule.delay(afterFailures: 2) == .seconds(1))
    #expect(schedule.delay(afterFailures: 3) == .seconds(2))
  }

  @Test("Fractional bounds keep their fractional part")
  func fractionalDelaysAreExact() {
    let schedule = RetrySchedule.backoff(from: .milliseconds(1500), upTo: .milliseconds(2500))
    #expect(schedule.delay(afterFailures: 1) == .milliseconds(1500))
    // Capped at the fractional maximum, not at a truncated 2 seconds.
    #expect(schedule.delay(afterFailures: 2) == .milliseconds(2500))
  }
}
