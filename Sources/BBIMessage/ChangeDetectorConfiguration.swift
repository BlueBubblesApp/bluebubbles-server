//  ChangeDetectorConfiguration
//  How often the change detector looks, how far back, and how much it will announce at once.
//
//  Each default is a rule with a failure behind it, stated on the member. The decisions made
//  from them are `ChangeDetector+Schedule.swift`.

import Foundation

package struct ChangeDetectorConfiguration: Sendable {
  /// Floor between two ticks, and the debounce on file events. Fixed at 500ms rather than
  /// a setting: below that a busy conversation produces more queries than messages, and
  /// above it the floor is latency added to every message during a burst.
  package var pollInterval: Duration
  /// How often the backup pass asks SQLite whether anything was committed. It is a
  /// shared-memory read, not a query, so the cost of the interval is latency in the one
  /// case the file watcher missed something, not CPU.
  package var backupInterval: Duration
  /// The fast window, on every tick.
  package var fastLookback: Duration
  /// The wide window, periodically.
  package var reconcileLookback: Duration
  package var reconcileInterval: Duration
  /// Overlap added to the cursor so a message landing between two ticks is not skipped.
  package var overlap: Duration
  /// A cursor older than this is clamped. Without it, waking a sleeping Mac replays
  /// everything since it slept as brand-new messages.
  package var maximumCatchUp: Duration
  /// How many unseen arrivals in ONE tick still count as news rather than as a sync.
  ///
  /// The discriminator the date window could not be. An outage backlog and an iCloud
  /// backfill are indistinguishable by age — a message sent two hours ago and delivered
  /// now looks identical either way — but they differ by an order of magnitude in VOLUME,
  /// and volume is also what the rule is really protecting against: not old notifications,
  /// but a thousand of them at once.
  ///
  /// Above this, the whole batch is cached silently and logged. A cliff rather than a
  /// truncation, deliberately: announcing the first 100 of 5,000 would be a notification
  /// flood AND a silent loss of the other 4,900, which is worse than either alone.
  package var maximumAnnouncedPerTick: Int
  /// How long a new message may stay held before it is given up on, whatever it is waiting on:
  /// its `chat_message_join` row, or a read that keeps failing.
  ///
  /// Far above the gap, which measures in milliseconds. A row with no chat at all is real: a
  /// live `chat.db` holds them, so this has to end. Waiting costs one indexed read on the
  /// ticks that run anyway, and giving up too soon loses a notification, so this errs long.
  package var maximumHold: Duration

  package init(
    pollInterval: Duration = .milliseconds(500),
    backupInterval: Duration = .seconds(30),
    fastLookback: Duration = .seconds(1800),
    reconcileLookback: Duration = .seconds(604_800),
    reconcileInterval: Duration = .seconds(300),
    overlap: Duration = .seconds(30),
    maximumCatchUp: Duration = .seconds(86_400),
    maximumAnnouncedPerTick: Int = 100,
    maximumHold: Duration = .seconds(300)
  ) {
    self.maximumHold = maximumHold
    self.pollInterval = max(pollInterval, .milliseconds(500))
    self.backupInterval = backupInterval
    self.fastLookback = fastLookback
    self.reconcileLookback = reconcileLookback
    self.reconcileInterval = reconcileInterval
    self.overlap = overlap
    self.maximumCatchUp = maximumCatchUp
    self.maximumAnnouncedPerTick = max(1, maximumAnnouncedPerTick)
  }
}
