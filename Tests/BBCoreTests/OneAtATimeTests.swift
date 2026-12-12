//  OneAtATimeTests
//  `OneAtATime` runs its operations in turn, on the caller's isolation.

import BBCore
import Foundation
import Testing

@Suite("One at a time")
struct OneAtATimeTests {

  @Test("Operations never overlap, and run in the order they arrive")
  func serializes() async throws {
    let turns = OneAtATime()
    let log = Locked<[String]>([])
    let running = Locked(0)
    let overlapped = Locked(false)

    let first = Task {
      try await turns.run {
        running.withLock { $0 += 1 }
        log.withLock { $0.append("first in") }
        try await Task.sleep(for: .milliseconds(100))
        if running.value > 1 { overlapped.withLock { $0 = true } }
        log.withLock { $0.append("first out") }
        running.withLock { $0 -= 1 }
      }
    }
    // Queued behind the first, which has had time to claim the turn.
    try await Task.sleep(for: .milliseconds(20))
    let second = Task {
      try await turns.run {
        running.withLock { $0 += 1 }
        log.withLock { $0.append("second in") }
        running.withLock { $0 -= 1 }
      }
    }
    try await first.value
    try await second.value

    #expect(!overlapped.value)
    #expect(log.value == ["first in", "first out", "second in"])
  }

  @Test("A waiter canceled in the queue leaves, and the next one still gets its turn")
  func canceledWaiterIsSkipped() async throws {
    let turns = OneAtATime()
    let ran = Locked<[String]>([])
    // The first holds its turn until the cancel has been issued, not for a fixed time: on a
    // slow machine a timed hold ran out first, and the waiter it was meant to strand ran.
    // Waiting or not yet waiting, a canceled caller leaves without running, so the sleeps
    // below only spread the arrivals; nothing asserted depends on them.
    let (release, releaseFirst) = AsyncStream<Void>.makeStream()

    let first = Task {
      try await turns.run {
        for await _ in release { break }
      }
    }
    try await Task.sleep(for: .milliseconds(20))
    let canceled = Task {
      try await turns.run { ran.withLock { $0.append("canceled") } }
    }
    try await Task.sleep(for: .milliseconds(20))
    let third = Task {
      try await turns.run { ran.withLock { $0.append("third") } }
    }
    try await Task.sleep(for: .milliseconds(20))
    canceled.cancel()

    await #expect(throws: CancellationError.self) { try await canceled.value }
    releaseFirst.finish()
    try await first.value
    try await withTimeout(.seconds(5)) { try await third.value }
    #expect(ran.value == ["third"])
  }

  /// The write lane's case: an actor whose operation reads its own state, suspends, and writes
  /// back. Overlapped, the second read would see the first write's value before it landed.
  @Test("An actor's operation holds its turn across its own suspensions")
  func holdsAcrossSuspensions() async throws {
    actor Counter {
      let lane = OneAtATime()
      private(set) var value = 0
      func increment() async throws {
        try await lane.run {
          let read = value
          await Task.yield()
          value = read + 1
        }
      }
    }
    let counter = Counter()
    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<50 { group.addTask { try await counter.increment() } }
      try await group.waitForAll()
    }
    #expect(await counter.value == 50)
  }
}
