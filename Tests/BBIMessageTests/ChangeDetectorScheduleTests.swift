//  ChangeDetectorScheduleTests
//  The detector's time rules, driven by a `ManualClock` with no database and no stream.
//
//  Each of these is a rule `ChangeDetectorTests` reaches only through a tick against a
//  fixture or a stream against a real watcher: the 30-minute window, the 24-hour clamp, the
//  five-minute wide pass, `maximumHold`, and the three backup passes that call a watcher deaf.
//  Here the rule is the whole test, so a boundary is asserted on both sides of it. The last
//  suite holds the wiring: that the detector reads `now` from the clock it was given.

import BBCore
import Foundation
import Testing

@testable import BBIMessage

@Suite("Change detector schedule")
struct ChangeDetectorScheduleTests {

  private typealias Schedule = ChangeDetector.Schedule
  private let configuration = ChangeDetectorConfiguration()

  private func minutes(_ value: Double) -> TimeInterval { value * 60 }

  @Test("The fast window looks back 30 minutes from the cursor, which trails the last tick")
  func fastWindow() {
    let clock = ManualClock()
    var schedule = Schedule(configuration: configuration, startingFrom: clock.now)
    // The first pass is wide: no wide pass has run yet.
    schedule.commits.markReconciled(at: clock.now, token: 1)

    clock.advance(by: 2)
    let pass = schedule.plan(now: clock.now, token: 1, chatReads: .init())
    #expect(!pass.isReconcile)
    #expect(pass.floor == clock.now.addingTimeInterval(-2 - minutes(30)))
    #expect(pass.clampedBy == nil)

    // The cursor moves to the tick less the 30-second overlap.
    schedule.finish(at: clock.now)
    #expect(schedule.cursor == clock.now.addingTimeInterval(-30))
    clock.advance(by: 5)
    let next = schedule.plan(now: clock.now, token: 1, chatReads: .init())
    #expect(next.floor == clock.now.addingTimeInterval(-5 - 30 - minutes(30)))
  }

  @Test("The wide pass is due five minutes after the last, and only for a commit since")
  func widePass() {
    let clock = ManualClock()
    var schedule = Schedule(configuration: configuration, startingFrom: clock.now)
    #expect(schedule.plan(now: clock.now, token: 1, chatReads: .init()).isReconcile)
    schedule.commits.markReconciled(at: clock.now, token: 1)
    schedule.finish(at: clock.now)

    clock.advance(by: minutes(5) - 1)
    #expect(!schedule.plan(now: clock.now, token: 2, chatReads: .init()).isReconcile)
    clock.advance(by: 1)
    let wide = schedule.plan(now: clock.now, token: 2, chatReads: .init())
    #expect(wide.isReconcile)
    #expect(wide.floor == schedule.cursor.addingTimeInterval(-7 * 86_400))
    // No commit since the last wide pass: nothing for one to find.
    #expect(!schedule.plan(now: clock.now, token: 1, chatReads: .init()).isReconcile)
  }

  @Test("A wide pass is owed for a commit a fast tick read past, once the interval is up")
  func owedWidePass() {
    let clock = ManualClock()
    var schedule = Schedule(configuration: configuration, startingFrom: clock.now)
    schedule.commits.begin(with: 1)
    schedule.commits.markReconciled(at: clock.now, token: 1)
    // A fast tick reads a later commit.
    clock.advance(by: 10)
    schedule.commits.begin(with: 2)

    clock.advance(by: minutes(5) - 11)
    #expect(!schedule.isReconcileOwed(now: clock.now))
    clock.advance(by: 1)
    #expect(schedule.isReconcileOwed(now: clock.now))
    schedule.commits.markReconciled(at: clock.now, token: 2)
    clock.advance(by: minutes(60))
    #expect(!schedule.isReconcileOwed(now: clock.now), "a quiet Mac never owes another")
  }

  @Test("A cursor more than 24 hours old is clamped before the lookback is applied")
  func clamp() {
    let clock = ManualClock()
    var schedule = Schedule(configuration: configuration, startingFrom: clock.now)
    schedule.commits.markReconciled(at: clock.now, token: 1)

    // Exactly 24 hours is not clamped.
    clock.advance(by: 86_400)
    #expect(schedule.plan(now: clock.now, token: 1, chatReads: .init()).clampedBy == nil)

    // A Mac asleep for a week.
    clock.advance(by: 6 * 86_400)
    let pass = schedule.plan(now: clock.now, token: 1, chatReads: .init())
    #expect(pass.clampedBy == TimeInterval(6 * 86_400))
    #expect(pass.floor == clock.now.addingTimeInterval(-86_400 - minutes(30)))
    #expect(pass.chatReadFloor == pass.floor)
    #expect(schedule.newFloor(now: clock.now) == clock.now.addingTimeInterval(-86_400))
  }

  @Test("The wide pass after a week asleep reads seven days behind the clamped cursor")
  func clampedWidePass() {
    let clock = ManualClock()
    let schedule = Schedule(configuration: configuration, startingFrom: clock.now)
    clock.advance(by: 7 * 86_400)
    let pass = schedule.plan(now: clock.now, token: nil, chatReads: .init())
    #expect(pass.isReconcile)
    #expect(pass.floor == clock.now.addingTimeInterval(-86_400 - 7 * 86_400))
  }
}

@Suite("Change detector hold limit")
struct HeldArrivalLimitTests {

  private let limit = Duration.seconds(300)

  @Test("A held row is given up on at maximumHold, measured from when it was first held")
  func maximumHold() {
    let clock = ManualClock()
    var held = ChangeDetector.HeldArrivals()
    #expect(held.hold(7, at: clock.now, giveUpAfter: limit) == .waiting(0))

    clock.advance(by: 299)
    // A retry does not restart the clock.
    #expect(held.hold(7, at: clock.now, giveUpAfter: limit) == .waiting(299))
    #expect(held.contains(7))

    clock.advance(by: 1)
    #expect(held.hold(7, at: clock.now, giveUpAfter: limit) == .givenUp)
    #expect(!held.contains(7), "given up on is released")
  }

  @Test("Each row's limit is its own")
  func independentRows() {
    let clock = ManualClock()
    var held = ChangeDetector.HeldArrivals()
    _ = held.hold(1, at: clock.now, giveUpAfter: limit)
    clock.advance(by: 200)
    _ = held.hold(2, at: clock.now, giveUpAfter: limit)
    clock.advance(by: 100)
    #expect(held.hold(1, at: clock.now, giveUpAfter: limit) == .givenUp)
    #expect(held.hold(2, at: clock.now, giveUpAfter: limit) == .waiting(100))
    #expect(held.rowIDs == [2])
  }
}

@Suite("Change detector wakes")
struct WakeLedgerTests {

  private typealias Ledger = ChangeDetector.WakeLedger
  private let threshold = ChangeDetector.deafWatcherThreshold

  @Test("A backup wake with no commit and nothing owed runs no query")
  func quietBackupSkips() {
    var ledger = Ledger()
    #expect(ledger.backupWake(committed: false, reconcileOwed: false, isRecheck: false) == .skip)
    #expect(ledger.backupWake(committed: false, reconcileOwed: true, isRecheck: false) == .tick)
    #expect(ledger.unannouncedCommits == 0, "an owed wide pass says nothing about the watcher")
  }

  @Test("Three unannounced commits in a row call the watcher deaf")
  func deafWatcher() {
    var ledger = Ledger()
    for count in 1..<threshold {
      #expect(
        ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: false)
          == .tickForUnannouncedCommit(count: count, rearmsWatcher: false))
    }
    #expect(
      ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: false)
        == .tickForUnannouncedCommit(count: threshold, rearmsWatcher: true))
    // Nothing was re-armed (no watcher), so the next one asks again.
    #expect(
      ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: false)
        == .tickForUnannouncedCommit(count: threshold + 1, rearmsWatcher: true))
    ledger.noteWatcherReset()
    #expect(ledger.unannouncedCommits == 0)
  }

  @Test("A file wake clears the count, and a re-check's commit does not add to it")
  func fileWakeAndRecheck() {
    var ledger = Ledger()
    _ = ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: false)
    _ = ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: false)
    ledger.noteFileWake()
    #expect(ledger.unannouncedCommits == 0)
    #expect(ledger.backupWake(committed: true, reconcileOwed: false, isRecheck: true) == .tick)
    #expect(ledger.unannouncedCommits == 0)
  }

  @Test("Only a file wake whose tick saw no commit owes a re-check")
  func recheck() {
    let file = ChangeDetector.WakeFlags(fromFile: true)
    let recheck = ChangeDetector.WakeFlags(recheck: true)
    #expect(Ledger.owesRecheck(after: file, tickSawCommit: false))
    #expect(!Ledger.owesRecheck(after: file, tickSawCommit: true))
    #expect(!Ledger.owesRecheck(after: recheck, tickSawCommit: false), "bounded: one re-check")
    #expect(!Ledger.owesRecheck(after: .init(), tickSawCommit: false))
  }
}

@Suite("Change detector clock", .serialized)
struct ChangeDetectorClockTests {

  /// Well after the fixture's seeded messages, so the database is quiet.
  private static let start = Date(timeIntervalSince1970: 1_700_010_000)

  @Test("The detector reads now from its wall clock: the start, the wide pass and the owed pass")
  func readsTheInjectedClock() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let clock = ManualClock(Self.start)
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, wallClock: clock)

    _ = try await detector.tick()
    #expect(await detector.reconcileCount == 1, "the first tick seeds with a wide pass")

    let old = Self.start.addingTimeInterval(-7200)
    try await fixture.insertMessage(guid: "CLOCK-OLD", at: old)
    clock.advance(by: 10)
    _ = try await detector.tick()
    try await fixture.markRead(guid: "CLOCK-OLD", at: clock.now)
    clock.advance(by: 10)
    #expect(try await detector.tick().messages.isEmpty, "a fast tick cannot see the receipt")
    #expect(await detector.reconcileCount == 1)

    clock.advance(by: 279)
    #expect(await detector.isReconcileOwed() == false)
    clock.advance(by: 1)
    #expect(await detector.isReconcileOwed())
    let changes = try await detector.tick().messages
    #expect(await detector.reconcileCount == 2)
    #expect(changes.contains { $0.message.guid == "CLOCK-OLD" && $0.changedFields == [.read] })
  }

  @Test("A message sent 25 hours before the clock is history; one sent 23 hours before is news")
  func catchUpBoundFollowsTheClock() async throws {
    let fixture = try await ChatDatabaseFixture()
    defer { fixture.tearDown() }
    let clock = ManualClock(Self.start)
    let detector = ChangeDetector(feed: fixture.repository.changeFeed, wallClock: clock)
    _ = try await detector.tick()

    try await fixture.insertMessage(guid: "CLOCK-25H", at: clock.now.addingTimeInterval(-90_000))
    try await fixture.insertMessage(guid: "CLOCK-23H", at: clock.now.addingTimeInterval(-82_800))
    clock.advance(by: 1)
    let changes = try await detector.tick().messages
    #expect(changes.map(\.message.guid) == ["CLOCK-23H"])
  }
}
