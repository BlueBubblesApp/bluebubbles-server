//  HelperEventEmitter
//  Where a helper's observed events go: one slot, set once at startup, read wherever an
//  event is observed.
//
//  Both helpers need exactly this, and each carried its own copy: the Messages helper's
//  `EventObservation` and the FaceTime helper's `FaceTimeBridge`. The slot is written from the
//  dylib constructor's thread, before the socket connects, and read from whatever thread
//  observed the change (IMCore's callback thread, a TelephonyUtilities notification), so it is
//  a lock rather than an actor-isolated property. An event emitted before the slot is set is
//  dropped: there is nobody to tell yet, and the registration that follows reports state
//  afresh.

import BBPrivateAPIContract
import Foundation
import os

package final class HelperEventEmitter: Sendable {

  package typealias Emit = @Sendable (HelperEvent) -> Void

  private let slot = OSAllocatedUnfairLock<Emit?>(initialState: nil)

  package init() {}

  /// Points the emitter at `emit`, replacing whatever it pointed at.
  package func connect(_ emit: @escaping Emit) {
    slot.withLock { $0 = emit }
  }

  /// Sends one event frame, or drops it when nothing is connected yet.
  ///
  /// The closure is taken out of the lock before it is called, so an emit that re-enters
  /// (a write that observes another change) cannot deadlock on the slot.
  package func emit(_ event: HelperEvent) {
    slot.withLock { $0 }?(event)
  }
}
