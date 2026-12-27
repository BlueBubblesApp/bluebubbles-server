//  SocketTransport
//  The Swift helper's transport: a Unix-domain socket with peer identity verification.
//
//  Why not loopback TCP
//  --------------------
//  A TCP listener on a port derived from the uid accepts anything that connects to it. Any
//  local process (any sandboxed app, any script) can connect and drive the Private
//  API, which means sending messages as the user. It also has to do uid-to-port arithmetic to
//  avoid collisions between accounts, and it can provoke a firewall prompt.
//
//  A Unix-domain socket inside the target app's container fixes reachability: it is reachable
//  only by processes that can traverse that path, which is this user. That is necessary and
//  not sufficient, because "this user" also covers every app the user runs. (The directory's
//  mode is whatever `createDirectory` and the umask produce; nothing here chmods it to `0700`,
//  and the identity check below is what the security actually rests on.) So the peer is
//  identified:
//
//    1. `getsockopt(SOL_LOCAL, LOCAL_PEERTOKEN)` gives the connecting process's AUDIT TOKEN,
//       recorded by the kernel at connect time.
//    2. `SecCodeCopyGuestWithAttributes` turns that token into a code object.
//    3. `SecCodeCheckValidity` checks it against a designated requirement.
//
//  Step 1 is the load-bearing one, and it is an audit token rather than `LOCAL_PEERPID` on
//  purpose: a pid the peer *claims* is worthless, and even a kernel-supplied pid can be
//  reused after exit, so a pid read now and resolved a moment later can name a different
//  process. The audit token carries a pidversion that makes that substitution detectable.
//  See `peerIdentity(of:)` in `SocketTransport+Accepting.swift`, which is where this is
//  actually done.
//
//  Framing is a 4-byte big-endian length prefix rather than newlines. Both sides are ours, so
//  there is no reason to keep a delimiter the payload has to avoid.
//
//  The type is split by concern, one extension file each: `+Lifecycle` binds and tears down
//  the listeners, `+Accepting` identifies the peer, `+Connections` keeps the bookkeeping,
//  `+Sending` routes and correlates requests, `+Receiving` frames and decodes what the
//  helper sends back, and `+Liveness` notices a helper whose main thread has stopped. This file holds the type, its stored state and the subscriber streams.
//
//  See `docs/agents/private-api.md`.

import BBCore
import BBPrivateAPIContract
import Foundation
import Logging
import NIOCore
import NIOPosix

package actor SocketTransport: PrivateAPITransport {

  /// One listening socket, and the app whose helper it serves.
  ///
  /// **Which app a connection belongs to is decided by the socket it arrived on**, not by
  /// what the helper says about itself. There is one socket per app, inside that app's own
  /// container, and a sandboxed app can reach no other (`SocketLocation`), so the listener
  /// already knows who can be on the other end. The helper's registration ping still names
  /// its process, and a name that disagrees with the socket is refused as a protocol error:
  /// routing on the self-report would let one helper claim the other's actions.
  package struct Listener: Sendable, Equatable {
    package let path: String
    /// The app this socket serves, or nil for a socket that is not one app's own: an
    /// explicit `BLUEBUBBLES_HELPER_SOCKET` override or a test path, where either helper may
    /// connect and the self-report is all there is to go on.
    package let host: HelperHost?

    package init(path: String, host: HelperHost?) {
      self.path = path
      self.host = host
    }

    /// The listeners for `paths`, each bound to the app whose container socket it is.
    ///
    /// A path that is exactly one app's `SocketLocation.privateAPISocket(for:)` serves that
    /// app; any other path (and the override, which every app resolves to) serves whichever
    /// helper connects.
    package static func forPaths(_ paths: [String]) -> [Listener] {
      paths.map { path in
        let owners = HelperHost.allCases.filter { $0.socketPath == path }
        return Listener(path: path, host: owners.count == 1 ? owners[0] : nil)
      }
    }
  }

  let listeners: [Listener]
  var socketPaths: [String] { listeners.map(\.path) }
  let logger: Logger
  let group: any EventLoopGroup
  let ownsGroup: Bool
  let validator: any PeerValidating

  var serverChannels: [any Channel] = []
  /// Every verified connection, what registered on it and what it is carrying. One value,
  /// so dropping a connection is one call: see `HelperConnections`.
  var connections = HelperConnections<any Channel>()

  let transactions: TransactionStore

  /// How often each registered helper's main thread is probed, and how long it has to answer.
  let liveness: HelperLiveness
  let livenessProbe = OwnedTask()

  /// One follower per subscriber.
  ///
  /// There is more than one consumer of this stream and there always has been: the runtime
  /// watches for `helperRegistered` to know an injection took, and the service that owns the
  /// event bus forwards everything to the sinks. A single shared `AsyncStream` cannot serve
  /// both: an element goes to whichever iterator happens to be waiting, so the two loops
  /// divide the events between them rather than each seeing all of them. That presents as a
  /// helper that "never registered" while it is plainly connected, and as typing indicators
  /// that arrive only sometimes.
  ///
  /// Events cannot merge and each stands alone, so a follower holds the newest 1024. The
  /// consumers forward as they read, so one that far behind has stopped reading, and it is
  /// warned about rather than left to hold every event the helper sends for the life of the
  /// process, which is what an unbounded buffer did.
  let followers: Broadcaster<PrivateAPIEvent>

  /// Every missing selector already logged, by process, for the life of the transport: a
  /// helper re-reports its whole list on every heartbeat and again after Messages restarts,
  /// and the warning is worth reading once.
  var loggedMisses: Set<String> = []

  /// One thing a connection reported, on its way from the event loop to the transport.
  enum Inbound: Sendable {
    /// A frame, for `handle`.
    case frame(Data, from: any Channel)
    /// The connection closed, for `remove(client:)`.
    case closed(any Channel)
    /// Transactions written to a connection found dead by a failed write, to fail with
    /// `notConnected`.
    case unanswerable(Set<String>)
  }

  /// Inbound frames and closes, drained IN ARRIVAL ORDER by one task.
  ///
  /// **The lane is the point.** NIO reassembles frames on the channel's event loop and calls
  /// `onFrame` for each, in order. Spawning `Task { await handle(frame:) }` per frame would
  /// hand that order to the scheduler, and Swift promises no FIFO across separately-created
  /// tasks, so the ordering would be incidental rather than guaranteed. Measured, it does
  /// hold under that shape: forty frames come out in order, because tasks enqueued back to
  /// back from one thread onto an actor that never suspends per frame are picked up in order
  /// in practice. So the lane closes a latent race rather than an observed reordering. It is
  /// worth having anyway, because what makes the other shape hold is the scheduler's
  /// behavior under no load, and none of that is a promise.
  ///
  /// For a transaction REPLY that is harmless, and the helper's own read loop says so where
  /// it does the same thing on its side: "the server correlates by transaction id, so replies
  /// may come back out of order". But `handle` decodes EVENTS on the same path, and an event
  /// carries no correlation id: its order IS its meaning. `typing-started` then
  /// `typing-stopped` arriving reversed leaves a typing indicator lit with nothing to clear
  /// it, and `new-message` behind its own `updated-message` applies an edit to a message the
  /// client has not been told about. `EventBus` keeps order per sink, so everything
  /// downstream was already careful; the order was being lost here, one hop earlier.
  ///
  /// **A connection's close travels the same lane, behind its frames**, and a reply is
  /// resolved before the next item is taken. A close handled on a task of its own overtook
  /// the reply queued ahead of it whenever the lane had a backlog, measured with forty
  /// helpers at once: the caller was failed with `notConnected` for a request the helper had
  /// answered, and that error is transient, so a retried send went out twice. A failed write
  /// finds a connection dead from the other side, so the transactions it strands are failed
  /// here too (`unanswerable`), behind any reply already read from it.
  ///
  /// Unbounded, and that is not a new risk: one task per frame was unbounded too, in the
  /// actor's own queue rather than in a buffer. Draining costs a JSON decode and a dictionary
  /// write, so the lane empties as fast as a verified helper can fill it, and dropping a
  /// frame would drop a reply somebody is awaiting.
  var frames: AsyncStream<Inbound>.Continuation?
  let frameDrain = OwnedTask()

  /// Every path the server binds: one per app it injects into. See `SocketLocation`: a
  /// sandboxed app can only reach a socket inside its OWN container, so two helpers need
  /// two sockets.
  package static func defaultSocketPaths() -> [String] {
    SocketLocation.privateAPISockets
  }

  package init(
    socketPath: String? = nil,
    validator: any PeerValidating,
    group: (any EventLoopGroup)? = nil,
    liveness: HelperLiveness = .standard,
    logger: Logger = Logger(label: "bluebubbles.privateapi.socket")
  ) {
    self.init(
      socketPaths: socketPath.map { [$0] } ?? Self.defaultSocketPaths(),
      validator: validator, group: group, liveness: liveness, logger: logger
    )
  }

  package init(
    socketPaths: [String],
    validator: any PeerValidating,
    group: (any EventLoopGroup)? = nil,
    liveness: HelperLiveness = .standard,
    logger: Logger = Logger(label: "bluebubbles.privateapi.socket")
  ) {
    self.init(
      listeners: Listener.forPaths(socketPaths.isEmpty ? Self.defaultSocketPaths() : socketPaths),
      validator: validator, group: group, liveness: liveness, logger: logger)
  }

  package init(
    listeners: [Listener],
    validator: any PeerValidating,
    group: (any EventLoopGroup)? = nil,
    liveness: HelperLiveness = .standard,
    logger: Logger = Logger(label: "bluebubbles.privateapi.socket")
  ) {
    self.listeners =
      listeners.isEmpty ? Listener.forPaths(Self.defaultSocketPaths()) : listeners
    self.validator = validator
    self.liveness = liveness
    self.logger = logger
    self.followers = Broadcaster(
      .newest(
        1024,
        dropped: { count in
          logger.warning(
            "A Private API event follower fell behind; events were dropped",
            metadata: ["count": .stringConvertible(count)])
        }))
    if let group {
      self.group = group
      self.ownsGroup = false
    } else {
      self.group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
      self.ownsGroup = true
    }
    self.transactions = TransactionStore(logger: logger)
  }

  /// The helpers that have REGISTERED. The one answer to "is a helper
  /// connected", asked per helper through `isConnected(to:)`: an open socket that has not
  /// sent its registration, or whose registration was refused, is not a helper.
  package var connectedProcesses: Set<HelperHost> { connections.processes }
  /// The protocol version each registered helper reported.
  package var protocolVersions: [HelperHost: Int] { connections.protocolVersions }

  /// What the helper registered as `host` reported resolving, or nil before it registers.
  package func reportedCapabilities(of host: HelperHost) -> HelperCapabilityReport? {
    connections.capabilities(of: host)
  }

  /// The reads each registered helper reported meeting a selector its macOS lacks; a helper
  /// that has met none is absent.
  package var missingSelectors: [HelperHost: HelperMissingSelectorReport] {
    connections.missingSelectors
  }

  /// Whether any connection is open at all, registered or not.
  ///
  /// For tests that wait out the socket handshake before a helper registers. Nothing that
  /// decides whether the Private API can be used reads this; see `connectedProcesses`.
  var hasOpenConnections: Bool { !connections.isEmpty }

  /// A new stream per caller. Every subscriber sees every event.
  ///
  /// Each access mints a subscription, so this is a `get` with a side effect, deliberately,
  /// because the protocol requirement is a property and every existing caller reads it once
  /// to drive one `for await`. The stream ends when the subscriber stops iterating or the
  /// transport stops.
  package var events: AsyncStream<PrivateAPIEvent> {
    followers.stream()
  }

  /// Visible for tests: how many live subscriptions there are.
  var subscriberCount: Int { followers.followerCount }
  package var paths: [String] { socketPaths }
}
