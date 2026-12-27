//  BroadcasterTests
//  A follower that stops reading holds a bounded backlog, and the bound is the right one for
//  what the stream carries.
//
//  An unbounded stream lets a stalled follower grow for as long as the process runs. Bounding
//  a stream of CHANGES by keeping only the newest would lose the others, which is why the
//  policy is declared per broadcaster and pinned here per policy.

import BBCore
import Foundation
import Testing

private struct Keys: Sendable, Equatable {
  var keys: Set<String>
}

@Suite("Broadcaster")
struct BroadcasterTests {

  @Test("A follower that read late is owed every change, merged into one")
  func coalescingKeepsEveryChange() async {
    let broadcaster = Broadcaster<Keys>(.coalescing { Keys(keys: $0.keys.union($1.keys)) })
    var follower = broadcaster.stream().makeAsyncIterator()

    broadcaster.send(Keys(keys: ["a"]))
    broadcaster.send(Keys(keys: ["b"]))
    broadcaster.send(Keys(keys: ["a", "c"]))

    #expect(await follower.next() == Keys(keys: ["a", "b", "c"]))
    // And it reads on normally afterwards.
    broadcaster.send(Keys(keys: ["d"]))
    #expect(await follower.next() == Keys(keys: ["d"]))
  }

  @Test("A whole-state stream keeps only the newest")
  func latestKeepsTheNewest() async {
    let broadcaster = Broadcaster<Int>(.latest)
    var follower = broadcaster.stream().makeAsyncIterator()
    for value in 1...5 { broadcaster.send(value) }
    #expect(await follower.next() == 5)
  }

  @Test("A stream that cannot merge keeps the newest few and reports what it lost")
  func newestReportsDrops() async {
    let lost = Locked<[Int]>([])
    let broadcaster = Broadcaster<Int>(
      .newest(3, dropped: { count in lost.withLock { $0.append(count) } }))
    var follower = broadcaster.stream().makeAsyncIterator()
    for value in 1...10 { broadcaster.send(value) }

    #expect(await follower.next() == 8)
    #expect(lost.value == [7], "reported once, when the follower caught up")
    #expect(await follower.next() == 9)
    #expect(await follower.next() == 10)
    #expect(lost.value == [7])
  }

  @Test("Every follower gets every element, and one that is waiting gets it at once")
  func fansOut() async {
    let broadcaster = Broadcaster<Int>(.newest(10, dropped: nil))
    var first = broadcaster.stream().makeAsyncIterator()
    var second = broadcaster.stream().makeAsyncIterator()
    broadcaster.send(1)
    #expect(await first.next() == 1)
    #expect(await second.next() == 1)
  }

  @Test("A released stream leaves no follower behind")
  func releasedStreamIsForgotten() {
    let broadcaster = Broadcaster<Int>(.latest)
    do {
      let stream = broadcaster.stream()
      #expect(broadcaster.hasFollowers)
      withExtendedLifetime(stream) {}
    }
    #expect(!broadcaster.hasFollowers)
  }

  @Test("Finishing ends every stream, after what it had buffered")
  func finishEnds() async {
    let broadcaster = Broadcaster<Int>(.newest(10, dropped: nil))
    var follower = broadcaster.stream().makeAsyncIterator()
    broadcaster.send(1)
    broadcaster.finish()
    #expect(broadcaster.followerCount == 0, "a finished follower is let go")
    #expect(await follower.next() == 1)
    #expect(await follower.next() == nil)

    // And a stream asked for after the finish follows anew.
    var later = broadcaster.stream().makeAsyncIterator()
    broadcaster.send(2)
    #expect(await later.next() == 2)
  }

  @Test("A stream that starts with a value reads it first, under the policy")
  func startingValue() async {
    let latest = Broadcaster<Int>(.latest)
    var seeded = latest.stream(startingWith: 1).makeAsyncIterator()
    #expect(await seeded.next() == 1)

    // A send before the first read is applied to the starting value like any backlog:
    // `.latest` keeps the newer, `.coalescing` merges, `.newest` queues behind it.
    var overtaken = latest.stream(startingWith: 1).makeAsyncIterator()
    latest.send(2)
    #expect(await overtaken.next() == 2)

    let merging = Broadcaster<Keys>(.coalescing { Keys(keys: $0.keys.union($1.keys)) })
    var merged = merging.stream(startingWith: Keys(keys: ["a"])).makeAsyncIterator()
    merging.send(Keys(keys: ["b"]))
    #expect(await merged.next() == Keys(keys: ["a", "b"]))

    let queued = Broadcaster<Int>(.newest(4, dropped: nil))
    var inOrder = queued.stream(startingWith: 1).makeAsyncIterator()
    queued.send(2)
    #expect(await inOrder.next() == 1)
    #expect(await inOrder.next() == 2)
  }

  @Test("A canceled follower ends")
  func cancellationEnds() async {
    let broadcaster = Broadcaster<Int>(.latest)
    let stream = broadcaster.stream()
    let reader = Task {
      var count = 0
      for await _ in stream { count += 1 }
      return count
    }
    reader.cancel()
    #expect(await reader.value == 0)
  }

  @Test("A canceled follower stops at once instead of draining its remaining backlog")
  func cancellationSkipsRemainingBacklog() async {
    let broadcaster = Broadcaster<Int>(.newest(10, dropped: nil))
    let stream = broadcaster.stream()
    broadcaster.send(1)
    broadcaster.send(2)
    broadcaster.send(3)

    let reader = Task {
      var received: [Int] = []
      var iterator = stream.makeAsyncIterator()
      withUnsafeCurrentTask { $0?.cancel() }
      while let value = await iterator.next() {
        received.append(value)
      }
      return received
    }
    #expect(await reader.value.isEmpty)
  }
}
