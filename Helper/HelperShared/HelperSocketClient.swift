//  HelperSocketClient
//  The helper's side of the Unix-domain socket.
//
//  Hand-rolled POSIX rather than SwiftNIO, deliberately. This code is injected into
//  Messages.app (someone else's process, which the user did not agree to have us destabilize)
//  so every dependency is one more thing that can conflict with what is already loaded
//  there, one more source of unexpected threads, and one more library whose crash is
//  attributed to Messages. A framed socket client is about two hundred lines; NIO is not
//  worth carrying across that boundary.
//
//  The same reasoning is why this target links `BBPrivateAPIContract` and nothing else.
//
//  Framing is `HelperFraming`, the contract's, which the server's handler uses too: a 4-byte
//  big-endian length, then that many bytes of JSON. One framing, because there is one
//  transport. The envelopes, the registration and the protocol version this client reports
//  are `HelperProtocol`'s, also in the contract, so the server reads them from the same
//  definition, and every frame is written with the `WireJSON` model the server reads it with.
//
//  See `docs/agents/private-api.md`.

import BBPrivateAPIContract
import Darwin
import Foundation
import os

/// Connects to the server, answers requests, and pushes events.
package final class HelperSocketClient: Sendable {

  /// How the client reports what it is doing. Injected so the helper does not decide on a
  /// logging framework inside somebody else's process.
  package typealias LogHandler = @Sendable (String) -> Void
  /// Runs one request and returns its reply payload. Injected so the SHARED socket client
  /// serves whichever helper it belongs to (the Messages dispatch or the FaceTime one)
  /// without the transport knowing either action set.
  package typealias Dispatch =
    @MainActor @Sendable (HelperProtocol.Request) async throws -> WireObject
  /// Turns a thrown error into wire text.
  package typealias DescribeError = @Sendable (any Error) -> String

  private let socketPath: String
  /// The app this helper is injected into, which its registration names.
  private let host: HelperHost
  private let log: LogHandler
  private let dispatch: Dispatch
  private let describeError: DescribeError
  /// Which observation rung this helper attached to, reported in the registration handshake.
  /// The Messages helper passes `EventObservation.rung`; the FaceTime helper reports its own.
  ///
  /// A CLOSURE, not a `String`. The Messages helper's rung is not known when the client is
  /// constructed: it is decided by `EventObservation.start()`, which runs afterwards so that
  /// events observed during startup have a client to queue on. Captured by value, the
  /// handshake would always send the initial `"none"` and the server would always warn that
  /// typing indicators were unavailable. Read at handshake time it reports what happened.
  private let eventRung: @Sendable () -> String
  /// Which contract capabilities resolved here, reported in the same handshake and read at
  /// the same moment, for the same reason (`HelperCapabilityProbe`).
  private let capabilities: @Sendable () -> [String: Bool]
  /// The reads that met a selector this macOS lacks, so far (`IMCoreRuntime.missingSelectors`).
  /// Read at handshake time like the two above; each `heartbeat` reply carries it again.
  private let missingSelectors: @Sendable () -> HelperMissingSelectorReport

  /// The socket and whether the loop should keep serving it.
  ///
  /// One lock over both, because they change together: `stop()` clears `running` and closes
  /// the descriptor, and the read loop checks one then uses the other. `write` holds the same
  /// lock for the length of a frame so two replies finishing at once cannot interleave on the
  /// wire.
  private struct Connection {
    var descriptor: Int32 = -1
    /// Bumped on every close, so a write that read the descriptor before the read loop
    /// closed it can tell that it is now stale. See `sendFrame`.
    var generation: UInt64 = 0
    var running = false
  }
  private let connection = OSAllocatedUnfairLock(initialState: Connection())

  /// Every write to the socket happens here, and nowhere else.
  ///
  /// A serial queue rather than a lock, because what needs serializing is a FRAME and the
  /// thing that must not happen is a caller waiting for one. `.utility` matches the read
  /// thread: a reply that is a few milliseconds late is invisible, and a main thread that is
  /// waiting on a socket is not.
  private let writeQueue = DispatchQueue(
    label: "com.bluebubbles.helper.socket.write", qos: .utility)
  /// A dedicated thread, not a queue.
  ///
  /// `serve()` sits in a blocking `read()` for the client's lifetime. On a DispatchQueue
  /// that permanently consumes one of the pool's threads, which in production is one
  /// thread and fine, but is a real hazard anywhere several clients exist at once: the pool
  /// runs out, and work that has nothing to do with this queue simply stops being
  /// scheduled. A thread we own has no such shared budget to exhaust.
  // `Thread` is not `Sendable`, so the lock is the unchecked flavor; the thread is only
  // ever started once and otherwise held for identity.
  private let thread = OSAllocatedUnfairLock<Thread?>(uncheckedState: nil)
  /// The longest wait between reconnects; see `runLoop()`.
  private let maximumReconnectDelay: TimeInterval = 30
  /// Ends a reconnect backoff early: `stop()` signals it, so the socket thread exits at once
  /// rather than at the end of a wait of up to thirty seconds. A signal that lands while
  /// nothing waits only shortens the next wait, which then finds the loop stopped.
  // swiftlint:disable:next dispatch_semaphore - the socket thread's backoff; no task runs on it
  private let backoffWake = DispatchSemaphore(value: 0)

  package init(
    socketPath: String,
    host: HelperHost,
    eventRung: @escaping @Sendable () -> String = { "none" },
    capabilities: @escaping @Sendable () -> [String: Bool] = { [:] },
    missingSelectors: @escaping @Sendable () -> HelperMissingSelectorReport = {
      IMCoreRuntime.missingSelectors.report
    },
    log: @escaping LogHandler = { _ in },
    dispatch: @escaping Dispatch,
    describeError: @escaping DescribeError
  ) {
    self.socketPath = socketPath
    self.host = host
    self.eventRung = eventRung
    self.capabilities = capabilities
    self.missingSelectors = missingSelectors
    self.log = log
    self.dispatch = dispatch
    self.describeError = describeError
  }

  // MARK: - Lifecycle

  package func start() {
    let started: Thread? = thread.withLockUnchecked { slot in
      guard slot == nil else { return nil }
      let thread = Thread { [weak self] in self?.runLoop() }
      thread.name = "com.bluebubbles.helper.socket"
      // Below the default: this thread spends its life blocked on a socket read, and
      // nothing about it is latency-sensitive until a frame actually arrives.
      thread.qualityOfService = .utility
      slot = thread
      return thread
    }
    started?.start()
  }

  /// Stops the read loop and drops the socket.
  ///
  /// **Nothing in the helper calls this.** The injected dylib runs for the life of the host
  /// process and has no shutdown: Messages quitting takes the loop with it. Kept because it
  /// is what a test uses to end a run, and because the day this dylib is ever unloaded it is
  /// the only way to stop the thread.
  ///
  /// The thread slot is cleared LAST, and only after the descriptor is closed, so a `start()`
  /// that follows cannot create a second reader against a live connection. Clearing it while
  /// the thread was still running is what would have done that.
  package func stop() {
    // Closing the descriptor is what unblocks the read; the loop then sees `running` is
    // false and the thread exits on its own.
    connection.withLock { state in
      state.running = false
      Self.closeSocket(in: &state)
    }
    // A loop between connections is in its backoff, not in a read; this ends that wait.
    backoffWake.signal()
    thread.withLockUnchecked { $0 = nil }
  }

  /// Installs an already-connected descriptor, for tests only.
  ///
  /// The write path is the one piece of this file that cannot be tested through the ordinary
  /// entry points: what it has to survive is a peer whose receive buffer is full and stays
  /// full, and that is a property of a real socket rather than of anything that could be
  /// injected. A `socketpair` nobody reads reproduces it exactly; this is how the test hands
  /// one over. Nothing in the shipping paths calls it, and it does not start the read loop.
  func adoptDescriptorForTesting(_ descriptor: Int32) {
    connection.withLock { state in
      state.descriptor = descriptor
      state.running = true
    }
  }

  /// Blocks until everything queued before the call has been attempted. Tests only.
  func drainWritesForTesting() {
    writeQueue.sync {}
  }

  private var isRunning: Bool { connection.withLock { $0.running } }
  private var currentDescriptor: Int32 { connection.withLock { $0.descriptor } }

  /// Closes the socket held in `state`, if any. Called with the lock held.
  private static func closeSocket(in state: inout Connection) {
    if state.descriptor >= 0 {
      // SHUT DOWN FIRST, then close. `shutdown` makes an in-flight `write` on another
      // thread fail immediately instead of continuing against a descriptor number the
      // kernel is about to hand to somebody else.
      Darwin.shutdown(state.descriptor, SHUT_RDWR)
      Darwin.close(state.descriptor)
      state.descriptor = -1
      state.generation &+= 1
    }
  }

  /// Connect, serve, and reconnect forever.
  ///
  /// Runs on a dedicated queue, never on Messages.app's main thread: blocking that would
  /// freeze the user's UI, which is a far worse failure than the helper being late.
  private func runLoop() {
    connection.withLock { $0.running = true }
    // Reconnect backoff. The server restarting is normal, not an error: the helper simply
    // waits for it to come back rather than requiring Messages to be relaunched. A local,
    // because only this loop, on the socket thread, reads or writes it.
    var reconnectDelay: TimeInterval = 1
    while isRunning {
      if connect() {
        reconnectDelay = 1
        announce()
        serve()
      }
      guard isRunning else { return }
      // A wait with a deadline on the client's own thread, which no task runs on, so
      // nothing in the cooperative pool is parked by it; `stop()` ends it early.
      _ = backoffWake.wait(timeout: .now() + reconnectDelay)
      reconnectDelay = min(reconnectDelay * 2, maximumReconnectDelay)
    }
  }

  /// Connects to the server's Unix socket inside Messages' container.
  ///
  /// ONE transport, with no loopback TCP fallback. The sandbox refuses Unix sockets OUTSIDE
  /// the container, not Unix sockets as such, which is why the socket lives inside it; see
  /// `SocketLocation`.
  ///
  /// Having no TCP path is what makes the connection verifiable: a Unix socket carries the
  /// peer's audit token, so the server can confirm this really is Messages. Loopback TCP
  /// cannot: any local process could connect to it and drive the Private API.
  private func connect() -> Bool {
    connectUnixSocket()
  }

  private func connectUnixSocket() -> Bool {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else {
      log("Could not create a socket: \(String(cString: strerror(errno))) (\(errno))")
      return false
    }

    // SO_NOSIGPIPE, and this is not optional.
    //
    // Writing to a socket whose peer has closed raises SIGPIPE, whose default
    // disposition TERMINATES THE PROCESS. This code runs inside Messages.app, so the
    // default would mean: the user restarts the BlueBubbles server, the helper's next
    // write lands on a closed socket, and Messages dies, with no crash report anyone
    // would connect to us.
    //
    // With this set, the write returns EPIPE instead and the reconnect loop handles it,
    // which is what the loop is for. macOS has no MSG_NOSIGNAL; this is the equivalent.
    var noSignal: Int32 = 1
    setsockopt(
      fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size)
    )

    // SO_SNDTIMEO, so a peer that stops reading cannot park a write forever.
    //
    // Writes run on `writeQueue`, not the main thread, so this is not what keeps Messages
    // responsive. It is what stops the helper's outbound path from wedging permanently
    // against a server that is up, connected and not draining:
    // without it that write blocks until the process ends, every later frame queues behind
    // it, and the helper goes silent while looking perfectly healthy.
    //
    // Ten seconds is far longer than any real write to a local socket and far shorter than
    // "never". An expiry surfaces as EAGAIN, which `sendFrame` treats as a dead connection.
    var sendTimeout = timeval(tv_sec: 10, tv_usec: 0)
    setsockopt(
      fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size)
    )

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(socketPath.utf8)
    // sun_path is a fixed 104-byte buffer; a longer path would be silently truncated into
    // a different socket, so it is refused instead.
    let capacity = MemoryLayout.size(ofValue: address.sun_path)
    guard pathBytes.count < capacity else {
      // The length, not the path: the path is inside the user's home directory.
      log("Socket path is \(pathBytes.count) bytes; sockaddr_un holds \(capacity - 1)")
      close(fd)
      return false
    }
    withUnsafeMutableBytes(of: &address.sun_path) { buffer in
      buffer.copyBytes(from: pathBytes)
    }

    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.connect(fd, $0, size)
      }
    }
    guard result == 0 else {
      // The reason, not just the failure. Every one of these means something
      // different and only errno distinguishes them:
      //
      //   ENOENT  the server is not running, or is listening somewhere else (the
      //           ordinary case, and the reason the loop retries)
      //   EPERM   the SANDBOX refused it. Messages.app is sandboxed, so a socket
      //           outside its container is subject to the app sandbox's file rules
      //   ECONNREFUSED  the socket file exists but nothing is accepting on it, which
      //           is a stale file left by a server that did not clean up
      //
      // Without the errno, an injected, correctly-mapped helper looks identical to one
      // that never loaded.
      let reason = String(cString: strerror(errno))
      log("Could not connect to the server socket: \(reason) (errno \(errno))")
      close(fd)
      return false
    }

    connection.withLock { $0.descriptor = fd }
    log("Connected to the BlueBubbles server over the Unix socket")
    return true
  }

  private func closeConnection() {
    connection.withLock { Self.closeSocket(in: &$0) }
  }

  /// Registration. The server treats this as proof the injection actually took: nothing
  /// else tells it, because dyld declining the library still leaves Messages running.
  private func announce() {
    // `events` reports which observation rung attached, and it is carried here rather
    // than logged because os_log from an injected dylib inside a sandboxed host does not
    // reliably reach `log show`; measured. The registration handshake is the one channel
    // proven to work, so the capability rides along with it.
    //
    // This is capability reporting, not diagnostics: the server can now say "typing
    // indicators are unavailable on this macOS" instead of a user discovering it.
    emit(
      .registration(
        HelperRegistration(
          host: host, eventRung: eventRung(), capabilities: capabilities(),
          missingSelectors: missingSelectors())))
  }

  // MARK: - Reading

  private func serve() {
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    // Grows until a complete frame is available. One per connection, so a partial frame the
    // last connection left behind cannot prefix the first one of this, and a local, because
    // only this loop touches it.
    var inbound = HelperFraming.Decoder()
    while isRunning {
      let descriptor = currentDescriptor
      guard descriptor >= 0 else { return }
      let count = read(descriptor, &buffer, buffer.count)
      guard count > 0 else {
        // 0 is a clean close; negative is an error. Either way the connection is
        // finished and the outer loop will reconnect.
        log(count == 0 ? "Server closed the connection" : "Socket read failed")
        closeConnection()
        return
      }
      inbound.append(buffer[0..<count])
      drainFrames(&inbound)
    }
  }

  private func drainFrames(_ inbound: inout HelperFraming.Decoder) {
    do {
      while let frame = try inbound.next() {
        handle(frame: frame)
      }
    } catch {
      log("Server announced an oversized frame; dropping the connection")
      closeConnection()
    }
  }

  private func handle(frame: Data) {
    guard let request = try? JSONDecoder().decode(HelperProtocol.Request.self, from: frame) else {
      log("Undecodable request frame")
      return
    }

    // Dispatched onto a task so a slow action does not stall the read loop behind it.
    // The server correlates by transaction id, so replies may come back out of order.
    Task { [weak self] in
      guard let self else { return }
      await self.perform(request)
    }
  }

  /// `@MainActor`, because the dispatch it wraps has to be.
  ///
  /// `write` does not touch the socket: it builds the frame and hands it to `writeQueue`, so
  /// nothing here waits on the peer. That is deliberate. "The frames are small local-socket
  /// writes, so holding main for one is not a stall the user could perceive" is sound
  /// reasoning about a reader that keeps reading and no reasoning at all about one that
  /// stops: a write from here to a server that stops draining freezes Messages.
  @MainActor
  private func perform(_ request: HelperProtocol.Request) async {
    guard let transactionId = request.transactionId else {
      // Fire-and-forget. Still executed; there is simply nobody waiting.
      _ = try? await dispatch(request)
      return
    }

    do {
      write(.reply(.success(transactionId, data: try await dispatch(request))))
    } catch {
      write(failure: error, to: transactionId)
    }
  }

  /// Answers `transactionId` with `error`.
  private func write(failure error: any Error, to transactionId: String) {
    write(
      .reply(
        .failure(
          transactionId, PrivateAPIError.wireFailure(of: error, describedBy: describeError))))
  }

  // MARK: - Writing

  /// Queues one frame. **Returns without touching the socket.**
  ///
  /// THE CALLER IS OFTEN MESSAGES.APP'S MAIN THREAD, and that is what shapes this. `perform`
  /// is `@MainActor` because the dispatch it wraps has to be. Writing the reply from there,
  /// as a blocking `write()` loop inside `connection`'s unfair lock on a socket that is never
  /// set non-blocking, means a server that stops draining (a stalled consumer, a suspended
  /// process, a full send buffer) blocks Messages' main thread inside a spin-adjacent lock:
  /// a frozen UI for the user, a priority inversion by construction, and a `stop()` that
  /// deadlocks on the same lock. "Local-socket writes are small" is true right up until the
  /// reader stops reading, which is the case worth designing for.
  ///
  /// So the frame is built on the caller's thread, which costs a serialization and no syscall,
  /// and handed to a serial queue that owns every write. Serialization of the QUEUE is what
  /// keeps two frames from interleaving on the wire, so the lock does not have to span a
  /// syscall to do it. Ordering is preserved: a serial queue is FIFO, so a reply queued after
  /// the registration handshake still goes out after it.
  ///
  /// A reply whose payload JSON cannot hold (a `WireJSON.number` built by hand from a NaN)
  /// fails its transaction instead, so the server hears about it at once rather than waiting
  /// out its budget; a frame too large to send does the same. Either is a Swift error here,
  /// never an exception raised inside Messages.
  func write(_ message: HelperProtocol.Frame) {
    let frame: Data
    do {
      frame = try HelperFraming.frame(try message.body())
    } catch {
      // A failure reply is strings alone and can always be sent, so this cannot recurse
      // more than once.
      guard case .reply(let reply) = message, reply.failure == nil else {
        log("Dropped a frame that could not be encoded")
        return
      }
      write(
        failure: PrivateAPIError.protocolMismatch("the helper produced a reply it cannot send"),
        to: reply.transactionId)
      return
    }
    writeQueue.async { [weak self] in self?.sendFrame(frame) }
  }

  /// Writes one whole frame. Only ever runs on `writeQueue`.
  ///
  /// The descriptor is read under the lock and the write happens OUTSIDE it. Holding a lock
  /// across a blocking syscall is what made `stop()` able to deadlock against a write, and
  /// the lock was only ever protecting frame boundaries, which the serial queue now does.
  ///
  /// **That leaves a window, and the GENERATION is what closes it.** Between reading the
  /// descriptor and writing to it, the read loop can close the connection; a descriptor
  /// number is reused, so if Messages.app opens any file in between, the rest of this frame
  /// lands in an unrelated descriptor inside the host process. Low probability, bad
  /// consequence. The loop re-checks the generation between chunks and abandons the frame
  /// the moment the connection it belongs to is gone, and `closeSocket` now shuts the socket
  /// down before closing it so an in-flight write fails rather than continuing.
  private func sendFrame(_ bytes: Data) {
    let (descriptor, generation) = connection.withLock { ($0.descriptor, $0.generation) }
    guard descriptor >= 0 else { return }

    bytes.withUnsafeBytes { raw in
      guard let base = raw.baseAddress else { return }
      var offset = 0
      // A single write() can be partial on a stream socket; looping is not optional.
      while offset < raw.count {
        let written = Darwin.write(descriptor, base.advanced(by: offset), raw.count - offset)
        if written > 0 {
          offset += written
          // The connection this frame belongs to may have been closed and its descriptor
          // number reused while we were in `write`. Abandoning a half-written frame is
          // already the behavior for a stalled peer below, and for the same reason: half
          // a frame on the wire is unparseable either way.
          guard connection.withLock({ $0.generation }) == generation else { return }
          continue
        }
        // EINTR is a signal arriving mid-write, not a failure: retry the same chunk.
        if written < 0 && errno == EINTR { continue }
        // A send timeout (see `SO_SNDTIMEO` in `connectUnixSocket`) surfaces as EAGAIN.
        // The peer is not draining, so the frame is abandoned and the connection is left
        // to the read loop, which sees the same condition and reconnects. Abandoning is
        // correct: half a frame on the wire is unparseable, and the server's decoder
        // drops what it cannot frame.
        if written < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
          log("Timed out writing to the server; abandoning a frame and reconnecting")
          connection.withLock { state in Self.closeSocket(in: &state) }
          return
        }
        // EPIPE or any other write failure: the connection is finished. The read loop
        // will see the same thing and reconnect; there is nothing useful to do with a
        // partially-written frame except abandon it.
        return
      }
    }
  }

  /// Pushes an unsolicited event to the server.
  package func emit(_ event: HelperEvent) {
    write(.announcing(event))
  }
}
