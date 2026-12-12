//  PreferenceWriterTests
//  A preference written back from a `didSet` lands in the order it was chosen.
//
//  If each change started a task of its own, two writes racing to the store would not be
//  promised to land in order: Basic, Advanced, Basic could leave Advanced stored.

import BBTestSupport
import BlueBubblesAppCore
import Testing

@Suite("Preference writer")
@MainActor
struct PreferenceWriterTests {

  @Test("The last value set is the last value written, and nothing in between is")
  func lastWins() async throws {
    let writer = PreferenceWriter<String>()
    var written: [String] = []
    let write: @MainActor (String) async -> Void = { value in
      // Long enough that the later changes arrive while this one is in flight.
      try? await Task.sleep(for: .milliseconds(20))
      written.append(value)
    }
    writer.submit("basic", write: write)
    writer.submit("advanced", write: write)
    writer.submit("basic-again", write: write)
    try await waitUntil("the writer to finish", timeout: .seconds(2)) { writer.isIdle }
    #expect(written.last == "basic-again")
    #expect(!written.contains("advanced"), "a value replaced while waiting was still written")
  }

  /// What a model's `detach()` awaits: once it returns, the last value submitted has landed,
  /// and nothing submitted before it lands after.
  @Test("Settling waits for the last value submitted to be written")
  func settledWaitsForTheLastWrite() async {
    let writer = PreferenceWriter<Bool>()
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let (release, releaseFirst) = AsyncStream<Void>.makeStream()
    var written: [Bool] = []
    writer.submit(true) { value in
      didStart.yield()
      for await _ in release { break }
      written.append(value)
    }
    // Submitted while the first is IN FLIGHT, so it waits behind it rather than replacing it.
    for await _ in started { break }
    writer.submit(false) { written.append($0) }
    releaseFirst.yield()

    await writer.settled()

    #expect(written == [true, false])
    #expect(writer.isIdle)
  }

  @Test("Writes never overlap")
  func oneAtATime() async throws {
    let writer = PreferenceWriter<Int>()
    var inFlight = 0
    var most = 0
    let write: @MainActor (Int) async -> Void = { _ in
      inFlight += 1
      most = max(most, inFlight)
      try? await Task.sleep(for: .milliseconds(10))
      inFlight -= 1
    }
    for value in 0..<5 {
      writer.submit(value, write: write)
      try? await Task.sleep(for: .milliseconds(3))
    }
    try await waitUntil("the writer to finish", timeout: .seconds(2)) { writer.isIdle }
    #expect(most == 1)
  }
}
