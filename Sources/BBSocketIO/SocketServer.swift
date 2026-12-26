//  SocketServer
//  Broadcast, and the opt-in replay ring.
//
//  A client that asks (`replay=1`) gets a `seq` on every event. One that reconnects with
//  `since=<seq>` is handed the events it missed that its incremental sync will not fetch
//  (`EventReplay`), then the live stream, with no gap and no duplicate at the seam: the
//  session holds live frames until its history is delivered, and drops any it is also
//  given in that history (`EngineIOSession.deliverReplay`). Where the history no longer
//  reaches back that far, or reaches into an earlier run of the server, it is told
//  `resync-required` instead and does a full fetch.
//
//  Who is connected is not decided here. `EngineIOServer` holds the one session table and is
//  the only thing that changes it; this type is handed its read-only face, `SessionDirectory`,
//  and writes a frame to whatever that names at the moment it broadcasts. How a credential
//  reads is the auth layer's (`SocketHandshakeScheme`), not a transport's.
//
//  The socket carries server->client events only; every client request goes over the HTTP
//  API. That asymmetry is what makes a native implementation tractable: the outbound half is
//  a handful of packet shapes, and the inbound half is one acknowledgment.
//
//  There is NO inbound command dispatch anywhere, and that is a decision rather than an
//  omission: the legacy socket API let clients request and post data over the socket, roughly
//  thirty commands duplicating the REST surface, and re-adding it would mean a second
//  implementation of every endpoint with its own auth and validation. Every shipping client
//  drives the server over `/api/v1`. The one exception is the client's liveness probe, which
//  is answered with a fixed pong and nothing else (`EngineIOServer.heartbeatEvent`); every
//  other inbound event frame is dropped deliberately.
//
//  Two behaviors of the socket look wrong and are correct:
//    - A failed handshake DISCONNECTS SILENTLY (`EngineIOServer.open`). No error event, no
//      CONNECT_ERROR packet. Clients treat a connect error as retryable and a silent close
//      as "wrong password", so being helpful there changes reconnect behavior.
//    - Broadcast payloads are the RAW object, never envelope-wrapped, and carry no sequence
//      number unless the client asked for one. Adding `seq` to every frame would alter every
//      event body, which the compatibility contract forbids as a default.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBEvents
import Foundation
import Logging

package struct SocketID: Hashable, Sendable {
  package let rawValue: String
  package init(_ rawValue: String) { self.rawValue = rawValue }
}

/// What a client asked for at handshake time.
package struct SocketClientOptions: Sendable {
  /// Engine.IO 3 or 4. `allowEIO3` is load-bearing for older Flutter clients, so 3 is a
  /// supported version rather than a deprecation.
  package let engineIOVersion: Int
  /// Opt-in via `replay=1`, or implied by `since=`. Without it the client receives no `seq`
  /// field at all and its frames stay byte-identical to today's.
  package let wantsReplay: Bool
  /// Where a reconnecting client's history resumes, from `since=`. Nil when it did not ask.
  package let replaySince: ReplaySince?
  /// From `codecs=` and `publicKey=`, defaulting to legacy-v1 with no key.
  package let capabilities: TargetCapabilities
  package let transport: EngineIOTransport

  package init(
    engineIOVersion: Int = 4,
    wantsReplay: Bool = false,
    replaySince: ReplaySince? = nil,
    capabilities: TargetCapabilities = .legacy,
    transport: EngineIOTransport = .polling
  ) {
    self.engineIOVersion = engineIOVersion
    self.wantsReplay = wantsReplay || replaySince != nil
    self.replaySince = replaySince
    self.capabilities = capabilities
    self.transport = transport
  }

  /// Parses the handshake query.
  package static func parse(_ query: [String: String]) -> SocketClientOptions {
    let version = query["EIO"].flatMap(Int.init) ?? 4
    let replay = query["replay"].flatMap { Bool(loose: $0) } ?? false
    let since = query["since"].map(ReplaySince.init(parameter:))
    let transport =
      query["transport"] == "websocket"
      ? EngineIOTransport.webSocket : EngineIOTransport.polling

    // The same parser a registration body goes through, so the two transports cannot
    // disagree about what a declaration means. It reads `publicKey=` too; see
    // `TargetCapabilities.fromSocketHandshake` for what that changes and for whom.
    let capabilities = TargetCapabilities.fromSocketHandshake(
      codecs: query[TargetCapabilities.DeclarationKey.handshakeCodecs],
      publicKey: query[TargetCapabilities.DeclarationKey.publicKey]
    )

    return SocketClientOptions(
      engineIOVersion: version,
      wantsReplay: replay,
      replaySince: since,
      capabilities: capabilities,
      transport: transport
    )
  }
}

/// The `since=` a reconnecting client sent: the newest sequence it holds.
package enum ReplaySince: Sendable, Equatable {
  case after(Int64)
  /// Present and not a sequence. Answered with `resync-required`, never ignored: a client
  /// that sent it believes it will be caught up, and a 200-shaped silence would let it
  /// treat an incomplete history as whole.
  case unreadable

  init(parameter: String) {
    if let sequence = Int64(parameter), sequence >= 0 {
      self = .after(sequence)
    } else {
      self = .unreadable
    }
  }
}

/// Which Engine.IO transport a client is connected over.
///
/// Named for Engine.IO rather than "socket" for two reasons: this module already has a
/// `SocketIOTransport`, which is the Hummingbird mount and a completely different thing,
/// and `BBPrivateAPI.SocketTransport` (the UNIX-domain listener the helper connects to)
/// is imported alongside this one by the composition layer.
///
/// The raw values are wire-facing: they are what the `transport=` query parameter carries.
package enum EngineIOTransport: String, Sendable {
  case polling
  case webSocket = "websocket"
}

/// One connected client.
package protocol SocketConnection: AnyObject, Sendable {
  var id: SocketID { get }
  var options: SocketClientOptions { get }
  func send(_ frame: String) async
  /// A broadcast event's frame, with the sequence it was given, so a session that is putting
  /// a replay together can tell a live frame from one its history already holds.
  func send(_ frame: String, sequence: Int64) async
}

extension SocketConnection {
  package func send(_ frame: String, sequence: Int64) async { await send(frame) }
}

// MARK: - The server

package actor SocketServer {

  /// The connections a broadcast reaches, read-only.
  ///
  /// The table behind it is created here, so a server and the engine that serves it cannot
  /// end up with two, and is written by that engine alone: it takes the table in its
  /// initializer. Nothing in this type registers or removes a connection.
  package nonisolated let sessions: SessionDirectory
  private let negotiator: CodecNegotiator
  private let logger: Logger

  /// The newest event's sequence. Only ever revealed to clients that asked.
  ///
  /// It starts from the clock (`clockOrigin`), not from zero, so it rises across restarts as
  /// well as within a run: a `since` from before this run is then below anything this run
  /// has numbered, and is answered with a resync. Counted from zero, a client holding `418`
  /// from the last run would be handed this run's events after 418 as though nothing had
  /// happened in between.
  private var sequence: Int64
  /// How many events this run has broadcast: the metric, which the sequence is not.
  package private(set) var eventsBroadcast: Int64 = 0
  /// The events a reconnecting client may be handed, oldest first: only those whose
  /// `EventReplay` policy is `.replayed`.
  private var replayRing: [(sequence: Int64, event: ServerEvent, bytes: Int)] = []
  /// The newest sequence the ring can no longer answer for: the last one it evicted, or the
  /// start of this run. A `since` below it has a gap the ring cannot fill.
  ///
  /// Tracked rather than read off the ring's oldest entry, because the ring skips every
  /// event that is not replayed: its oldest entry can be far above the last one evicted
  /// without anything having been lost.
  private var forgottenThrough: Int64
  private let replayCapacity: Int
  /// Bytes held by `replayRing`, so the bound does not cost a walk per append.
  private var replayBytes = 0

  /// How much the replay ring may hold, whatever the event count.
  ///
  /// Bounded by COUNT alone it holds several times the events' wire size, because it keeps the
  /// full projection. A count is the wrong unit for a bound whose purpose is memory: one message
  /// with twenty attachments is not the same as one typing indicator, and the ring has no say in
  /// which it gets.
  static let replayByteBudget = 512 * 1024

  package init(
    negotiator: CodecNegotiator = .legacyOnly(),
    replayCapacity: Int = 500,
    sequenceOrigin: Int64 = SocketServer.clockOrigin(),
    logger: Logger = Logger(label: "bluebubbles.socket")
  ) {
    self.sessions = SessionTable().directory
    self.negotiator = negotiator
    self.replayCapacity = replayCapacity
    self.sequence = sequenceOrigin
    self.forgottenThrough = sequenceOrigin
    self.logger = logger
  }

  /// The epoch in milliseconds, times a thousand. A run numbers one event per broadcast and
  /// the origin moves a million a second, so the next run starts above everything this one
  /// numbered; and it stays below 2^53 for two centuries, so a client reading it as a JSON
  /// double loses nothing.
  package static func clockOrigin(now: Date = Date()) -> Int64 {
    now.epochMilliseconds * 1_000
  }

  // MARK: Connections

  /// How many connections a broadcast reaches.
  package var connectionCount: Int { sessions.targetCount }

  // MARK: Broadcast

  package func broadcast(_ event: ServerEvent) async {
    sequence += 1
    eventsBroadcast += 1
    let current = sequence

    // Maintained regardless of whether anyone is using it: a client that reconnects with
    // `?since=` needs the events it missed while it was gone, which by definition
    // predate its asking. No await between this and the snapshot of targets below, so a
    // client joining is either a target of this event or handed it in its history.
    if EventReplay.policy(for: event.name) == .replayed {
      // Sized once, here, rather than walked on every append: this is the only place an
      // entry is added, and the encoder it uses is the same one the frames go through.
      let bytes = (try? event.fullPayload.serialize().count) ?? 0
      replayRing.append((current, event, bytes))
      replayBytes += bytes
      while replayRing.count > replayCapacity || replayBytes > Self.replayByteBudget {
        guard let oldest = replayRing.first else { break }
        replayBytes -= oldest.bytes
        forgottenThrough = oldest.sequence
        replayRing.removeFirst()
      }
    }

    // One snapshot for the whole broadcast, so the count logged is the set written to.
    let connections = sessions.targets

    // Logged with zero connections too: "no phone was connected" is the usual answer to
    // "why did my phone not get it", and the line that says so has to exist.
    logger.debug(
      "Broadcasting to sockets",
      metadata: [
        "event": .string(event.name.rawValue),
        "seq": .stringConvertible(current),
        "connections": .stringConvertible(connections.count),
      ])
    // Encoded once per distinct FRAME SHAPE, not once per connection, so three phones on one
    // event do not cost three identical projections and three identical JSON encodings.
    //
    // Only the plaintext codecs are shared. A sealed frame is encrypted TO ONE CLIENT'S KEY
    // with a fresh ephemeral keypair per call, so reusing one across connections would be
    // both a different frame than the client expects and a change to a crypto path for a
    // saving measured in microseconds. `sealedV2` therefore always re-encodes.
    var plaintextFrames: [String: String] = [:]
    for connection in connections {
      await send(
        event: event, sequence: current, to: connection, sharedFrames: &plaintextFrames)
    }
  }

  /// - Parameter sharedFrames: frames already encoded for THIS broadcast, keyed by the only
  ///   two things a plaintext frame varies on: which codec was resolved, and whether the
  ///   client asked for a replay sequence to be added.
  private func send(
    event: ServerEvent, sequence: Int64, to connection: any SocketConnection,
    sharedFrames: inout [String: String]
  ) async {
    do {
      let codec = negotiator.resolve(for: connection.options.capabilities)
      let isShareable = codec.identifier != .sealedV2
      let key = "\(codec.identifier.rawValue)|\(connection.options.wantsReplay)"
      if isShareable, let cached = sharedFrames[key] {
        await connection.send(cached, sequence: sequence)
        return
      }
      let frame = try await frame(for: event, sequence: sequence, options: connection.options)
      if isShareable { sharedFrames[key] = frame }
      await connection.send(frame, sequence: sequence)

    } catch {
      logger.warning(
        "Failed to encode a socket frame",
        metadata: [
          "event": .string(event.name.rawValue),
          "error": .string(String(describing: error)),
        ])
    }
  }

  // MARK: Replay

  package enum ReplayOutcome: Sendable {
    case events([(sequence: Int64, event: ServerEvent)])
    /// The ring cannot answer for the requested sequence (older than it reaches, or not one
    /// this run gave out), so the client must do a full fetch. Better than silently sending
    /// a partial history it would treat as complete.
    case resyncRequired
  }

  package func replay(since: Int64) -> ReplayOutcome {
    // Below what the ring still answers for is a gap it cannot fill; above the newest
    // sequence is a number this run never gave out, which is a client from a later clock or
    // a mistake. Either way the honest answer is a full fetch.
    guard since >= forgottenThrough, since <= sequence else {
      logger.debug(
        "Socket replay cannot answer from the ring; the client must resync",
        metadata: [
          "since": .stringConvertible(since),
          "forgottenThrough": .stringConvertible(forgottenThrough),
          "newest": .stringConvertible(sequence),
        ])
      return .resyncRequired
    }
    return .events(
      replayRing.filter { $0.sequence > since }.map { (sequence: $0.sequence, event: $0.event) })
  }

  /// One frame of a replay client's history, with the sequence it was numbered.
  package struct ReplayFrame: Sendable, Equatable {
    package let sequence: Int64
    package let frame: String
  }

  /// What a client that asked for replay is handed as it joins.
  package struct ReplayDelivery: Sendable {
    /// The newest sequence when the history was taken. Everything after it reaches the
    /// client live, so it is what the client holds once this is delivered.
    package let through: Int64
    /// The history, oldest first, encoded for this client; nil when it must resync instead.
    package let history: [ReplayFrame]?
  }

  /// The history a joining replay client is owed, encoded for it.
  ///
  /// Called after the session is a broadcast target, with its live frames held
  /// (`EngineIOSession.holdForReplay`). The history and `through` are taken together, before
  /// the first await, so an event is in the history, or reaches the session live, or both;
  /// the session drops the second copy by sequence. The awaits that follow encode, which a
  /// sealed client needs done for its own key.
  package func replayDelivery(for options: SocketClientOptions) async -> ReplayDelivery {
    let through = sequence
    let outcome: ReplayOutcome
    switch options.replaySince {
    case nil: outcome = .events([])
    case .after(let since)?: outcome = replay(since: since)
    case .unreadable?: outcome = .resyncRequired
    }
    guard case .events(let missed) = outcome else {
      return ReplayDelivery(through: through, history: nil)
    }

    var history: [ReplayFrame] = []
    for entry in missed {
      do {
        let frame = try await frame(for: entry.event, sequence: entry.sequence, options: options)
        history.append(ReplayFrame(sequence: entry.sequence, frame: frame))
      } catch {
        // One event left out is a history with a hole in it, which is what a resync is for.
        logger.warning(
          "Failed to encode a replayed socket frame; the client will resync",
          metadata: [
            "event": .string(entry.event.name.rawValue),
            "error": .string(String(describing: error)),
          ])
        return ReplayDelivery(through: through, history: nil)
      }
    }
    logger.debug(
      "Replaying missed events to a socket client",
      metadata: [
        "events": .stringConvertible(history.count),
        "through": .stringConvertible(through),
      ])
    return ReplayDelivery(through: through, history: history)
  }

  /// The frame `options` asks for: the full projection, in the codec it negotiated, with
  /// `seq` added only for a client that asked for replay.
  ///
  /// `sequence` is passed INTO the codec rather than patched onto `encoded.body` afterwards:
  /// `SealedPayloadCodec` must include `seq` in its authenticated header before sealing so the
  /// AEAD tag verifies on `SealedPayloadCodec.open(envelope:using:)`. Everyone who did not ask
  /// for replay passes `nil` and gets the payload unmodified.
  private func frame(
    for event: ServerEvent, sequence: Int64, options: SocketClientOptions
  ) async throws -> String {
    // The socket gets the FULL payload. FCM and webhooks get the trimmed one. Mixing these
    // up is the single most likely way to break clients while every test still passes.
    let codec = negotiator.resolve(for: options.capabilities)
    let encoded = try await codec.encode(
      event,
      projection: .full,
      capabilities: options.capabilities,
      sequence: options.wantsReplay ? sequence : nil
    )
    return try WireFrame.encode(
      SocketIOPacket.event(name: event.name.rawValue, payload: encoded.body))
  }
}

// MARK: - The bus sink

/// Bridges the event bus to the socket server.
///
/// A separate type rather than making SocketServer itself an EventSink, so the server can be
/// driven directly (by tests, and by anything that needs to write to a connection without
/// going through the bus) without dragging in the sink protocol.
package struct SocketSink: EventSink {

  package let id = SinkID.socket

  private let server: SocketServer

  package init(server: SocketServer) {
    self.server = server
  }

  package func accepts(_ event: ServerEvent) async -> Bool {
    // Always. The socket receives every event; nothing on this route is suppressed.
    true
  }

  package func deliver(_ event: ServerEvent) async throws {
    await server.broadcast(event)
  }
}
