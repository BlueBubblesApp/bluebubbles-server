//  AlertCenter
//  The only path to a user-visible notification.
//
//  There is deliberately no route from `logger.error(...)` to here. A logger that also
//  created alert rows and bumped the dock badge turned every internal error into a
//  notification carrying a bare string. Raising is an explicit act.
//
//  The other direction IS wired, and is the only thing a headless server has. Every raise
//  writes a line, at a level taken from the alert's own severity, so `main.log` is a complete
//  record of everything the drawer would have shown somebody sitting in front of the machine.
//  An unattended install has a drawer — under the launcher, and under `--headless`, the app is
//  running with its status item intact and the drawer is one click away. It is UNOBSERVED, not
//  absent, because nobody is sitting at that screen. The other surface, `GET /alert`, is
//  pull-only over the same listener that is dead whenever there is anything worth alerting
//  about. The log is the one artifact that survives that and gets emailed in.
//
//  What is deliberately NOT written is the alert's BODY. Bodies are free prose assembled at
//  the call site and several interpolate exactly what AGENTS.md says is never logged — the
//  server's own public URL in `ProxyService`, a blocked IP in `AccessControl` — and there is
//  no redaction that can find an address inside arbitrary prose the way `Redaction.address`
//  finds one in a value it was handed. The title, source, code and occurrence count name the
//  condition; the body stays on the alert, where the drawer and `GET /alert` read it.
//
//  See `docs/agents/architecture.md`.

import BBCore
import Foundation
import Logging

package actor AlertCenter: AlertRaising {

  /// Rows are capped; an unbounded alert table grows without limit on a busy server.
  package static let defaultCapacity = 500
  package static let defaultRetention: Duration = .seconds(60 * 60 * 24 * 30)

  private var alerts: [UserAlert] = []
  private var indexByDedupeKey: [AlertKey: UUID] = [:]
  /// Monotonic, never reused, starting at 1: the reference's `alert.id` is an autoincrement
  /// primary key and clients read it as a number. Not derived from `alerts.count`, which
  /// would reuse a number as soon as the cap trimmed a row and let a client's stale id
  /// address a different alert.
  private var nextSequence = 1
  private let capacity: Int
  private let retention: Duration
  /// Injected so retention is testable: reading `Date()` directly means the only way to
  /// prove a 30-day cutoff works is to wait 30 days.
  private let clock: any BBClock
  /// Injected for the same reason `clock` is. Alerts are the one thing this server writes to
  /// the log on purpose rather than as a side effect, so "did it write, and at what level"
  /// is a behavior with tests; reading the process-wide bootstrap instead would make those
  /// tests depend on which suite happened to bootstrap first.
  private let logger: Logger

  /// Observers: the UI drawer, the badge, optional native banners.
  ///
  /// Each alert stands alone and cannot be merged with the next, so a follower that has
  /// stopped reading is held to the newest `capacity`, the same number the center itself
  /// keeps, and told in the log how many it missed. Unbounded, it held every alert raised
  /// after it stalled.
  private let followers: Broadcaster<UserAlert>
  /// Observers of withdrawals. The drawer seeds itself once and then appends from `stream()`,
  /// so without this an alert the server withdrew stayed on screen until the next re-read.
  /// Each element is a batch of identifiers withdrawn, so what a follower has not read is
  /// one longer batch rather than a queue of them.
  private let dismissalFollowers = Broadcaster<[UUID]>(.coalescing { $0 + $1 })

  /// Durable storage, when there is any.
  ///
  /// Optional because the center has to stay constructible without a database: every test
  /// that raises an alert, and the brief window during start-up before storage is open.
  /// Nil means the previous behavior exactly: alerts live for the life of the process.
  private var store: (any AlertStoring)?

  package init(
    capacity: Int = AlertCenter.defaultCapacity,
    retention: Duration = AlertCenter.defaultRetention,
    clock: any BBClock = SystemClock(),
    logger: Logger = Logger(label: "bluebubbles.alerts")
  ) {
    self.capacity = capacity
    self.retention = retention
    self.clock = clock
    self.logger = logger
    // Logged rather than raised: an alert about missed alerts would join the backlog it is
    // reporting.
    self.followers = Broadcaster(
      .newest(
        capacity,
        dropped: { count in
          logger.warning(
            "An alert follower fell behind; its oldest unread alerts were dropped",
            metadata: ["droppedAlerts": .stringConvertible(count)])
        }))
  }

  // MARK: - Persistence

  /// Attaches a store and reads back what it holds.
  ///
  /// Restored alerts keep their identity, their occurrence count and their read state, so a
  /// problem that has happened forty-seven times still says so after a restart, which is
  /// the whole reason `occurrence_count` is a column.
  ///
  /// A TRANSIENT alert comes back already read. It describes a live condition the server
  /// re-derives at start-up anyway, so leaving it unread would put a stale alarm in front of
  /// someone for a problem that may have cleared while the server was down. It stays in the
  /// list because its history is still worth having.
  package func attach(store: any AlertStoring) async {
    self.store = store
    do {
      let cutoff = clock.now.addingTimeInterval(-retention.seconds)
      let restored = try await store.restore(since: cutoff, limit: capacity)
      let now = clock.now
      alerts = restored.map { alert in
        var alert = alert
        if !alert.isDurable { alert.readAt = alert.readAt ?? now }
        return alert
      }
      indexByDedupeKey = [:]
      for alert in alerts {
        if let key = alert.dedupeKey { indexByDedupeKey[key] = alert.id }
      }
      // Past every restored row, so a client's stale sequence never addresses a different
      // alert after a restart.
      nextSequence = (alerts.map(\.sequence).max() ?? 0) + 1
      logger.debug(
        "Restored alerts",
        metadata: ["count": .stringConvertible(alerts.count)])
    } catch {
      // Non-fatal by design. A store that will not read costs history, not notifications.
      logger.warning(
        "Could not restore stored alerts",
        metadata: ["error": .string(String(describing: error))])
    }
  }

  // MARK: - Raising

  package func raise(_ alert: UserAlert) async {
    // Coalesce rather than append. A flapping proxy produces one row reading
    // "occurred 47 times", not 47 rows.
    if let key = alert.dedupeKey,
      let existingID = indexByDedupeKey[key],
      let index = alerts.firstIndex(where: { $0.id == existingID })
    {
      alerts[index].occurrenceCount += 1
      // Stamped from the CENTER's clock, not the caller's `createdAt`. `lastOccurredAt` is
      // what retention and trimming compare against, so taking it from `Date()` while the
      // cutoff comes from `clock.now` would leave the injected clock controlling only one
      // side of the comparison.
      alerts[index].lastOccurredAt = clock.now
      // A recurrence is new information, so it becomes unread again.
      alerts[index].readAt = nil
      // Snapshot before suspending: a concurrent dismiss, trim, or raise can shift or shrink
      // `alerts` while `persistUpdate` awaits, making `alerts[index]` stale or out of range.
      let updated = alerts[index]
      await persistUpdate(updated)
      broadcast(updated)
      log(updated)
      return
    }

    var stored = alert
    stored.occurrenceCount = 1
    stored.lastOccurredAt = clock.now

    // In the list BEFORE the await below, not after it.
    //
    // The check above is synchronous, but `store.insert` suspends, and this actor releases
    // across it. Two concurrent raises with the same key both missed the check and both
    // inserted, so the flapping proxy this coalescing exists for produced the duplicate rows
    // it was written to prevent. Reserving only the KEY first did not close it: the second
    // raise found the key, found no row behind it, and inserted anyway. A row in `alerts`
    // is what the check reads, so the row goes in first and the second raise coalesces
    // onto it.
    //
    // It carries the in-memory counter's number until the store assigns the real one: the
    // row's autoincrement id IS the sequence when there is a store, the same thing the
    // reference's `alert.id` is, so numbering keeps climbing across restarts.
    if let key = stored.dedupeKey { indexByDedupeKey[key] = stored.id }
    stored.sequence = nextSequence
    nextSequence += 1
    alerts.insert(stored, at: 0)

    if let store {
      do {
        let assigned = try await store.insert(stored)
        nextSequence = max(nextSequence, assigned + 1)
        if let index = alerts.firstIndex(where: { $0.id == stored.id }) {
          alerts[index].sequence = assigned
          stored = alerts[index]
          // A recurrence that coalesced onto the row while it was being written updated a
          // row the store did not have yet.
          if stored.occurrenceCount > 1 { await persistUpdate(stored) }
        }
      } catch {
        logger.warning(
          "Could not store an alert",
          metadata: ["error": .string(String(describing: error))])
      }
    }

    await trim()
    broadcast(stored)

    log(stored)
  }

  /// Writes the alert to the log, at a level taken from its own severity.
  ///
  /// Called on BOTH paths. The recurrence path is the case that matters most: a condition
  /// that coalesces is one that keeps happening, and a drawer row reading "occurred 47 times"
  /// backed by a single log line written at the FIRST occurrence leaves a bundle covering
  /// the last hour of a flapping proxy with no evidence of it at all. Each recurrence costs
  /// one line, against the database write `persistUpdate` already does on the same path.
  ///
  /// The level is not fixed. With every alert at `notice`, a `.critical` and an `.info` are
  /// indistinguishable to a filter, and anyone reading a bundle at `warning` and above —
  /// which is how you read a long one — sees neither.
  private func log(_ alert: UserAlert) {
    // No body: see the file header.
    logger.log(
      level: Self.level(for: alert.severity),
      "\(alert.title)",
      metadata: [
        "source": .string(alert.source.rawValue),
        "severity": .string(alert.severity.rawValue),
        "code": .string(alert.diagnostics?.code ?? "-"),
        "occurrenceCount": .stringConvertible(alert.occurrenceCount),
      ]
    )
  }

  /// `.info` and `.success` land on `notice` rather than `info`: an alert is by construction
  /// something shown to a person, which puts even the quiet end of it above the "one line per
  /// unit of work" bar `info` and `debug` are described by in AGENTS.md.
  static func level(for severity: Severity) -> Logger.Level {
    switch severity {
    case .critical: .critical
    case .error: .error
    case .warning: .warning
    case .info, .success: .notice
    }
  }

  /// Raises `error` as the alert it derives. Calling this IS the decision that a person hears
  /// about it: there is no flag on the error that can veto the raise, because the error's
  /// declaration cannot know who raises it or why.
  package func raise(_ error: any BBError, actions: [AlertAction] = []) async {
    // Deduped on `error.dedupeKey`, which is the code unless the error names a subject, so a
    // repeated failure coalesces without every call site having to think about it.
    await raise(UserAlert(error, actions: actions))
  }

  // MARK: - Reading

  /// - Parameter limit: how many to return, newest first. Clamped: `prefix` traps on a
  ///   negative length, and this is reached straight from `?limit=` on the alert routes, so
  ///   `?limit=-1` would stop the process. Guarded here rather than only at the two
  ///   handlers, for the same reason `FileSink.tail` is: a guard at the route protects only
  ///   the callers that exist when it is written.
  package func all(limit: Int = 100) -> [UserAlert] {
    Array(alerts.prefix(max(limit, 0)))
  }

  package func unread() -> [UserAlert] {
    alerts.filter { $0.readAt == nil }
  }

  /// The dock badge counts warnings and above only: an info alert should not decorate the
  /// icon.
  package func badgeCount() -> Int {
    alerts.filter { $0.readAt == nil && $0.severity >= .warning }.count
  }

  /// Marks by the CLIENT-facing identifier.
  ///
  /// Separate from the UUID overload rather than replacing it: the app holds `UserAlert`
  /// values and marks by `id`, while an HTTP client only ever saw the sequence number.
  package func markRead(sequences: [Int]) async {
    let wanted = Set(sequences)
    guard !wanted.isEmpty else { return }
    await setReadAt(clock.now) { wanted.contains($0.sequence) }
  }

  package func markRead(_ ids: [UUID]) async {
    let idSet = Set(ids)
    await setReadAt(clock.now) { idSet.contains($0.id) }
  }

  package func markAllRead() async {
    await markRead(alerts.map(\.id))
  }

  /// Puts an alert back to unread.
  ///
  /// The undo for a misclick, and the way someone parks a problem they have seen but not
  /// dealt with. Worth having because read is the only "I have handled this" record the
  /// drawer keeps: without a way back, one stray click erases that record permanently and
  /// the alert is indistinguishable from forty others that really were dealt with.
  ///
  /// Clears `readAt` outright rather than stamping anything new: an alert that is unread
  /// again is in exactly the state it was raised in, and a second "unread since" timestamp
  /// would be a field nothing reads.
  package func markUnread(_ ids: [UUID]) async {
    let idSet = Set(ids)
    await setReadAt(nil) { idSet.contains($0.id) }
  }

  /// Marks every matching alert read (a date) or unread (nil), then stores the change.
  ///
  /// In memory first, all of it, and stored after. Each store write suspends, and this actor
  /// releases across it: a loop that held an index over one wrote through whatever a
  /// dismiss, a trim or a raise had put at that position by then, the wrong alert or past
  /// the end of the array.
  private func setReadAt(_ readAt: Date?, where matches: (UserAlert) -> Bool) async {
    var changed: [UserAlert] = []
    for index in alerts.indices
    where matches(alerts[index]) && (alerts[index].readAt == nil) != (readAt == nil) {
      alerts[index].readAt = readAt
      changed.append(alerts[index])
    }
    for alert in changed { await persistUpdate(alert) }
  }

  /// Dismissing REMOVES the alert.
  ///
  /// It does not tombstone it. One model, not two: a dismissed alert is gone,
  /// and its dedupe key is released so the same condition recurring raises a fresh one
  /// rather than silently coalescing into a row nobody can see.
  package func dismiss(_ id: UUID) async {
    guard let index = alerts.firstIndex(where: { $0.id == id }) else { return }
    if let key = alerts[index].dedupeKey { indexByDedupeKey[key] = nil }
    alerts.remove(at: index)
    // Removed from the store as well, or it would come back on the next restart, which is
    // exactly what dismissing it said not to do.
    do { try await store?.delete(id) } catch { logStoreFailure(error) }
    broadcastDismissal([id])
  }

  /// Withdraws every alert whose dedupe key starts with `prefix`.
  ///
  /// For a condition that has CLEARED, as opposed to one a person has dealt with. A
  /// connection method waiting on a sign-in raises the link; once the sign-in happens the
  /// notice is not read, it is wrong, and leaving it in the drawer tells the person to do
  /// something they have done. The prefix is the service's own, so a method withdrawing its
  /// pending steps cannot reach another's.
  package func dismiss(dedupeKeyPrefix prefix: AlertKey) async {
    let matching = alerts.filter { $0.dedupeKey?.hasPrefix(prefix) == true }
    guard !matching.isEmpty else { return }
    let removed = Set(matching.map(\.id))
    // Mutate in-memory state synchronously before awaiting store deletes so a concurrent
    // raise or read during suspension never sees half-dismissed rows or stale dedupe entries.
    for alert in matching {
      if let key = alert.dedupeKey, indexByDedupeKey[key] == alert.id {
        indexByDedupeKey[key] = nil
      }
    }
    alerts.removeAll { removed.contains($0.id) }
    for alert in matching {
      do { try await store?.delete(alert.id) } catch { logStoreFailure(error) }
    }
    broadcastDismissal(Array(removed))
  }

  private func persistUpdate(_ alert: UserAlert) async {
    do { try await store?.update(alert) } catch { logStoreFailure(error) }
  }

  private func logStoreFailure(_ error: any Error) {
    logger.warning(
      "An alert change could not be stored",
      metadata: ["error": .string(String(describing: error))])
  }

  // MARK: - Observation

  package func stream() -> AsyncStream<UserAlert> {
    followers.stream()
  }

  /// The identifiers of alerts withdrawn, in batches, as they go.
  package func dismissals() -> AsyncStream<[UUID]> {
    dismissalFollowers.stream()
  }

  private func broadcast(_ alert: UserAlert) {
    followers.send(alert)
  }

  private func broadcastDismissal(_ ids: [UUID]) {
    guard !ids.isEmpty else { return }
    dismissalFollowers.send(ids)
  }

  // MARK: - Retention

  /// Kept in step with the store: the same window and the same cap, applied to both, so the
  /// rows that come back after a restart are the rows that were in memory before it.
  private func trim() async {
    let cutoff = clock.now.addingTimeInterval(-retention.seconds)
    do { try await store?.prune(before: cutoff, keeping: capacity) } catch {
      logStoreFailure(error)
    }
    // BOTH branches clean the dedupe index, and BOTH announce what they removed.
    //
    // The retention branch did neither. A drawer seeds itself once and then follows
    // `stream()` and `dismissals()`, so an alert trimmed here stayed on screen until the
    // window was reopened: the exact bug the dismissal stream was added to fix, arriving by
    // a different route. And leaving the index entry behind means the next raise of that
    // dedupe key updates a row that is no longer in `alerts`, so it never appears at all.
    var removed: [UUID] = []

    let expired = alerts.filter { $0.lastOccurredAt < cutoff }
    for alert in expired {
      if let key = alert.dedupeKey { indexByDedupeKey[key] = nil }
      removed.append(alert.id)
    }
    alerts.removeAll { $0.lastOccurredAt < cutoff }

    if alerts.count > capacity {
      for alert in alerts[capacity...] {
        if let key = alert.dedupeKey { indexByDedupeKey[key] = nil }
        removed.append(alert.id)
      }
      alerts.removeSubrange(capacity...)
    }

    broadcastDismissal(removed)
  }
}
