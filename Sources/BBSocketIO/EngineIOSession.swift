//  EngineIOSession
//  One connected client's Engine.IO session, independent of which transport carries it.
//
//  The session outlives the transport, and that is the whole reason it is a separate type.
//  A Socket.IO client ALWAYS opens on polling and upgrades to websocket afterwards, so a
//  single logical connection is served by two different transports in its first second of
//  life. Anything that belongs to the client rather than to the socket (the sid, the
//  negotiated codecs, the outbound queue, whether it has been authenticated) has to survive
//  that switch, or the upgrade silently becomes a reconnect.
//
//  Outbound delivery is a queue with a waiter rather than a direct write, for the same
//  reason: on polling there is no open socket most of the time, so a broadcast has to be
//  parked until the client's next GET. The websocket transport drains the same queue, which
//  is what makes the upgrade a change of drain strategy rather than a change of model.
//
//  See `docs/EVENTS.md`.

import BBAuth
import BBCore
import Foundation

/// One client, for as long as it keeps its sid.
package actor EngineIOSession: SocketConnection {

  package nonisolated let id: SocketID
  package nonisolated let options: SocketClientOptions

  /// Why a session ended, so the transport can answer correctly rather than guessing.
  package enum Closure: Sendable, Equatable {
    /// The client asked, or the server is shutting down.
    case normal
    /// Authentication failed. The client is closed WITHOUT an error packet; see
    /// `EngineIOServer.open`.
    case rejected
    /// No poll and no pong within the timeout.
    case timedOut
  }

  /// Who the access controller holds responsible for this session, as the handshake resolved
  /// it, with the peer beside it for the audit log.
  ///
  /// Carried on the session because the credential can arrive one request later than the
  /// handshake: an EIO4 client authenticates in its CONNECT `auth` payload, which is a
  /// different HTTP request with its own headers. Resolving the identity again there would
  /// count a failure against whatever address that second request happened to present.
  ///
  /// Fixed at creation, so the session is complete before it enters the session table and no
  /// request can find it half-made. Whether it still owes that credential is the table's to
  /// answer (`SessionTable`), not a flag here beside it.
  nonisolated let caller: AuthenticationGate.Caller

  private var queue: [String] = []
  private var waiter: OnceContinuation<[String]>?
  private var closed: Closure?
  /// True once `upgrade()` has handed outbound draining to a websocket writer.
  private var upgradedToWebSocket = false
  private var lastSeen: ContinuousClock.Instant = .now

  /// When the session was created, and never touched afterwards.
  ///
  /// Separate from `lastSeen` on purpose, because the two answer different questions and the
  /// auth reaper needs this one. `lastSeen` is "has this client gone quiet", which every poll
  /// refreshes; this is "how long has this session existed", which nothing can refresh. An
  /// unauthenticated session that keeps polling is active by the first measure and overdue by
  /// the second, and it is the second that decides whether it may go on holding a slot.
  private let createdAt: ContinuousClock.Instant = .now

  /// Bounded, because a client that stops polling must not let broadcasts accumulate
  /// without limit. Dropping the OLDEST is deliberate: a client this far behind is going
  /// to have to resync anyway, and the newest events are the ones worth keeping.
  let queueLimit: Int

  /// Frames dropped off the front of the queue since the client last took delivery.
  ///
  /// Counted so a replay client is TOLD: its `seq` numbers would otherwise skip with
  /// nothing to say whether the gap is a dropped frame or an event that never happened,
  /// and a client that asked for replay is one that treats what it holds as complete. See
  /// `takeQueued`.
  private var droppedSinceDelivery = 0

  /// Live broadcast frames, with their sequences, held while a replay client's history is
  /// put together; nil when nothing is held. See `deliverReplay`.
  private var heldForReplay: [SocketServer.ReplayFrame]?

  package init(
    id: SocketID,
    options: SocketClientOptions,
    caller: AuthenticationGate.Caller = AuthenticationGate.Caller(
      identity: .unresolved, peerAddress: nil, route: SocketHandshakeScheme.path),
    queueLimit: Int = 512
  ) {
    self.id = id
    self.options = options
    self.caller = caller
    self.queueLimit = queueLimit
  }

  // MARK: - State

  package var isClosed: Bool { closed != nil }
  package var queueDepth: Int { queue.count }

  /// Records client activity. A session with no activity inside `pingInterval + pingTimeout`
  /// is reaped (`EngineIOServer.runMaintenance`).
  package func touch() { lastSeen = .now }

  package func isIdle(beyond timeout: Duration, now: ContinuousClock.Instant = .now) -> Bool {
    now - lastSeen > timeout
  }

  /// Whether the session has existed for longer than `timeout`, regardless of activity.
  ///
  /// What the auth grace period is actually about: time between the Engine.IO handshake and
  /// the Socket.IO CONNECT that carries the credential. A real client sends CONNECT as its
  /// very next message, so this is generous by construction.
  package func isOlder(than timeout: Duration, now: ContinuousClock.Instant = .now) -> Bool {
    now - createdAt > timeout
  }

  // MARK: - Outbound

  /// Enqueues one already-encoded Engine.IO packet.
  ///
  /// `SocketConnection.send` takes a wire frame, so a caller that already has one (which
  /// `SocketServer.broadcast` does) never has to know about transports.
  package func send(_ frame: String) async {
    enqueue([frame])
  }

  /// Enqueues a frame only while the session is still on HTTP polling (not yet upgraded to a
  /// websocket, where `runWebSocketReader` writes `EngineIOServer.receive`'s reply directly).
  func sendIfPolling(_ frame: String) {
    guard !upgradedToWebSocket else { return }
    enqueue([frame])
  }

  /// A broadcast frame: queued, or held with its sequence while a replay is being assembled.
  package func send(_ frame: String, sequence: Int64) async {
    guard closed == nil else { return }
    if heldForReplay != nil {
      heldForReplay?.append(SocketServer.ReplayFrame(sequence: sequence, frame: frame))
      return
    }
    enqueue([frame])
  }

  /// Starts holding live broadcast frames, before the session becomes a broadcast target.
  ///
  /// The history a replay client is owed is taken AFTER it joins, so an event can reach it
  /// both live and in that history; and a live frame queued before the history would arrive
  /// out of order. Holding them here until `deliverReplay` settles both.
  func holdForReplay() {
    heldForReplay = []
  }

  /// Queues a replay client's opening: `leading` (its CONNECT, then a resync marker if it
  /// must resync), its history, then the live frames held meanwhile, minus any the history
  /// already carries, all in sequence order. Ends the hold.
  func deliverReplay(leading: [String], history: [SocketServer.ReplayFrame]) {
    let held = heldForReplay ?? []
    heldForReplay = nil
    let replayed = Set(history.map(\.sequence))
    let ordered = (history + held.filter { !replayed.contains($0.sequence) })
      .sorted { $0.sequence < $1.sequence }
    enqueue(leading + ordered.map(\.frame))
  }

  /// Appends frames to the queue, dropping the oldest past `queueLimit`.
  private func enqueue(_ frames: [String]) {
    guard closed == nil, !frames.isEmpty else { return }
    queue.append(contentsOf: frames)
    if queue.count > queueLimit {
      let excess = queue.count - queueLimit
      queue.removeFirst(excess)
      droppedSinceDelivery += excess
    }
    wakeWaiter()
  }

  /// Takes everything queued, or waits for the first packet.
  ///
  /// The wait is what makes polling a LONG poll: returning an empty body immediately would
  /// put the client in a hot reconnect loop, and every event would be delayed by however
  /// long it takes the client to come back.
  ///
  /// - Parameter timeout: How long to hold the request open with nothing to say. Must be
  ///   comfortably under the client's own request timeout, or the client aborts first.
  func drain(waitingUpTo timeout: Duration) async -> [String] {
    if !queue.isEmpty || closed != nil {
      return takeQueued()
    }

    // Ends at the timeout with whatever is queued, which is nothing unless it raced the
    // wake; and at once, with nothing, when the request is canceled because the client went
    // away. Whatever is queued then stays queued for the next poll rather than being written
    // to a connection that is no longer there.
    do {
      return try await awaitContinuation(
        timeout: timeout,
        timeoutError: { TimedOut(after: timeout) },
        register: { [weak self] handle in await self?.park(handle) },
        abandon: { [weak self] handle in await self?.release(handle) }
      )
    } catch is TimedOut {
      return takeQueued()
    } catch {
      return []
    }
  }

  /// Parks a poll, or answers it at once if something arrived while it was registering.
  private func park(_ handle: OnceContinuation<[String]>) {
    if !queue.isEmpty || closed != nil {
      handle.resume(returning: takeQueued())
      return
    }
    guard !handle.isResolved else { return }
    // One waiter at a time. A second concurrent GET for the same sid is a client bug
    // (or a retry racing its predecessor); the older one is released with nothing
    // rather than left parked forever.
    waiter?.resume(returning: [])
    waiter = handle
  }

  private func release(_ handle: OnceContinuation<[String]>) {
    if waiter === handle { waiter = nil }
  }

  /// Everything queued, led by the resync marker when frames were dropped since the last
  /// delivery and the client asked for replay.
  ///
  /// Every path that hands the queue to a client (a poll, an upgrade, a close) comes through
  /// here, so the marker reaches whichever delivery is next and is not left behind on one.
  /// A client that did not ask for replay is sent exactly what it was always sent: the
  /// marker is part of the opt-in, like `seq`, and a default client's frames do not change.
  private func takeQueued() -> [String] {
    var packets = queue
    queue.removeAll()
    if droppedSinceDelivery > 0 {
      if options.wantsReplay, let marker = Self.resyncMarker(dropped: droppedSinceDelivery) {
        packets.insert(marker, at: 0)
      }
      droppedSinceDelivery = 0
    }
    return packets
  }

  /// What a replay client is told when frames meant for it were dropped: its history has a
  /// gap it cannot fill from the stream, and it has to fetch what it holds again.
  ///
  /// The marker `docs/EVENTS.md` names for the replay opt-in, and the wire form of the
  /// instruction `SocketServer.ReplayOutcome.resyncRequired` gives in-process.
  static let resyncRequiredEvent = "resync-required"

  static func resyncMarker(dropped: Int) -> String? {
    // A name and one integer, so the encode cannot actually fail; if it ever did, the frames
    // behind it are still delivered rather than held back for a marker.
    try? WireFrame.encode(
      .event(name: resyncRequiredEvent, payload: .object(["dropped": .int(dropped)])))
  }

  /// The same marker for a `since=` the history cannot answer, naming the `since` it could
  /// not serve (`null` when it was not a sequence) rather than a count of dropped frames.
  static func resyncMarker(since: ReplaySince?) -> String? {
    let value: JSONValue =
      switch since {
      case .after(let sequence)?: .int64(sequence)
      case .unreadable?, nil: .null
      }
    // A name and one value, so this cannot actually fail; nil means the client goes live
    // without the marker, as `resyncMarker(dropped:)` does.
    return try? WireFrame.encode(
      .event(name: resyncRequiredEvent, payload: .object(["since": value])))
  }

  private func wakeWaiter() {
    guard let waiter else { return }
    self.waiter = nil
    waiter.resume(returning: takeQueued())
  }

  // MARK: - Transport

  /// Releases a parked long-poll with an Engine.IO NOOP (`6`), leaving queued frames intact.
  ///
  /// During a polling-to-websocket upgrade the client sends `2probe` while its last long-poll
  /// GET is still open, and waits for that GET to return before sending `5` (`UPGRADE`).
  /// Answering the parked waiter with `6` ends the poll immediately without closing the
  /// session or draining its queue, so a probe socket that drops before `5` leaves polling
  /// working as before.
  func flushPollWaiter() {
    guard let waiter else { return }
    self.waiter = nil
    waiter.resume(returning: [EngineIOPacket(type: .noop).encode()])
  }

  /// Moves the session onto the websocket.
  ///
  /// Anything queued while the upgrade was in flight comes with it: dropping it here is
  /// how an event goes missing exactly once per connection, which is close to impossible
  /// to reproduce after the fact. Any poll still parked is released with NOOP so it cannot
  /// steal the next frame.
  func upgrade() -> [String] {
    upgradedToWebSocket = true
    flushPollWaiter()
    return takeQueued()
  }

  // MARK: - Closing

  func close(_ reason: Closure) {
    guard closed == nil else { return }
    closed = reason
    // Released with whatever is queued, so a client that is mid-poll gets the packets
    // that were written before the close rather than an empty body.
    wakeWaiter()
  }
}
