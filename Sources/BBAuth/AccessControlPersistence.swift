//  AccessControlPersistence
//  The durable half of access control, and the one lane that writes it.
//
//  An allowlist an administrator curated must survive a restart or it is worse than useless,
//  and a blocklist that does not survive makes "restart the server" an accidental
//  unblock-everyone button. The writes are fire-and-forget from the request that caused them,
//  because a failed write must never fail that request, but they are not unordered: one writer
//  re-reads the live state each pass, so a block followed by its unblock can never land in the
//  other order and come back blocked after a restart.
//
//  Nor are they dropped. A refused write of either list is retried on a backoff until one
//  lands, and an operator is told once it has been refused repeatedly: otherwise the LAST
//  change before an outage stays undurable with nothing left to rewrite it, and a restart
//  quietly re-blocks an address somebody unblocked.
//
//  See `docs/AUTH.md`.

import BBCore
import Foundation
import Logging

/// Durable storage for the administered half of access control.
///
/// A protocol rather than `AccessControlStore` itself, so the write ordering and the failure
/// handling can be tested against a store that records, interleaves or fails on cue. The
/// `app.db` implementation is `AccessControlStore`; `nil` means nothing is persisted.
package protocol AccessControlPersistence: Sendable {
  func loadAccessControl() async throws -> (blocked: [BlockedClient], allowlist: [AllowedClient])
  func saveBlocked(_ blocked: [BlockedClient]) async throws
  func saveAllowlist(_ allowlist: [AllowedClient]) async throws

  /// The recent-failure ring, newest last, already bounded by the caller.
  ///
  /// Separate from `loadAccessControl` rather than folded into its tuple because the two
  /// are restored differently and it matters: blocks come back as ENFORCEMENT and these
  /// come back as EVIDENCE. See `AccessControlService.loadPersistedState`.
  ///
  /// No default implementation, deliberately. A defaulted no-op would let a conformer look
  /// complete while silently dropping every failure, which is the shape this whole change
  /// exists to remove.
  func loadFailures(limit: Int) async throws -> [AuthFailureRecord]
  func saveFailures(_ failures: [AuthFailureRecord]) async throws
}

/// The persistence lane's bookkeeping: what still needs writing, and the lanes doing it.
///
/// FLAGS, not snapshots. Each write rewrites its whole table, so what a write should contain
/// is "the state as it is when the write runs", and taking it then, inside the actor, is what
/// makes a stale snapshot unrepresentable rather than merely unlikely.
struct AccessControlWriteLane {
  var blockedNeedsWrite = false
  var allowlistNeedsWrite = false
  var failuresNeedsWrite = false
  /// The one writer. A flag set during a write is picked up by its next pass, and a refused
  /// write of either list is marked again with a backoff (`retryBackoff`).
  let writer: DrainLane
  /// Why the last write of each list failed, or nil when it succeeded. Per list and LAST,
  /// because the lane's last pass is the one that decides what the table holds: a restore
  /// waits for the lane to settle and asks whether the lists it wrote reached the tables.
  var blockedWriteFailure: (any Error)?
  var allowlistWriteFailure: (any Error)?
  /// Writes refused in a row, per list, since its last one landed.
  var refusedWrites: [AccessControlList: Int] = [:]

  /// The wait before writing a refused list again: two seconds, doubling, at most five
  /// minutes, for as long as it takes. Never given up on: the list is security state that
  /// is in force but not durable, and the retry costs one table rewrite per wait.
  static let retryBackoff = RetrySchedule.backoff(from: .seconds(2), upTo: .seconds(300))
  /// How many refusals in a row make an alert. One is a blip the first retry usually
  /// absorbs; three is past ten seconds of a store that will not take the write.
  static let alertAfterRefusals = 3

  /// The debounce in front of the failure table: its one pass marks the table for `writer`.
  ///
  /// Blocks and allowlist entries change when a person or a threshold acts, so writing one
  /// per change is bounded by events. **Failures are different in kind: their arrival rate is
  /// chosen by whoever is attacking.** A write per failure would hand an attacker a
  /// `DELETE`-plus-500-`INSERT` table rewrite per guess: the server doing far more work than
  /// the attacker, on the disk, on the exact path that is already under attack.
  ///
  /// So the first failure arms a timer and every failure inside that window rides along free:
  /// sustained guessing costs one rewrite per interval no matter how fast it comes. The cost
  /// is losing up to one interval of failures on a hard kill, which is the right trade for
  /// evidence. A clean stop loses nothing, because `flushPersistedState` spends the timer
  /// rather than waiting it out.
  let failureDebounce: DrainLane
  static let failureWriteInterval: Duration = .seconds(5)

  /// - Parameter clock: what the backoff and the debounce wait on; a test passes one it moves.
  init(clock: any Clock<Duration> = ContinuousClock()) {
    writer = DrainLane(clock: clock)
    failureDebounce = DrainLane(clock: clock)
  }

  var hasWork: Bool { blockedNeedsWrite || allowlistNeedsWrite || failuresNeedsWrite }
}

/// The two administered lists, as the write lane retries them and an alert names them.
enum AccessControlList: String, Sendable, CaseIterable {
  case blocklist
  case allowlist

  /// How the alert names it: the words the Security page uses.
  var name: String {
    switch self {
    case .blocklist: "list of blocked clients"
    case .allowlist: "allowlist"
    }
  }
}

extension AccessControlService {

  /// Reads the durable state back in. Called once, at startup, before anything is served.
  package func loadPersistedState() async {
    guard let persistence else { return }
    do {
      let state = try await persistence.loadAccessControl()
      let failures = try await persistence.loadFailures(limit: policy.failureHistoryLimit)
      restore(blocked: state.blocked, allowlist: state.allowlist, failures: failures)
    } catch {
      // Not fatal, and deliberately so: a server that refuses to start because it
      // could not read its blocklist has turned a minor problem into an outage.
      logger.warning(
        "Could not restore access control state",
        metadata: [
          "error": .string(String(describing: error))
        ])
    }
  }

  /// Marks state as needing a write, and makes sure something is writing.
  ///
  /// Fire-and-forget from the caller's side, and ordered all the same. A snapshot per call,
  /// each written by its own task, let a block and the unblock that followed it land in
  /// either order: "I unblocked that address, and after a restart it was blocked again",
  /// security state reverting on its own. ONE writer that re-reads the live state each pass
  /// means the last write always carries the newest state. It also coalesces: ten blocks in
  /// a burst are one or two table rewrites rather than ten, which matters because each one
  /// is a `DELETE`-then-`INSERT` over the whole table.
  func persist(_ tables: AccessControlTables) {
    guard persistence != nil else { return }
    lane.blockedNeedsWrite = lane.blockedNeedsWrite || tables.contains(.blocked)
    lane.allowlistNeedsWrite = lane.allowlistNeedsWrite || tables.contains(.allowlist)
    lane.failuresNeedsWrite = lane.failuresNeedsWrite || tables.contains(.failures)
    lane.writer.markDirty(on: self) { await $0.writeOutstanding() }
  }

  /// Arms the failure debounce, or rides an already-armed one.
  ///
  /// Nothing is marked dirty here: the flag is set when the timer fires, so a failure
  /// arriving while a write is in flight cannot be mistaken for one already included in it.
  /// See `AccessControlWriteLane.failureDebounce`.
  func persistFailuresSoon() {
    guard persistence != nil else { return }
    lane.failureDebounce.markDirty(on: self, after: AccessControlWriteLane.failureWriteInterval) {
      $0.persist(.failures)
    }
  }

  /// One pass of the writer: whatever is outstanding, as it is now.
  ///
  /// Re-entrancy is the point rather than a hazard: the `await` on the store lets another
  /// request run and set the flags again, and the writer picks that up on its next pass with
  /// the state as it then is. The flags are cleared BEFORE the write so a change arriving
  /// during one is not mistaken for having been included in it.
  private func writeOutstanding() async {
    guard let persistence else { return }
    // What the LAST attempt at each list left: a refusal followed by a write that landed in
    // a later iteration of this pass is not a refusal.
    var outcomes: [AccessControlList: (any Error)?] = [:]
    while lane.hasWork {
      let writeBlocked = lane.blockedNeedsWrite
      let writeAllowlist = lane.allowlistNeedsWrite
      let writeFailures = lane.failuresNeedsWrite
      lane.blockedNeedsWrite = false
      lane.allowlistNeedsWrite = false
      lane.failuresNeedsWrite = false
      // Read here, inside the actor, immediately before the write.
      let blockedNow = Array(blocked.values)
      let allowlistNow = allowlist
      let failuresNow = recentFailures
      // Each table on its own: one that will not take a write does not keep the others
      // from theirs.
      if writeBlocked {
        lane.blockedWriteFailure = await failure { try await persistence.saveBlocked(blockedNow) }
        outcomes[.blocklist] = .some(lane.blockedWriteFailure)
      }
      if writeAllowlist {
        lane.allowlistWriteFailure = await failure {
          try await persistence.saveAllowlist(allowlistNow)
        }
        outcomes[.allowlist] = .some(lane.allowlistWriteFailure)
      }
      if writeFailures {
        // Not retried: the failure history is evidence, not enforcement, and its debounce
        // writes it again with the next failure that arrives.
        if let refusal = await failure(of: { try await persistence.saveFailures(failuresNow) }) {
          logger.warning(
            "Could not persist the failed-login history",
            metadata: ["error": .string(String(describing: refusal))])
        }
      }
    }
    for (list, refusal) in outcomes.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
      await settle(list, refusal: refusal)
    }
  }

  /// Retries a refused list on the backoff, alerting once refusals pile up, or withdraws the
  /// alert once a write of it lands.
  private func settle(_ list: AccessControlList, refusal: (any Error)?) async {
    let refusedBefore = lane.refusedWrites[list, default: 0]
    guard let refusal else {
      lane.refusedWrites[list] = nil
      guard refusedBefore > 0 else { return }
      logger.info(
        "Access control state is being saved again",
        metadata: ["list": .string(list.rawValue), "failures": .stringConvertible(refusedBefore)])
      if refusedBefore >= AccessControlWriteLane.alertAfterRefusals {
        await alerts?.dismiss(dedupeKeyPrefix: .accessControlNotSaved(list))
      }
      return
    }

    let refused = refusedBefore + 1
    lane.refusedWrites[list] = refused
    // Once per outage at the level a support log keeps; the retries after it are detail.
    let metadata: Logger.Metadata = [
      "list": .string(list.rawValue),
      "failures": .stringConvertible(refused),
      "error": .string(String(describing: refusal)),
    ]
    if refused == 1 {
      logger.warning("Could not persist access control state; retrying", metadata: metadata)
    } else {
      logger.debug("Access control state still could not be persisted", metadata: metadata)
    }
    // Marked again before anything below suspends, so a change arriving meanwhile joins the
    // retry instead of starting a write the store is still refusing.
    switch list {
    case .blocklist: lane.blockedNeedsWrite = true
    case .allowlist: lane.allowlistNeedsWrite = true
    }
    if let delay = AccessControlWriteLane.retryBackoff.delay(afterFailures: refused) {
      lane.writer.retry(on: self, after: delay) { await $0.writeOutstanding() }
    }
    // Once, when the refusals reach the threshold; the count in it is then the threshold,
    // which is what "repeatedly" means, rather than a number that goes stale in the drawer.
    if refused == AccessControlWriteLane.alertAfterRefusals {
      await alerts?.raise(
        AccessControlAlert.notSaved(
          list: list, failureCount: refused, reason: DiagnosticText.sentence(for: refusal)))
    }
  }

  /// Runs one table write, and answers why it failed, or nil.
  ///
  /// The caller logs it and decides what follows (`settle`, for the two lists), and the
  /// answer is also kept on the lane for the caller that has to report it,
  /// `replaceAdministeredLists`.
  private func failure(of write: () async throws -> Void) async -> (any Error)? {
    do {
      try await write()
      return nil
    } catch {
      return error
    }
  }

  /// Waits until nothing is queued to be written.
  ///
  /// For tests, and for any caller that needs the durable state to be current before it
  /// looks at it. A write that marks another while it runs is part of the same flush:
  /// "settled" means no writer at all.
  package func flushPersistedState() async {
    // The armed debounce is SPENT rather than waited out, so a clean stop keeps the
    // failures it was holding and a test does not pay five seconds to see them.
    await lane.failureDebounce.flush()
    await lane.writer.flush()
  }
}

/// The access-control tables a change leaves needing a write.
struct AccessControlTables: OptionSet, Sendable {
  let rawValue: Int

  static let blocked = AccessControlTables(rawValue: 1 << 0)
  static let allowlist = AccessControlTables(rawValue: 1 << 1)
  static let failures = AccessControlTables(rawValue: 1 << 2)
}
