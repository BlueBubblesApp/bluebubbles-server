//  AlertTrimTests
//  An alert the center removes is announced, and forgotten from the dedupe index.
//
//  The drawer seeds itself once and then follows `stream()` and `dismissals()`, which is
//  exactly why `dismissals()` exists. The retention trim removed rows without announcing
//  them, so an expired alert stayed on screen until the window was reopened: the same bug
//  the dismissal stream was added to fix, arriving by a different route.
//
//  Leaving the dedupe entry behind is the quieter half: the next raise of that key updates a
//  row that is no longer in the list, so the alert never appears at all.

import BBCore
import BBDiagnostics
import Foundation
import Testing

@Suite("Alert trimming")
struct AlertTrimTests {

  /// A clock the test moves, so a thirty-day retention does not take thirty days.
  private final class TestClock: BBClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.withLock { current } }
    func advance(by interval: TimeInterval) {
      lock.withLock { current = current.addingTimeInterval(interval) }
    }
  }

  private func alert(_ title: String, dedupeKey: AlertKey? = nil) -> UserAlert {
    UserAlert(
      severity: .warning, title: title, body: "b", source: Subsystem(rawValue: "test"),
      dedupeKey: dedupeKey)
  }

  @Test("An expired alert is announced as dismissed")
  func expiryIsAnnounced() async throws {
    let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
    let center = AlertCenter(capacity: 100, retention: .seconds(60), clock: clock)

    await center.raise(alert("old"))
    let stale = try #require(await center.all().first)

    let dismissals = await center.dismissals()
    clock.advance(by: 120)
    // Any raise runs the trim; this is the one the drawer would be watching for.
    await center.raise(alert("new"))

    var announced: [UUID] = []
    for await batch in dismissals {
      announced.append(contentsOf: batch)
      break
    }
    #expect(announced.contains(stale.id), "an expired alert must be withdrawn, not just dropped")
  }

  @Test("An expired alert's dedupe key is forgotten, so the next one appears")
  func expiryClearsTheIndex() async throws {
    let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
    let center = AlertCenter(capacity: 100, retention: .seconds(60), clock: clock)

    await center.raise(alert("first", dedupeKey: AlertKey(rawValue: "proxy.down")))
    clock.advance(by: 120)
    await center.raise(alert("filler"))

    // The same key again. With the index entry left behind, this coalesces onto a row that
    // is no longer in the list and the user sees nothing at all.
    await center.raise(alert("second", dedupeKey: AlertKey(rawValue: "proxy.down")))

    let titles = await center.all().map(\.title)
    #expect(titles.contains("second"), "a re-raised alert after expiry must appear; got \(titles)")
  }

  @Test("A live alert is neither dismissed nor forgotten")
  func liveAlertsAreUntouched() async throws {
    // The other half: the trim must not announce rows that are still current.
    let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
    let center = AlertCenter(capacity: 100, retention: .seconds(3600), clock: clock)

    await center.raise(alert("current", dedupeKey: AlertKey(rawValue: "still.here")))
    clock.advance(by: 60)
    await center.raise(alert("another"))

    #expect(await center.all().count == 2)
    // And the key still coalesces rather than adding a third row.
    await center.raise(alert("current", dedupeKey: AlertKey(rawValue: "still.here")))
    #expect(await center.all().count == 2)
  }
}
