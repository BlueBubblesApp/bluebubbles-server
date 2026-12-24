//  OwnThreadTests
//  Blocking work run through `onOwnThread` holds no cooperative thread.
//
//  The failure `onOwnThread` prevents is a starved pool: an address-book pass held one of
//  two cooperative threads on a two-core Mac for tens of seconds, and everything else queued
//  behind it. The test that matters blocks MORE threads than the pool has and checks that an
//  unrelated task still runs. Run on the pool instead, it does not fail: it stalls, because the
//  poll and the deadline need a pool thread too, so a regression shows as a suite that hangs.

import BBCore
import Foundation
import Testing

@Suite("Work on a thread of its own")
struct OwnThreadTests {

  @Test("More blocked calls than the pool has threads still leave the pool free")
  func blockedCallsDoNotStarveThePool() async throws {
    let gate = DispatchSemaphore(value: 0)
    let blockers = ProcessInfo.processInfo.activeProcessorCount + 2
    let entered = Locked(0)

    let held = (0..<blockers).map { _ in
      Task {
        try await onOwnThread { _ in
          entered.withLock { $0 += 1 }
          gate.wait()
        }
      }
    }
    defer {
      for _ in 0..<blockers { gate.signal() }
    }

    // Every blocker is parked on its thread before the unrelated work is asked for.
    let allIn = try await poll(.every(.milliseconds(10), attempts: 300)) { _ in
      entered.value == blockers ? true : nil
    }
    #expect(allIn == true)

    let ran = try await withTimeout(.seconds(5)) {
      await Task.detached { 42 }.value
    }
    #expect(ran == 42)

    for _ in 0..<blockers { gate.signal() }
    for task in held { try await task.value }
  }

  @Test("It answers with what the body returns and throws what it throws")
  func returnsAndThrows() async throws {
    struct Refused: Error {}
    #expect(try await onOwnThread { _ in "done" } == "done")
    await #expect(throws: Refused.self) {
      try await onOwnThread { _ -> Int in throw Refused() }
    }
  }

  /// The caller waits for the body even when canceled, because the body owns the clean-up.
  @Test("Canceling the caller raises the flag and still waits for the body")
  func cancellationRaisesTheFlag() async throws {
    let started = DispatchSemaphore(value: 0)
    let finished = Locked(false)

    let task = Task {
      try await onOwnThread { isCanceled -> Bool in
        started.signal()
        while !isCanceled() { Thread.sleep(forTimeInterval: 0.005) }
        finished.withLock { $0 = true }
        return true
      }
    }
    await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in
      DispatchQueue.global().async {
        started.wait()
        resume.resume()
      }
    }
    task.cancel()

    let sawFlag = try await withTimeout(.seconds(5)) { try await task.value }
    #expect(sawFlag)
    // Returned only once the body had: nothing is left running unseen.
    #expect(finished.value)
  }
}
