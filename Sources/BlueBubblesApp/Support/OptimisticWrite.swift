//  OptimisticWrite
//  A switch shows its new position while the write behind it is in flight.
//
//  A toggle or picker bound straight to server state flips, snaps back on the next render
//  (the state has not moved yet), and flips again when the write lands: a visible round trip
//  that reads as a control refusing to move. One that asks for confirmation first snapped back
//  the instant it was clicked. So the value being written is HELD, and the control reads it
//  ahead of the stored one until the write finishes.
//
//  Held, and then always let go. The held value is cleared when the write returns, whether it
//  succeeded or not: a refused write has to snap the control back to what the server actually
//  holds, beside the error saying why. Four screens each built this in their own shape (a
//  held `SettingBox`, a mirrored `@State` re-seeded from the model, a held value cleared when
//  a run's outcome changed), and each had to get the failure path right on its own. Here it
//  is one `defer`.
//
//  Text fields are deliberately NOT optimistic. A rejected password must not sit in the field
//  looking saved; see `SettingRow`.

import SwiftUI

/// A held value tagged with the generation of the write that placed it there.
///
/// Comparing only the value breaks on three quick flips (`true` -> `false` -> `true`): the
/// first `true` write finishes while the second `true` write is still in flight, sees
/// `pending == true`, and releases the newer write's hold prematurely. Tagging each hold
/// with a monotonic token lets every write release only its own hold.
struct OptimisticPending<Value: Equatable>: Equatable {
  let value: Value
  fileprivate let token: UInt64
}

@MainActor
enum OptimisticWrite {

  private static var nextToken: UInt64 = 0

  /// Wraps `value` with a fresh generation token.
  static func hold<Value: Equatable>(_ value: Value) -> OptimisticPending<Value> {
    nextToken &+= 1
    return OptimisticPending(value: value, token: nextToken)
  }

  /// Holds `value` in `pending` while `write` runs, and clears it whichever way `write` ends,
  /// unless a newer write has put its own hold there meanwhile.
  ///
  /// `write` reports its own failure (a footnote, an alert): the held value is not the place
  /// to say anything about it, only the thing that must not outlive it.
  static func perform<Value: Equatable>(
    _ value: Value,
    pending: Binding<OptimisticPending<Value>?>,
    write: @MainActor (Value) async throws -> Void
  ) async rethrows {
    let held = hold(value)
    pending.wrappedValue = held
    defer { release(held, from: pending) }
    try await write(value)
  }

  /// Runs `write` for a hold that was already placed synchronously on `pending`.
  ///
  /// If a newer flip replaced `pending` before this task started, skips the stale write
  /// altogether so an earlier toggle cannot overwrite a later one out of order.
  static func perform<Value: Equatable>(
    _ held: OptimisticPending<Value>,
    pending: Binding<OptimisticPending<Value>?>,
    write: @MainActor (Value) async throws -> Void
  ) async rethrows {
    guard pending.wrappedValue?.token == held.token else { return }
    defer { release(held, from: pending) }
    try await write(held.value)
  }

  /// Lets go of `held` if it is still the exact hold in `pending`. A newer hold is the newer
  /// write's to let go of, even when it carries the same value.
  static func release<Value: Equatable>(
    _ held: OptimisticPending<Value>, from pending: Binding<OptimisticPending<Value>?>
  ) {
    if pending.wrappedValue?.token == held.token { pending.wrappedValue = nil }
  }
}

extension Binding where Value: Equatable {

  /// A binding that shows the value being written over `current` until the write ends.
  ///
  /// - Parameters:
  ///   - current: What the server holds, as last read.
  ///   - pending: Where the value in flight is held. `@State` on the view, nil at rest.
  ///   - asksFirst: Called with the new position before anything is written. Return true
  ///     when the caller has put up a confirmation instead: the position is held and NOT
  ///     written, the confirmation's accept runs `OptimisticWrite.perform` with it, and its
  ///     cancel sets `pending` back to nil, which is the snap back a person expects from a
  ///     declined dialog.
  ///   - write: The write. Its failure is its own to report.
  @MainActor
  static func optimistic(
    _ current: Value,
    pending: Binding<OptimisticPending<Value>?>,
    asksFirst: @escaping @MainActor (Value) -> Bool = { _ in false },
    write: @escaping @MainActor (Value) async -> Void
  ) -> Binding<Value> {
    Binding(
      get: { pending.wrappedValue?.value ?? current },
      set: { newValue in
        // Synchronously, so the very next render already shows the new position; the task
        // below would otherwise leave one frame of the old one.
        let held = OptimisticWrite.hold(newValue)
        pending.wrappedValue = held
        guard !asksFirst(newValue) else { return }
        Task { await OptimisticWrite.perform(held, pending: pending, write: write) }
      }
    )
  }
}
