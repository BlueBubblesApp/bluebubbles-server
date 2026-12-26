//  SocketWriteBlockingTests
//  A server that stops reading must not stop Messages.
//
//  The helper is injected into Messages.app, and `HelperSocketClient.perform` is `@MainActor`
//  because the dispatch it wraps has to be. Replies were therefore written from the main
//  thread with a blocking `write()` loop, held inside an unfair lock, on a socket never set
//  non-blocking. Once the peer's receive buffer filled, that call did not return: the user's
//  Messages froze, and `stop()` deadlocked against the same lock.
//
//  The property under test is the one that matters to the user, and it is not "writes
//  succeed". It is that the CALLER IS RELEASED even when the peer never reads a byte.
//
//  This drives a real socketpair rather than a mock, because the thing being tested is what
//  the kernel does when a send buffer fills, which no mock reproduces.

import Darwin
import Foundation
import Testing

@testable import BBPrivateAPIContract
@testable import HelperShared

@Suite("Socket write blocking")
struct SocketWriteBlockingTests {

  /// The send timeout on the peer that proves the hazard: a blocking write to a full socket
  /// returns after this long, which is short so that proof costs half a second.
  private static let hazardTimeoutMilliseconds = 500
  private static var hazardTimeout: Duration { .milliseconds(hazardTimeoutMilliseconds) }

  /// The send timeout on the peer the client writes to, which is what one blocked write
  /// COSTS there.
  ///
  /// Long on purpose. The property is that the caller is released while the peer has read
  /// nothing, and a blocking write cannot be released before the peer reads or the timeout
  /// passes. With the timeout this long, "returned before a quarter of it" separates the two
  /// outcomes by seconds rather than by a margin a loaded machine can eat: a parallel run
  /// once measured an enqueue at 1.34 s, and a blocked write here costs twenty. The length
  /// costs a test nothing: the fill does not wait on it, and the writer behind the client is
  /// released when the peer shuts its socket down at the end of the test.
  private static let clientTimeoutMilliseconds = 20_000
  private static var blockedWriteCost: Duration { .milliseconds(clientTimeoutMilliseconds) }

  /// A connected pair where NOTHING reads the far end, so its buffer fills and stays full.
  private final class DeafPeer: @unchecked Sendable {
    let ours: Int32
    let theirs: Int32

    init(
      sendTimeoutMilliseconds milliseconds: Int = SocketWriteBlockingTests
        .clientTimeoutMilliseconds
    ) {
      var pair: [Int32] = [0, 0]
      let result = socketpair(AF_UNIX, SOCK_STREAM, 0, &pair)
      precondition(result == 0, "socketpair failed: \(errno)")
      ours = pair[0]
      theirs = pair[1]
      // Matches what the helper sets, so a full buffer surfaces as a timeout rather than
      // killing the test process with SIGPIPE.
      var noSignal: Int32 = 1
      setsockopt(ours, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
      var timeout = timeval(
        tv_sec: milliseconds / 1000, tv_usec: Int32(milliseconds % 1000) * 1000)
      setsockopt(ours, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Fills the pipe so the next write cannot complete. Returns how many bytes it took.
    ///
    /// Without waiting: a blocking write here would end the fill by sitting out the whole
    /// send timeout, before the test had started. The descriptor is made non-blocking for the
    /// fill and restored after, because `MSG_DONTWAIT` alone is not enough on Darwin: with a
    /// send timeout set, the last partial send of the fill was measured waiting it out.
    func fill() -> Int {
      let flags = fcntl(ours, F_GETFL)
      _ = fcntl(ours, F_SETFL, flags | O_NONBLOCK)
      defer { _ = fcntl(ours, F_SETFL, flags) }
      var total = 0
      let chunk = [UInt8](repeating: 0xAB, count: 64 * 1024)
      // Bounded so a kernel with a very large buffer cannot spin here forever.
      for _ in 0..<512 {
        let written = chunk.withUnsafeBytes {
          Darwin.send(ours, $0.baseAddress!, $0.count, MSG_DONTWAIT)
        }
        if written <= 0 { break }
        total += written
        if written < chunk.count { break }
      }
      return total
    }

    /// Shut down before closing, so a send the client's writer still has blocked on ours
    /// fails now rather than sitting out the long send timeout after the test has ended.
    deinit {
      Darwin.shutdown(ours, SHUT_RDWR)
      Darwin.close(theirs)
      Darwin.close(ours)
    }
  }

  @Test("A blocking write on a full socket does block, which is the hazard")
  func theHazardIsReal() {
    // Establishes the premise the fix exists for, rather than asserting it in a comment. If
    // this ever stops blocking, the rest of this suite is testing nothing.
    let peer = DeafPeer(sendTimeoutMilliseconds: Self.hazardTimeoutMilliseconds)
    let filled = peer.fill()
    #expect(filled > 0, "the pipe should have accepted something before filling")

    let started = ContinuousClock.now
    let chunk = [UInt8](repeating: 0xCD, count: 64 * 1024)
    let written = chunk.withUnsafeBytes { Darwin.write(peer.ours, $0.baseAddress!, $0.count) }
    let elapsed = ContinuousClock.now - started

    // It did not complete, and it consumed the send timeout doing so.
    #expect(written < 0, "a write to a full socket should not succeed")
    #expect(errno == EAGAIN || errno == EWOULDBLOCK, "expected a send timeout, got \(errno)")
    #expect(
      elapsed > Self.hazardTimeout / 2, "the write returned too quickly to have blocked")
  }

  @Test("The main thread is released even though the peer never reads")
  func mainThreadIsNotBlocked() async throws {
    let peer = DeafPeer()
    _ = peer.fill()

    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    client.adoptDescriptorForTesting(peer.ours)

    // A frame far larger than whatever room is left, so it cannot be absorbed.
    let payload = String(repeating: "x", count: 256 * 1024)

    // Timed INSIDE the hop, because getting onto the main actor is not the property: on a
    // busy machine that await is scheduling latency, and measured from outside it landed
    // on the same side of the bound as a blocked write would.
    let elapsed = await MainActor.run { () -> Duration in
      let started = ContinuousClock.now
      // The call under test, on the main actor. A write that blocks on the syscall does not
      // return until the peer reads, and the peer never reads.
      client.write(.event(name: "probe", fields: ["text": .string(payload)]))
      return ContinuousClock.now - started
    }

    #expect(
      elapsed < Self.blockedWriteCost / 4,
      "write() blocked the main thread for \(elapsed); it must hand off and return"
    )
  }

  @Test("Many queued writes still do not block the caller")
  func repeatedWritesDoNotBlock() async {
    let peer = DeafPeer()
    _ = peer.fill()

    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    client.adoptDescriptorForTesting(peer.ours)

    let elapsed = await MainActor.run { () -> Duration in
      let started = ContinuousClock.now
      for index in 0..<200 {
        client.write(.event(name: "event-\(index)", fields: [:]))
      }
      return ContinuousClock.now - started
    }

    // Two hundred frames against a peer that reads none of them. Queueing is O(1) per frame,
    // so the caller's cost is serialization and nothing else — and a single blocked write
    // among them would already exceed this on its own.
    #expect(elapsed < Self.blockedWriteCost / 4, "queueing 200 frames took \(elapsed)")
  }

  @Test("Frames are not interleaved when written concurrently")
  func framesStayWhole() async throws {
    // The serial queue guarantees this without a lock spanning the syscall, and a frame
    // split down the middle is unparseable, so it is worth pinning.
    var pair: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer {
      Darwin.close(pair[0])
      Darwin.close(pair[1])
    }

    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    client.adoptDescriptorForTesting(pair[0])

    let count = 50
    await withTaskGroup(of: Void.self) { group in
      for index in 0..<count {
        group.addTask { client.write(.event(name: "frame-\(index)", fields: [:])) }
      }
      await group.waitForAll()
    }
    client.drainWritesForTesting()

    // Read them back and check each length prefix lines up with a whole JSON body. An
    // interleaved write shows up here as a frame whose declared length runs past the next
    // frame's start.
    var received = Data()
    var buffer = [UInt8](repeating: 0, count: 64 * 1024)
    var deadline = 200
    while deadline > 0 {
      let read = buffer.withUnsafeMutableBytes {
        Darwin.recv(pair[1], $0.baseAddress!, $0.count, MSG_DONTWAIT)
      }
      if read > 0 {
        received.append(contentsOf: buffer[0..<read])
      } else {
        try? await Task.sleep(for: .milliseconds(10))
        deadline -= 1
        if received.count > 0 && read < 0 && errno == EAGAIN { break }
      }
    }

    var frames = 0
    var cursor = received.startIndex
    while received.distance(from: cursor, to: received.endIndex) >= 4 {
      let length =
        (Int(received[cursor]) << 24) | (Int(received[received.index(cursor, offsetBy: 1)]) << 16)
        | (Int(received[received.index(cursor, offsetBy: 2)]) << 8)
        | Int(received[received.index(cursor, offsetBy: 3)])
      let bodyStart = received.index(cursor, offsetBy: 4)
      guard length > 0, received.distance(from: bodyStart, to: received.endIndex) >= length else {
        break
      }
      let body = received[bodyStart..<received.index(bodyStart, offsetBy: length)]
      let decoded = try? JSONSerialization.jsonObject(with: Data(body))
      #expect(decoded != nil, "frame \(frames) did not decode; frames were interleaved")
      frames += 1
      cursor = received.index(bodyStart, offsetBy: length)
    }
    #expect(frames == count, "expected \(count) whole frames, parsed \(frames)")
  }

  /// JSON has no form for NaN or infinity, and a measured `Double` (a FindMy coordinate) can
  /// be either. A payload built through `WireObject` drops one at construction, so the
  /// encoder never meets it.
  @Test("A non-finite number is dropped when the payload is built")
  func nonFiniteIsDroppedAtConstruction() throws {
    let reply: WireObject = [.latitude: Double.nan, .longitude: -Double.infinity, .label: "x"]
    #expect(reply.fields.keys.sorted() == [WireKey.label.rawValue])
    let list: WireObject = [.urls: [1.5, Double.nan, 2.5]]
    #expect(list[.urls] == .array([.number(1.5), .number(2.5)]))
  }

  /// A `WireJSON.number` built by hand from a NaN does reach the encoder, which throws a
  /// Swift error for it; `JSONSerialization` raised an Objective-C exception for the same
  /// value, which nothing could catch, on Messages' main thread. The reply that cannot be
  /// sent fails its transaction, so the server hears about it at once.
  @Test("A reply JSON cannot hold fails its transaction instead of raising")
  func unencodableReplyFailsItsTransaction() async throws {
    var pair: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
    defer {
      Darwin.close(pair[0])
      Darwin.close(pair[1])
    }
    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    client.adoptDescriptorForTesting(pair[0])

    let poisoned: WireObject = [.latitude: WireJSON.number(.nan)]
    await MainActor.run { client.write(.reply(.success("t-1", data: poisoned))) }
    client.drainWritesForTesting()

    // Every write has been attempted (`drainWritesForTesting`), so the frame is already in
    // the socket's buffer and a blocking read returns it at once.
    var decoder = HelperFraming.Decoder()
    var buffer = [UInt8](repeating: 0, count: 4096)
    var frame: Data?
    while frame == nil {
      let read = buffer.withUnsafeMutableBytes {
        Darwin.recv(pair[1], $0.baseAddress!, $0.count, 0)
      }
      guard read > 0 else { break }
      decoder.append(buffer[0..<read])
      frame = try decoder.next()
    }
    let message = try HelperProtocol.Frame(frame: try #require(frame))
    guard case .reply(let reply) = message else {
      Issue.record("expected a reply, got \(message)")
      return
    }
    #expect(reply.transactionId == "t-1")
    #expect(reply.data == nil)
    #expect(reply.failure?.code == PrivateAPIError.WireCode.protocolMismatch.rawValue)
  }

  @Test("A frame tagged for an earlier connection is never written to a reconnected socket")
  func staleGenerationFrameIsDropped() async throws {
    var first: [Int32] = [0, 0]
    var second: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &first) == 0)
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &second) == 0)
    defer {
      Darwin.close(first[1])
      Darwin.close(second[1])
    }

    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    defer { client.stop() }

    let firstGeneration = client.adoptDescriptorForTesting(first[0])
    let secondGeneration = client.adoptDescriptorForTesting(second[0])

    client.write(
      .event(name: "stale-event", fields: [:]), forGeneration: firstGeneration)
    client.write(
      .event(name: "fresh-event", fields: [:]), forGeneration: secondGeneration)
    client.drainWritesForTesting()

    var decoder = HelperFraming.Decoder()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let read = buffer.withUnsafeMutableBytes {
      Darwin.recv(second[1], $0.baseAddress!, $0.count, MSG_DONTWAIT)
    }
    #expect(read > 0)
    decoder.append(buffer[0..<read])
    let firstFrame = try #require(try decoder.next())
    let decoded = try HelperProtocol.Frame(frame: firstFrame)
    guard case .event(let name, _) = decoded else {
      Issue.record("expected an event frame, got \(decoded)")
      return
    }
    #expect(name == "fresh-event")
    #expect(try decoder.next() == nil)
  }

  @Test("A send timeout on an old connection does not tear down a newer connection")
  func sendTimeoutDoesNotCloseNewerGeneration() async throws {
    let stalled = DeafPeer(sendTimeoutMilliseconds: 250)
    _ = stalled.fill()
    let stalledFD = Darwin.dup(stalled.ours)
    #expect(stalledFD >= 0)

    var fresh: [Int32] = [0, 0]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fresh) == 0)
    defer { Darwin.close(fresh[1]) }

    let client = HelperSocketClient(
      socketPath: "/nonexistent/never-connected.sock",
      host: .messages,
      dispatch: { _ in [:] },
      describeError: { String(describing: $0) }
    )
    defer { client.stop() }

    let oldGeneration = client.adoptDescriptorForTesting(stalledFD)
    let bigPayload = String(repeating: "z", count: 256 * 1024)
    client.write(.event(name: "stalled", fields: ["text": .string(bigPayload)]))
    // Wait until `writeQueue` has entered `Darwin.write` on the stalled descriptor, then
    // install a fresh connection while the old write is still blocked.
    let deadline = ContinuousClock.now + .seconds(2)
    while client.activeIOCountForTesting(forGeneration: oldGeneration) == 0,
      ContinuousClock.now < deadline
    {
      sched_yield()
    }
    #expect(client.activeIOCountForTesting(forGeneration: oldGeneration) > 0)
    let newGeneration = client.adoptDescriptorForTesting(fresh[0])
    #expect(newGeneration != oldGeneration)

    // Let the old write finish timing out or unblocking from `shutdown`; it must leave
    // `newGeneration` intact and release the old draining descriptor cleanly.
    client.drainWritesForTesting()
    #expect(client.isGenerationActiveForTesting(newGeneration))
    #expect(client.drainingDescriptorCountForTesting == 0)

    client.write(.event(name: "alive", fields: [:]), forGeneration: newGeneration)
    client.drainWritesForTesting()
    var buffer = [UInt8](repeating: 0, count: 4096)
    let read = buffer.withUnsafeMutableBytes {
      Darwin.recv(fresh[1], $0.baseAddress!, $0.count, MSG_DONTWAIT)
    }
    #expect(read > 0)
  }
}
