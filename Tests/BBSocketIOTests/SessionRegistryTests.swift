//  SessionRegistryTests
//  One session table, written by the engine alone, and a replay client told when its queue
//  overflowed.
//
//  Two failures this holds. The session map, the deferred-auth pool and the broadcast set were
//  three maps on two actors, changed by a run of awaits: a CONNECT whose credential check was
//  still in flight when its session was collected went on to register it for broadcast, and
//  nothing removed it again. And a session's outbound queue dropped its oldest frames past the
//  limit without a word, so a client that had asked for replay, and so trusts its `seq`
//  numbers to be complete, could not tell a dropped frame from an event that never happened.

import BBAuth
import BBCore
import Foundation
import Testing

@testable import BBSocketIO

@Suite("Socket session registry")
struct SessionRegistryTests {

  private static let password = "hunter2hunter2"

  @Test("A session collected while its CONNECT is checked does not become a broadcast target")
  func collectedDuringAuthIsNotRegistered() async throws {
    let sockets = SocketServer(negotiator: .legacyOnly())
    let digest = PasswordDigest(Self.password)
    let (entered, enteredSignal) = AsyncStream<Void>.makeStream()
    let (release, releaseSignal) = AsyncStream<Void>.makeStream()
    // The chain is asked for on the CONNECT, and holds there until the test lets it go: the
    // window in which the reaper, a password change or a close can collect the session.
    let engine = EngineIOServer(
      server: sockets,
      chain: {
        enteredSignal.yield()
        for await _ in release { break }
        return AuthenticationChain(schemes: [SocketHandshakeScheme(passwordProvider: { digest })])
      },
      makeSessionID: { "SID" }
    )
    _ = await engine.open(query: ["EIO": "4", "transport": "polling"], clientAddress: nil)

    let auth = JSONValue.object(["password": .string(Self.password)])
    let connect = try SocketIOPacket(type: .connect, data: auth).encode()
    let reply = Task { await engine.receive(sid: "SID", packets: ["4" + connect]) }

    var arrivals = entered.makeAsyncIterator()
    _ = await arrivals.next()
    await engine.close(sid: "SID")
    releaseSignal.yield()

    let packets = await reply.value.packets
    #expect(await sockets.connectionCount == 0, "a collected session came back as a target")
    #expect(await engine.sessionCount == 0)
    #expect(!packets.contains { $0.hasPrefix("40{\"sid\"") }, "a collected session was answered")
  }

  @Test("The broadcaster's view of the table is the engine's")
  func directoryFollowsTheEngine() async {
    let sockets = SocketServer(negotiator: .legacyOnly())
    let digest = PasswordDigest(Self.password)
    let engine = EngineIOServer(
      server: sockets,
      chain: {
        AuthenticationChain(schemes: [SocketHandshakeScheme(passwordProvider: { digest })])
      },
      makeSessionID: { "SID" }
    )
    _ = await engine.open(
      query: ["EIO": "4", "transport": "polling", "password": Self.password], clientAddress: nil)
    #expect(sockets.sessions.targetCount == 0, "a session is a target only once it CONNECTs")

    _ = await engine.receive(sid: "SID", packets: ["40"])
    #expect(sockets.sessions.targetCount == 1)

    await engine.closeAll()
    #expect(sockets.sessions.targetCount == 0)
  }

  // MARK: - Overflow

  @Test("A replay client whose queue overflowed is told to resync on its next delivery")
  func overflowMarksAReplayClient() async {
    let session = EngineIOSession(
      id: SocketID("SID"), options: SocketClientOptions(wantsReplay: true), queueLimit: 4)
    for index in 0..<20 { await session.send("4\(index)") }

    let drained = await session.drain(waitingUpTo: .zero)
    #expect(drained.first == #"42["resync-required",{"dropped":16}]"#)
    #expect(Array(drained.dropFirst()) == ["416", "417", "418", "419"])

    // Said once per overflow, not on every delivery after it.
    await session.send("420")
    #expect(await session.drain(waitingUpTo: .zero) == ["420"])
  }

  @Test("An upgrade carries the marker when the overflow happened on polling")
  func upgradeCarriesTheMarker() async {
    let session = EngineIOSession(
      id: SocketID("SID"), options: SocketClientOptions(wantsReplay: true), queueLimit: 2)
    for index in 0..<3 { await session.send("4\(index)") }

    #expect(await session.upgrade() == [#"42["resync-required",{"dropped":1}]"#, "41", "42"])
  }

  @Test("A client that did not ask for replay is sent exactly what it was always sent")
  func defaultClientGetsNoMarker() async {
    let session = EngineIOSession(
      id: SocketID("SID"), options: SocketClientOptions(), queueLimit: 4)
    for index in 0..<20 { await session.send("4\(index)") }
    #expect(await session.drain(waitingUpTo: .zero) == ["416", "417", "418", "419"])
  }

  // MARK: - Credentials

  @Test("A socket credential is presented on the socket path, normalized")
  func presentationIsNormalized() {
    let presentation = SocketHandshakeScheme.presentation(
      query: ["EIO": "4", "guid": Self.password, "token": "ignored"])
    #expect(presentation.path == "/socket.io/")
    #expect(presentation.queryParameters == ["password": Self.password])
  }
}
