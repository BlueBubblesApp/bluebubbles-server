//  SocketReplayTests
//  A client reconnecting with `since=` is handed what it missed, then the live stream, with
//  nothing lost and nothing twice at the seam.
//
//  Three failures this holds. The ring was kept and `replay(since:)` answered from it, but no
//  handshake read `since`, so a client that had asked for `seq` numbers could never use them.
//  A history taken after a client joins overlaps the live frames it is already being sent, and
//  a live frame queued before the history arrives ahead of older events. And a sequence counted
//  from zero restarts with the server, so a `since` from the previous run would be answered
//  with this run's events as though nothing had happened in between.

import BBAuth
import BBCore
import BBEvents
import Crypto
import Foundation
import Testing

@testable import BBSocketIO

@Suite("Socket replay")
struct SocketReplayTests {

  private static let password = "hunter2hunter2"

  private static func event(_ name: EventName, _ index: Int = 0) -> ServerEvent {
    ServerEvent(name: name, fullPayload: .object(["index": .int(index)]))
  }

  private static func engine(over sockets: SocketServer) -> EngineIOServer {
    let digest = PasswordDigest(password)
    return EngineIOServer(
      server: sockets,
      chain: {
        AuthenticationChain(schemes: [SocketHandshakeScheme(passwordProvider: { digest })])
      },
      makeSessionID: { "SID" }
    )
  }

  /// Opens and CONNECTs an EIO4 polling client with `extra` in its handshake query, and
  /// returns what the CONNECT answered directly and what its next poll was given.
  private static func connect(
    _ engine: EngineIOServer, extra: [String: String], before poll: () async -> Void = {}
  ) async -> (reply: [String], polled: [String]) {
    let query = ["EIO": "4", "transport": "polling", "password": password]
      .merging(extra) { _, new in new }
    _ = await engine.open(query: query, clientAddress: nil)
    let reply = await engine.receive(sid: "SID", packets: ["40"])
    await poll()
    guard case .established(_, let packets) = await engine.poll(sid: "SID") else {
      Issue.record("the session was not there to poll")
      return (reply.packets, [])
    }
    return (reply.packets, packets)
  }

  // MARK: - The handshake

  @Test("since= is read, and implies replay")
  func sinceIsParsed() {
    let asked = SocketClientOptions.parse(["since": "418"])
    #expect(asked.replaySince == .after(418))
    #expect(asked.wantsReplay, "a client asking to resume must be given seq to resume from")

    #expect(SocketClientOptions.parse(["since": "soon"]).replaySince == .unreadable)
    #expect(SocketClientOptions.parse(["since": "-1"]).replaySince == .unreadable)

    let plain = SocketClientOptions.parse(["EIO": "4"])
    #expect(plain.replaySince == nil)
    #expect(!plain.wantsReplay)
  }

  // MARK: - What the ring keeps

  @Test("Only events the incremental sync cannot fetch are kept")
  func ringKeepsOnlyReplayedEvents() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 0)
    for name in [EventName.newMessage, .updatedMessage, .participantAdded, .typingIndicator] {
      await sockets.broadcast(Self.event(name))
    }
    await sockets.broadcast(Self.event(.chatReadStatusChanged))
    await sockets.broadcast(Self.event(.messageSendError))

    guard case .events(let held) = await sockets.replay(since: 0) else {
      Issue.record("an unbroken history was answered with a resync")
      return
    }
    #expect(held.map(\.event.name) == [.chatReadStatusChanged, .messageSendError])
    #expect(held.map(\.sequence) == [5, 6], "the events left out still use up sequence numbers")
  }

  /// The ring skips most events, so its oldest entry is often far above the last one it
  /// evicted. Reading "too old" off that entry would send a client to a full fetch for
  /// nothing; what decides it is what the ring has actually let go.
  @Test("A gap of events the ring never kept is not mistaken for lost history")
  func skippedEventsAreNotAGap() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), replayCapacity: 10, sequenceOrigin: 0)
    for index in 0..<50 { await sockets.broadcast(Self.event(.newMessage, index)) }
    await sockets.broadcast(Self.event(.scheduledMessageCreated))

    guard case .events(let held) = await sockets.replay(since: 0) else {
      Issue.record("fifty messages the ring never kept were treated as lost history")
      return
    }
    #expect(held.map(\.sequence) == [51])
  }

  @Test("A since from an earlier run, or one this run never gave out, means resync")
  func foreignSequencesResync() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 1_000)
    await sockets.broadcast(Self.event(.chatReadStatusChanged))

    guard case .resyncRequired = await sockets.replay(since: 418) else {
      Issue.record("a since from before this run was answered as if it were this run's")
      return
    }
    guard case .resyncRequired = await sockets.replay(since: 5_000) else {
      Issue.record("a since above the newest sequence was answered")
      return
    }
    guard case .events(let held) = await sockets.replay(since: 1_000) else {
      Issue.record("this run's own start was not answerable")
      return
    }
    #expect(held.map(\.sequence) == [1_001])
  }

  @Test("The sequence starts from the clock, so a later run starts above an earlier one")
  func originRisesAcrossRuns() {
    let earlier = SocketServer.clockOrigin(now: Date(timeIntervalSince1970: 1_765_000_000))
    let later = SocketServer.clockOrigin(now: Date(timeIntervalSince1970: 1_765_000_001))
    #expect(later - earlier == 1_000_000, "a run numbering a million events a second still fits")
    #expect(Double(later) < 9_007_199_254_740_992, "a client reading seq as a double loses it")
  }

  // MARK: - The seam

  /// The history is taken after the client joins, so the same event can arrive both ways;
  /// and a live frame must not be queued ahead of older events the history carries.
  @Test("Held live frames follow the history, without the ones it already carries")
  func deliveryIsOrderedAndDeduplicated() async {
    let session = EngineIOSession(
      id: SocketID("SID"), options: SocketClientOptions(replaySince: .after(2)))
    await session.holdForReplay()
    await session.send("live-4", sequence: 4)
    await session.send("live-5", sequence: 5)
    await session.send("2")  // a ping is not a broadcast, and is never held

    await session.deliverReplay(
      leading: ["40"],
      history: [
        SocketServer.ReplayFrame(sequence: 3, frame: "history-3"),
        SocketServer.ReplayFrame(sequence: 4, frame: "history-4"),
      ])
    await session.send("live-6", sequence: 6)

    let drained = await session.drain(waitingUpTo: .zero)
    #expect(drained == ["2", "40", "history-3", "history-4", "live-5", "live-6"])
  }

  // MARK: - Through the engine

  @Test("A reconnecting client gets its CONNECT, what it missed, then the live stream")
  func reconnectReplaysThenGoesLive() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 100)
    await sockets.broadcast(Self.event(.chatReadStatusChanged, 1))  // 101: owed
    await sockets.broadcast(Self.event(.typingIndicator, 2))  // 102: stale by now
    await sockets.broadcast(Self.event(.newMessage, 3))  // 103: the sync fetches it

    let engine = Self.engine(over: sockets)
    let (reply, polled) = await Self.connect(engine, extra: ["since": "100"]) {
      await sockets.broadcast(Self.event(.scheduledMessageCreated, 4))  // 104: live
    }

    #expect(reply.isEmpty, "the CONNECT was returned beside the history instead of before it")
    #expect(polled.count == 3, "polled \(polled)")
    #expect(polled.first?.hasPrefix("40{") == true)
    #expect(
      polled.first?.contains(#""seq":103"#) == true, "the CONNECT does not say where it stands")
    #expect(polled.dropFirst().first?.contains("chat-read-status-changed") == true)
    #expect(polled.dropFirst().first?.contains(#""seq":101"#) == true)
    #expect(polled.last?.contains("scheduled-message-created") == true)
    #expect(polled.last?.contains(#""seq":104"#) == true)
    #expect(await sockets.connectionCount == 1)
  }

  @Test("A since the ring cannot answer is told to resync, then goes live")
  func unanswerableSinceResyncs() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 100)
    let engine = Self.engine(over: sockets)
    let (_, polled) = await Self.connect(engine, extra: ["since": "50"])
    #expect(polled.count == 2)
    #expect(polled.last == #"42["resync-required",{"since":50}]"#)
  }

  @Test("A since that is not a sequence is told to resync rather than ignored")
  func unreadableSinceResyncs() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 100)
    let engine = Self.engine(over: sockets)
    let (_, polled) = await Self.connect(engine, extra: ["since": "yesterday"])
    #expect(polled.last == #"42["resync-required",{"since":null}]"#)
  }

  @Test("A client that asked for nothing is answered exactly as before")
  func defaultClientIsUnchanged() async {
    let sockets = SocketServer(negotiator: .legacyOnly(), sequenceOrigin: 100)
    await sockets.broadcast(Self.event(.chatReadStatusChanged))
    let engine = Self.engine(over: sockets)
    let query = ["EIO": "4", "transport": "polling", "password": Self.password]
    _ = await engine.open(query: query, clientAddress: nil)
    let reply = await engine.receive(sid: "SID", packets: ["40"])
    #expect(reply.packets == [#"40{"sid":"SID"}"#])
  }

  @Test("A sealed-v2 replay client decrypts both replayed and live frames with authenticated seq")
  func sealedReplayFramesDecrypt() async throws {
    let device = Curve25519.KeyAgreement.PrivateKey()
    let negotiator = CodecNegotiator(
      serverPreference: .sealedV2,
      codecs: [SealedPayloadCodec(), ReferencePayloadCodec(), LegacyPayloadCodec()]
    )
    let sockets = SocketServer(negotiator: negotiator, sequenceOrigin: 100)
    await sockets.broadcast(Self.event(.chatReadStatusChanged, 1))  // 101: replayed

    let engine = Self.engine(over: sockets)
    let publicKey = device.publicKey.rawRepresentation.base64EncodedString()
    let (_, polled) = await Self.connect(
      engine,
      extra: ["since": "100", "codecs": "sealed-v2", "publicKey": publicKey]
    ) {
      await sockets.broadcast(Self.event(.scheduledMessageCreated, 2))  // 102: live
    }

    let eventFrames = polled.filter { $0.hasPrefix("42") }
    #expect(eventFrames.count == 2, "expected one replayed and one live sealed frame: \(polled)")

    var opened: [(sequence: Int?, index: Int?)] = []
    for raw in eventFrames {
      let packet = try #require(WireFrame.decode(raw))
      let envelope = try #require(packet.eventContents?.arguments.first)
      let payload = try SealedPayloadCodec.open(envelope: envelope, using: device)
      opened.append((envelope["seq"]?.intValue, payload["index"]?.intValue))
    }
    #expect(opened.map(\.sequence) == [101, 102])
    #expect(opened.map(\.index) == [1, 2])
  }
}
