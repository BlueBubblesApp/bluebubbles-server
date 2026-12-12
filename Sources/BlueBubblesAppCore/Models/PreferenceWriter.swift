//  PreferenceWriter
//  A preference written back the moment it changes, without blocking the click, and in
//  order.
//
//  A `didSet` on a value somebody just changed cannot await a write. A task per change makes
//  two quick changes two writes racing to the store, and nothing promises they land in the
//  order they were made: Basic, Advanced, Basic could leave Advanced stored. Here one write
//  runs at a time, and a change made while one is in flight replaces whatever was waiting
//  behind it, so the last value set is the last value written and nothing in between is
//  written for nobody.
//
//  The writes run on a `SingleFlightTask`, whose handle clears on the main actor in the same
//  step as the drain finds nothing left, so a value submitted a moment later starts a new
//  drain rather than landing behind one that has already finished. `settled()` is what a
//  model's `detach()` awaits, so the last value it submitted has been written before it
//  returns: a stop waits for what it stops.

import BBCore
import Foundation

@MainActor
package final class PreferenceWriter<Value: Sendable> {

  private var next: (value: Value, write: @MainActor (Value) async -> Void)?
  private let drainer = SingleFlightTask()

  package init() {}

  /// Whether nothing is being written or waiting to be. For tests.
  package var isIdle: Bool { !drainer.isRunning && next == nil }

  /// Writes `value` with `write`, after the write in flight if there is one.
  package func submit(_ value: Value, write: @escaping @MainActor (Value) async -> Void) {
    next = (value, write)
    // A drain already running picks this value up before it finishes. Held strongly for the
    // drain's length, so a value submitted just before its owner lets go is still written.
    drainer.runIfIdle { await self.drain() }
  }

  /// Returns once every value submitted so far has been written.
  package func settled() async {
    await drainer.wait()
  }

  private func drain() async {
    while let pending = next {
      next = nil
      await pending.write(pending.value)
    }
  }
}
