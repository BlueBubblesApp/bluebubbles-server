//  DeliveryLaneTests
//  A canceled lane delivers nothing more, whatever it had already queued.
//
//  Canceling the task that reads an `AsyncStream` does not empty the stream's buffer: the
//  loop is still handed each element in it. A lane that relied on the cancellation alone
//  could post a queued event to a webhook that had just been deleted.

import BBCore
import BBTestCore
import BBTestSupport
import Testing

@testable import BBEvents

private struct WeakLane {
  weak var lane: DeliveryLane<Int>?
}

@Suite("Delivery lane")
struct DeliveryLaneTests {

  @Test("Canceling discards what was queued behind a delivery in progress")
  func cancelDiscardsTheQueue() async throws {
    let started = Locked<[Int]>([])
    let gate = OnceContinuation<Void>()
    var lane: DeliveryLane<Int>? = DeliveryLane(capacity: 8) { element in
      started.withLock { $0.append(element) }
      // Held whether or not the task is canceled, as a connection that never answers is.
      if element == 1 { try? await gate.value() }
    }
    lane?.enqueue(1)
    lane?.enqueue(2)
    lane?.enqueue(3)
    try await waitUntil("the first delivery to start") { started.value == [1] }

    lane?.cancel()
    // The task holds the lane until its loop ends, so the lane going away is the loop ending.
    let running = WeakLane(lane: lane)
    lane = nil
    gate.resume(returning: ())
    try await waitUntil("the lane to end") { running.lane == nil }

    #expect(started.value == [1])
  }
}
