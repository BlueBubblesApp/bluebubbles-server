//  AccessControlWriteRetryTests
//  A refused write of the blocklist or the allowlist is retried until it lands, and the
//  operator hears about it once it keeps being refused.
//
//  The failure this holds: a refused write was logged and dropped, on the reasoning that the
//  next change rewrites the whole table. When the refused write is the LAST change, there is
//  no next one, so the table keeps the old list and a restart brings it back: an address
//  somebody unblocked is blocked again, and nothing ever said the save had failed.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBTestSupport
import Foundation
import Testing

@testable import BBAuth

@Suite("Access control write retries")
struct AccessControlWriteRetryTests {

  /// A store that refuses every list write while `refusing` is set, and records the ones
  /// that land.
  private actor RefusingStore: AccessControlPersistence {
    struct Refused: Error {}

    var refusing = true
    private(set) var attempts = 0
    private(set) var blockedWrites: [[String]] = []
    private(set) var allowlistWrites: [[String]] = []

    func accept() { refusing = false }

    func loadAccessControl() async throws -> (
      blocked: [BlockedClient], allowlist: [AllowedClient]
    ) { ([], []) }

    func loadFailures(limit: Int) async throws -> [AuthFailureRecord] { [] }
    func saveFailures(_ failures: [AuthFailureRecord]) async throws {}

    func saveBlocked(_ blocked: [BlockedClient]) async throws {
      attempts += 1
      if refusing { throw Refused() }
      blockedWrites.append(blocked.map(\.address).sorted())
    }

    func saveAllowlist(_ allowlist: [AllowedClient]) async throws {
      attempts += 1
      if refusing { throw Refused() }
      allowlistWrites.append(allowlist.map(\.cidr).sorted())
    }
  }

  private static func service(
    _ store: RefusingStore, clock: TestClock, alerts: RecordingAlerts = RecordingAlerts()
  ) -> AccessControlService {
    AccessControlService(
      clock: ManualClock(), alerts: alerts, persistence: store, auditor: nil, writeClock: clock)
  }

  /// Nothing else changes after the refused write, which is the case the old reasoning
  /// missed: the retry is the only thing that will ever write it.
  @Test("A refused write is retried on its own, after the backoff, until it lands")
  func refusedWriteIsRetried() async throws {
    let store = RefusingStore()
    let clock = TestClock()
    let service = Self.service(store, clock: clock)

    await service.blockPermanently(address: "198.51.100.7", reason: "test")
    try await clock.waitForSleepers(1)
    #expect(await store.attempts == 1)

    // Refused again: the second wait is longer than the first.
    clock.advance(by: .seconds(2))
    try await waitUntil("the second attempt") { await store.attempts == 2 }
    try await clock.waitForSleepers(1)

    await store.accept()
    clock.advance(by: .seconds(4))
    try await waitUntil("the retry to land") { await !store.blockedWrites.isEmpty }

    #expect(await store.blockedWrites == [["198.51.100.7"]])
    #expect(clock.waits == [.seconds(2), .seconds(4)], "the backoff did not double")
    try await waitUntil("the lane to settle") { await !service.lane.writer.isDraining }
  }

  @Test("Repeated refusals raise one alert, and the write that lands withdraws it")
  func refusalsAlertOnceThenClear() async throws {
    let store = RefusingStore()
    let alerts = RecordingAlerts()
    let service = Self.service(store, clock: TestClock(), alerts: alerts)

    await service.unblock(address: "198.51.100.7")
    // The change's own attempt first, then each flush is exactly one more: the test clock
    // never ends a backoff by itself, and a flush cuts it short (`DrainLane.flush`).
    try await waitUntil("the first attempt") { await store.attempts == 1 }
    await service.flushPersistedState()
    #expect(await alerts.errors.isEmpty, "two refusals are not yet worth an alert")

    await service.flushPersistedState()
    await service.flushPersistedState()
    let raised = await alerts.errors.compactMap { $0 as? AccessControlAlert }
    #expect(raised.count == 1, "raised \(raised.count) alerts for one outage")
    guard case .notSaved(.blocklist, let count, _)? = raised.first else {
      Issue.record("expected the blocklist's not-saved alert, got \(raised)")
      return
    }
    #expect(count == AccessControlWriteLane.alertAfterRefusals)
    #expect(await alerts.dismissals.isEmpty)

    await store.accept()
    await service.flushPersistedState()
    #expect(await store.blockedWrites == [[]])
    #expect(await alerts.dismissals == [.accessControlNotSaved(.blocklist)])
  }

  /// The alert is keyed per list, and so is the count: one list's store trouble is not the
  /// other's.
  @Test("A refused allowlist is counted and named on its own")
  func listsAreCountedApart() async throws {
    let store = RefusingStore()
    let alerts = RecordingAlerts()
    let service = Self.service(store, clock: TestClock(), alerts: alerts)

    _ = await service.allow(cidr: "203.0.113.0/24", note: "test")
    try await waitUntil("the first attempt") { await store.attempts == 1 }
    await service.flushPersistedState()
    await service.flushPersistedState()

    let keys = await alerts.alerts.compactMap(\.dedupeKey)
    #expect(keys == [.accessControlNotSaved(.allowlist)])
    #expect(await service.lane.refusedWrites == [.allowlist: 3])
  }
}
