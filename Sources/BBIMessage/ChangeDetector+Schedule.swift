//  ChangeDetector+Schedule
//  The detector's decisions that are about TIME and nothing else: `Schedule` (which window a
//  tick reads, from where, and what is too old to be news), `WakeLedger` (whether a wake
//  ticks, and when the watcher has gone deaf) and the hold's time limit on `HeldArrivals`.
//
//  Values apart from the actor because each is a rule a test drives with a `ManualClock` and
//  no database: the 30-minute window, the 24-hour clamp, the five-minute wide pass,
//  `maximumHold` and the deaf-watcher count. Inside the actor they are reachable only through
//  a tick against a fixture or a stream against a real watcher, where a boundary is hard to
//  hit on both sides. Nothing here reads chat.db or sleeps; the actor reads `now` from its
//  `BBClock` and hands it in (`ChangeDetectorScheduleTests`).

import BBCore
import Foundation
import Logging

extension ChangeDetector {

  /// What one tick reads, decided before anything is read.
  struct Pass: Equatable {
    /// The seven-day pass rather than the 30-minute one.
    let isReconcile: Bool
    /// The `date` floor of the update query.
    let floor: Date
    /// The floor of the chat-read query. It never falls; see `ChatReadLedger`.
    let chatReadFloor: Date
    /// How far the cursor was moved forward by the clamp, or nil when it was not.
    let clampedBy: TimeInterval?

    var label: Logger.MetadataValue { .string(isReconcile ? "reconcile" : "fast") }
  }

  /// Where the next tick's window starts, and what SQLite has said was committed.
  ///
  /// One value because the window's start (the cursor) and the wide pass's due time (in
  /// `commits`) are both moved by a tick at the same `now`, and both are read by the next one.
  struct Schedule {
    let configuration: ChangeDetectorConfiguration
    /// The date the next fast pass looks back from: the last tick, less `overlap`.
    private(set) var cursor: Date
    /// What SQLite said had been committed, and when the wide pass last ran.
    var commits = CommitLedger()

    init(configuration: ChangeDetectorConfiguration, startingFrom cursor: Date) {
      self.configuration = configuration
      self.cursor = cursor
    }

    /// Chooses the window: wide or fast, and from where.
    func plan(now: Date, token: Int?, chatReads: ChatReadLedger) -> Pass {
      // Wide pass when the interval has elapsed AND something was committed since the last
      // one. A receipt or edit on an old message is a commit like any other, so an unchanged
      // token means the seven-day window would find exactly what it found last time.
      let isReconcile = commits.isReconcileDue(
        now: now, token: token, interval: configuration.reconcileInterval)
      let lookback = isReconcile ? configuration.reconcileLookback : configuration.fastLookback

      // Clamped BEFORE the lookback is applied. A cursor from a week ago plus a 7-day
      // reconcile lookback would query two weeks of history and emit it all as changes.
      let clampedCursor = max(cursor, now.addingTimeInterval(-configuration.maximumCatchUp.seconds))
      return Pass(
        isReconcile: isReconcile, floor: clampedCursor.addingTimeInterval(-lookback.seconds),
        chatReadFloor: chatReads.floor(
          proposing: clampedCursor.addingTimeInterval(-configuration.fastLookback.seconds)),
        clampedBy: clampedCursor > cursor ? clampedCursor.timeIntervalSince(cursor) : nil)
    }

    /// The oldest send date a new row may carry and still be announced.
    ///
    /// `maximumCatchUp`, not the fast window: the ROWID mark is what stops a re-announce, so
    /// the date bound only has to stop a restore of years of history becoming years of
    /// notifications. See `ChangeDetector.classify`.
    func newFloor(now: Date) -> Date {
      now.addingTimeInterval(-configuration.maximumCatchUp.seconds)
    }

    /// Moves the window's start once a tick has read it.
    mutating func finish(at now: Date) {
      cursor = now.addingTimeInterval(-configuration.overlap.seconds)
    }

    /// Whether the backup pass owes a wide pass for a commit an earlier tick read past. See
    /// `CommitLedger.isReconcileOwed(now:interval:)`.
    func isReconcileOwed(now: Date) -> Bool {
      commits.isReconcileOwed(now: now, interval: configuration.reconcileInterval)
    }
  }

  /// What woke the stream loop. Set by the file watcher and the re-check, taken by the loop.
  ///
  /// Distinguishes a wake the watcher raised (query unconditionally) from a backup wake (ask
  /// SQLite first), and survives the two being coalesced into one.
  struct WakeFlags: Sendable, Equatable {
    /// The file watcher raised this wake: query unconditionally.
    var fromFile = false
    /// This wake is the one re-check after a file wake that found no commit. It asks
    /// SQLite first like a backup wake, but a commit it finds is not evidence of a deaf
    /// watcher: it is the race the re-check exists for.
    var recheck = false
  }

  /// Whether a wake ticks, and how many backup passes in a row found a commit no file event
  /// announced.
  ///
  /// One per stream: a new stream has a new watcher, and an old count would hold it to the
  /// last one's misses.
  struct WakeLedger {
    /// Consecutive backup passes that found a commit the watcher never announced.
    private(set) var unannouncedCommits = 0

    enum Verdict: Equatable {
      /// Nothing was committed and no wide pass is owed: no query runs.
      case skip
      /// Tick, and the watcher has nothing to answer for.
      case tick
      /// Tick for a commit no file event announced, the `count`th in a row. At
      /// `ChangeDetector.deafWatcherThreshold` the watcher is due to be re-armed.
      case tickForUnannouncedCommit(count: Int, rearmsWatcher: Bool)
    }

    /// A file event arrived, so the watcher is not deaf.
    mutating func noteFileWake() { unannouncedCommits = 0 }

    /// A backup or re-check wake, given what SQLite answered.
    ///
    /// Only a NEW commit says anything about the watcher. A tick for an owed wide pass reads
    /// a commit the watcher already announced, and a commit the re-check finds is the race
    /// it exists for.
    mutating func backupWake(committed: Bool, reconcileOwed: Bool, isRecheck: Bool) -> Verdict {
      guard committed || reconcileOwed else { return .skip }
      guard committed, !isRecheck else { return .tick }
      unannouncedCommits += 1
      return .tickForUnannouncedCommit(
        count: unannouncedCommits,
        rearmsWatcher: unannouncedCommits >= ChangeDetector.deafWatcherThreshold)
    }

    /// The watcher was torn down and armed again, so its count starts over. Not called when
    /// there was nothing to re-arm, so the count keeps asking.
    mutating func noteWatcherReset() { unannouncedCommits = 0 }

    /// Whether a tick owes the one re-check after it.
    ///
    /// kqueue reports the WAL write before SQLite publishes the commit to readers, so a file
    /// wake can arrive a moment early and the query sees nothing. One re-check after the floor
    /// catches that, instead of leaving it to the backup pass thirty seconds later. Bounded: a
    /// re-check is not a file wake, so one that finds nothing does not schedule another.
    static func owesRecheck(after wake: WakeFlags, tickSawCommit: Bool) -> Bool {
      wake.fromFile && !tickSawCommit
    }
  }
}

extension ChangeDetector.HeldArrivals {

  /// What became of a row offered to the hold.
  enum Verdict: Equatable {
    /// Held, for this long so far.
    case waiting(TimeInterval)
    /// Held for `maximumHold` or longer, and released: given up on.
    case givenUp
  }

  /// Holds a row, or gives up on it once it has waited `limit` since it was FIRST held.
  ///
  /// The hold's one time limit, so nothing waits for ever whatever it is waiting on. A row
  /// keeps the time it was first held across every retry, which is why it is released only
  /// here or when its event is on its way: holding it afresh after each failed read would
  /// restart the clock.
  mutating func hold(_ rowID: Int64, at now: Date, giveUpAfter limit: Duration) -> Verdict {
    let waited = hold(rowID, at: now)
    guard waited >= limit.seconds else { return .waiting(waited) }
    release(rowID, at: now)
    return .givenUp
  }
}
