//  SocketEndToEndTests
//  A real client, a real port, over both transports.
//
//  Everything in SocketTransportTests drives the state machine directly. This drives it the
//  way a Socket.IO client does (an HTTP GET with no sid, then a POST carrying `40`, then a
//  GET that blocks until an event arrives) because the gap this closes was never in the
//  protocol logic. It was that nothing served the protocol at all: `/socket.io/` 404'd, and
//  every unit test in the module passed.

import BBAuth
import BBCore
import BBEvents
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBSerialization
import BBSettings
import BBSocketIO
import BBTestHTTP
import Foundation
import Hummingbird
import Testing

@Suite("Socket transport over the wire", .serialized)
struct SocketEndToEndTests {

  private static let password = "hunter2hunter2"

  private func withServer(
    password: String = SocketEndToEndTests.password,
    _ body: (Int, SocketServer, EngineIOServer) async throws -> Void
  ) async throws {
    let sockets = TestSocketStack(password: password)
    try await TestHTTPServer.run(
      // A real handler for the one route the HTTP half of these tests calls, so a 200
      // means "authenticated and served" rather than "reached the 501 placeholder".
      registry: TestHTTPServer.registry(.generalPing) { _ in .data(.string("pong")) },
      authentication: .password(password),
      sockets: sockets
    ) { port in
      try await body(port, sockets.server, sockets.engine)
    }
  }

  private static func get(port: Int, query: String) async throws -> (String, Int) {
    let reply = try await TestHTTPServer.send(port: port, path: "/socket.io/?\(query)")
    return (reply.text, reply.status)
  }

  private static func post(port: Int, query: String, body: String) async throws -> String {
    try await postWithStatus(port: port, query: query, body: Data(body.utf8)).0
  }

  /// No content type, as a polling client sends none: the body is Engine.IO packets.
  private static func postWithStatus(
    port: Int, query: String, body: Data
  ) async throws -> (String, Int) {
    let reply = try await TestHTTPServer.send(
      port: port, method: "POST", path: "/socket.io/?\(query)", body: body, contentType: nil)
    return (reply.text, reply.status)
  }

  // MARK: - What an inbound poll may cost

  @Test("An oversized POST body is refused rather than buffered")
  func oversizedPostIsRefused() async throws {
    // Not `maxPayload`, 100 MB, which is the wrong side of the connection: that number is the
    // websocket FRAME ceiling and the limit on what the server batches BACK to a client.
    // Collecting up to 100 MB and copying it into a `String` costs ~200 MB per request,
    // before anything has checked the caller, on a server whose stated idle budget is 60 MB.
    try await withServer { port, _, _ in
      let open = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)")
      let sid = try Self.sessionID(from: open.0)

      let oversized = Data(
        repeating: UInt8(ascii: "a"), count: SocketIOTransport.maximumInbound + 1)
      let (_, status) = try await Self.postWithStatus(
        port: port, query: "EIO=4&transport=polling&sid=\(sid)", body: oversized)

      #expect(status == 413, "an over-large poll body should be refused, not buffered")
    }
  }

  @Test("A legitimate control packet is well inside the ceiling")
  func ordinaryPostIsAccepted() async throws {
    // The other half: the new ceiling must not refuse anything a real client sends. What a
    // client POSTs here is a handful of Engine.IO control packets — a CONNECT carrying an
    // `auth` object, a PONG, a disconnect — none of which is close to a kilobyte.
    try await withServer { port, _, _ in
      let open = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)")
      let sid = try Self.sessionID(from: open.0)

      let (body, status) = try await Self.postWithStatus(
        port: port, query: "EIO=4&transport=polling&sid=\(sid)", body: Data("3".utf8))

      #expect(status == 200)
      #expect(body == "ok")
    }
  }

  @Test("An unknown session is refused before the body is read")
  func unknownSessionIsRefusedFirst() async throws {
    // Taking the sid on trust and collecting the body first leaves `engine.receive` to
    // discover afterwards that the session does not exist. So anyone at all, with no
    // credential and no session, could make the server buffer for them.
    try await withServer { port, _, _ in
      let (_, status) = try await Self.postWithStatus(
        port: port, query: "EIO=4&transport=polling&sid=not-a-real-session",
        body: Data("3".utf8))
      #expect(status == 400, "an unknown sid is an unknown session, not an accepted POST")
    }
  }

  @Test("The inbound ceiling is sized for control packets, not for frames")
  func inboundCeilingIsSane() {
    // Stated here as well as exercised above, because the defect was a NUMBER: the value is
    // what makes the difference, and a future change that raised it back to `maxPayload`
    // would still pass every behavioral test in this file.
    #expect(SocketIOTransport.maximumInbound <= 1024 * 1024)
    #expect(SocketIOTransport.maximumInbound < EngineIOServer.Configuration().maxPayload)
  }

  /// The sid out of an OPEN packet, the way a client reads it.
  private static func sessionID(from open: String) throws -> String {
    let json = try JSONValue.parse(Data(open.dropFirst().utf8))
    return try #require(json["sid"]?.stringValue)
  }

  @Test("A client completes a handshake over polling")
  func handshakeOverPolling() async throws {
    try await withServer { port, _, _ in
      let (body, status) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)"
      )
      #expect(status == 200)
      #expect(body.hasPrefix("0{"))
      let sid = try Self.sessionID(from: body)
      #expect(!sid.isEmpty)
    }
  }

  @Test("A full connect-and-receive cycle works over polling")
  func eventReachesAPollingClient() async throws {
    // The whole point of the module, asserted once end to end: an event emitted on the
    // server comes back out of a client's HTTP poll.
    try await withServer { port, sockets, _ in
      let (open, _) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)"
      )
      let sid = try Self.sessionID(from: open)
      let query = "EIO=4&transport=polling&sid=\(sid)"

      let ack = try await Self.post(port: port, query: query, body: "40")
      #expect(ack == "ok")

      // The CONNECT reply is QUEUED by the POST and collected by the next GET; the
      // POST's own body is `ok` and nothing else. A client reads it here.
      let (connect, _) = try await Self.get(port: port, query: query)
      #expect(connect.hasPrefix("40{\"sid\""))

      // Parked before the event exists, exactly as a client's poll would be.
      async let polled = Self.get(port: port, query: query)
      try await Task.sleep(for: .milliseconds(100))

      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("MSG-E2E")]),
          notificationPayload: .null
        )
      )

      let (body, status) = try await polled
      #expect(status == 200)
      #expect(body.contains("new-message"))
      #expect(body.contains("MSG-E2E"))
      // Raw object, not envelope-wrapped.
      #expect(!body.contains("\"status\":200"))
    }
  }

  @Test("A wrong password is closed without an error packet")
  func wrongPasswordIsClosedSilently() async throws {
    try await withServer { port, sockets, _ in
      let (body, status) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=wrong"
      )
      // A successful-looking handshake followed by a bare CLOSE, which is what
      // `socket.disconnect()` produces. Clients stop on this and retry a
      // CONNECT_ERROR, so the difference decides whether a wrong password is a
      // reconnect loop.
      #expect(status == 200)
      #expect(body.hasSuffix("\u{1e}1"))
      #expect(await sockets.connectionCount == 0)
    }
  }

  @Test("An unknown session is refused with Engine.IO code 1")
  func unknownSessionIsRefused() async throws {
    try await withServer { port, _, _ in
      let (body, status) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&sid=nonexistent"
      )
      #expect(status == 400)
      #expect(body.contains("\"code\":1"))
    }
  }

  @Test("Several clients connect at once and all receive the same event")
  func concurrentClientsAllReceive() async throws {
    // The install this ships into serves a phone and two desktops simultaneously. One
    // client's session must not disturb another's, and a broadcast goes to every one.
    try await withServer { port, sockets, _ in
      var sids: [String] = []
      for _ in 0..<3 {
        let (open, _) = try await Self.get(
          port: port, query: "EIO=4&transport=polling&password=\(Self.password)"
        )
        let sid = try Self.sessionID(from: open)
        _ = try await Self.post(
          port: port, query: "EIO=4&transport=polling&sid=\(sid)", body: "40"
        )
        sids.append(sid)
      }
      #expect(Set(sids).count == 3, "sessions must be distinct")
      #expect(await sockets.connectionCount == 3)

      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("FANOUT")]),
          notificationPayload: .null
        )
      )

      for sid in sids {
        let (body, _) = try await Self.get(
          port: port, query: "EIO=4&transport=polling&sid=\(sid)"
        )
        #expect(body.contains("FANOUT"), "client \(sid) missed the broadcast")
      }
    }
  }

  @Test("The REST API still answers on the same port")
  func restAndSocketShareThePort() async throws {
    // One port, both surfaces, as today. Mounting the socket must not shadow `/api/v1`,
    // and installing the websocket upgrade channel must not change ordinary responses.
    try await withServer { port, _, _ in
      let url = URL(string: "http://127.0.0.1:\(port)/api/v1/ping")!
      let (_, response) = try await URLSession.shared.data(from: url)
      let status = (response as? HTTPURLResponse)?.statusCode
      // 401 because this harness installs no auth scheme; the point is that it is
      // routed and answered, not 404.
      #expect(status == 401)
    }
  }

  /// The end-to-end version of ComplexPasswordTests: over a real socket, through the real
  /// query parser, on both surfaces at once.
  @Test("An awkward password authenticates over HTTP and the socket alike")
  func awkwardPasswordsWorkOnBothSurfaces() async throws {
    // `%20` and `+` are the two that have historically been mangled, and `&` is the one
    // that breaks query parsing outright if the client does not encode it.
    for password in ["p@ss word+1!", "a%20b", "you&me", "100%sure", "🔒emoji"] {
      let encoded =
        password.addingPercentEncoding(
          withAllowedCharacters: CharacterSet(
            charactersIn:
              "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
          )
        ) ?? password

      try await withServer(password: password) { port, _, _ in
        // The socket handshake must not be followed by a CLOSE.
        let (body, _) = try await Self.get(
          port: port, query: "EIO=4&transport=polling&password=\(encoded)"
        )
        #expect(
          !body.hasSuffix("\u{1e}1"),
          "the socket rejected \(password.debugDescription)"
        )

        // And the same value over HTTP.
        let url = URL(string: "http://127.0.0.1:\(port)/api/v1/ping?password=\(encoded)")!
        let (_, response) = try await URLSession.shared.data(from: url)
        #expect(
          (response as? HTTPURLResponse)?.statusCode == 200,
          "HTTP rejected \(password.debugDescription)"
        )
      }
    }
  }

  @Test("A password can be supplied in the CONNECT auth payload instead of the URL")
  func connectAuthOverTheWire() async throws {
    // The recommended path for anything awkward: the password crosses as JSON in a
    // packet body and never touches a URL at all.
    let password = "p@ss word+1!%20&x=y"
    try await withServer(password: password) { port, sockets, _ in
      let (open, _) = try await Self.get(port: port, query: "EIO=4&transport=polling")
      let sid = try Self.sessionID(from: open)
      let query = "EIO=4&transport=polling&sid=\(sid)"

      // No credential in the handshake, so the session is deferred rather than closed.
      #expect(!open.hasSuffix("\u{1e}1"))

      let auth = #"40{"password":"p@ss word+1!%20&x=y"}"#
      _ = try await Self.post(port: port, query: query, body: auth)

      let (connect, _) = try await Self.get(port: port, query: query)
      #expect(connect.hasPrefix("40{\"sid\""), "auth payload was refused: \(connect)")
      #expect(await sockets.connectionCount == 1)
    }
  }

  /// The websocket frame ceiling was the reference's 100 MB, on a socket that takes nothing
  /// from a client but control packets, and NIO buffers a whole frame before anything checks
  /// the sender: anyone who could reach the port could make the server hold 100 MB per
  /// connection without a password. This connects WITHOUT one.
  @Test("An oversized websocket frame closes the connection rather than being buffered")
  func oversizedFrameIsRefused() async throws {
    try await withServer { port, _, _ in
      let client = try await RawWebSocket.connect(
        port: port, path: "/socket.io/?EIO=4&transport=websocket")
      defer { client.close() }
      #expect(try await client.receive().hasPrefix("0{"))

      try? await client.send(String(repeating: "a", count: SocketIOTransport.maximumInbound + 1))
      await #expect(throws: (any Error).self, "the oversized frame was accepted") {
        _ = try await client.receive()
      }
    }
  }

  @Test("A websocket client is upgraded and receives events")
  func eventReachesAWebSocketClient() async throws {
    // EIO3 clients can be configured websocket-only and never poll, so a websocket
    // request with no sid has to be a handshake rather than an error.
    try await withServer { port, sockets, engine in
      let client = try await RawWebSocket.connect(
        port: port,
        path: "/socket.io/?EIO=4&transport=websocket&password=\(Self.password)"
      )
      defer { client.close() }

      let open = try await client.receive()
      #expect(open.hasPrefix("0{"))

      try await client.send("40")
      let connect = try await client.receive()
      #expect(connect.hasPrefix("40{"))
      #expect(await sockets.connectionCount == 1)

      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("WS-1")]),
          notificationPayload: .null
        )
      )

      let event = try await client.receive()
      #expect(event.hasPrefix("42"))
      #expect(event.contains("WS-1"))
      _ = engine
    }
  }

  @Test("Polling-to-websocket upgrade delivers events queued during probe without dropping them")
  func pollingUpgradeDeliversQueuedEvents() async throws {
    try await withServer { port, sockets, _ in
      let (open, _) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)")
      let sid = try Self.sessionID(from: open)
      let pollQuery = "EIO=4&transport=polling&sid=\(sid)"

      _ = try await Self.post(port: port, query: pollQuery, body: "40")
      let (connect, _) = try await Self.get(port: port, query: pollQuery)
      #expect(connect.hasPrefix("40{\"sid\""))

      let ws = try await RawWebSocket.connect(
        port: port, path: "/socket.io/?EIO=4&transport=websocket&sid=\(sid)")
      defer { ws.close() }

      try await ws.send("2probe")
      #expect(try await ws.receive() == "3probe")

      // Broadcast AFTER `3probe` and BEFORE `5` (`UPGRADE`): must stay queued until `5`
      // arrives and then flush onto the websocket rather than being dropped.
      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("QUEUED-DURING-PROBE")]),
          notificationPayload: .null
        )
      )

      try await ws.send("5")
      let queued = try await ws.receive()
      #expect(queued.contains("QUEUED-DURING-PROBE"))

      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("AFTER-UPGRADE")]),
          notificationPayload: .null
        )
      )
      let live = try await ws.receive()
      #expect(live.contains("AFTER-UPGRADE"))
    }
  }

  @Test("A probe websocket that drops before UPGRADE leaves the polling session alive")
  func abortedProbePreservesPollingSession() async throws {
    try await withServer { port, sockets, _ in
      let (open, _) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&password=\(Self.password)")
      let sid = try Self.sessionID(from: open)
      let pollQuery = "EIO=4&transport=polling&sid=\(sid)"

      _ = try await Self.post(port: port, query: pollQuery, body: "40")
      let (connect, _) = try await Self.get(port: port, query: pollQuery)
      #expect(connect.hasPrefix("40{\"sid\""))

      let ws = try await RawWebSocket.connect(
        port: port, path: "/socket.io/?EIO=4&transport=websocket&sid=\(sid)")
      try await ws.send("2probe")
      #expect(try await ws.receive() == "3probe")
      // Drop the candidate websocket without ever sending `5` (`UPGRADE`).
      ws.close()

      // The existing polling session must stay registered and deliver subsequent broadcasts.
      await sockets.broadcast(
        ServerEvent(
          name: .newMessage,
          fullPayload: .object(["guid": .string("POLLING-STILL-ALIVE")]),
          notificationPayload: .null
        )
      )
      let (body, status) = try await Self.get(port: port, query: pollQuery)
      #expect(status == 200)
      #expect(body.contains("POLLING-STILL-ALIVE"))
      #expect(await sockets.connectionCount == 1)
    }
  }

  @Test("A direct EIO3 websocket with since= receives replayed events instead of discarding them")
  func directEIO3WebSocketPreservesReplayQueue() async throws {
    try await withServer { port, sockets, _ in
      // Establish a baseline sequence through an EIO4 replay handshake so the direct EIO3
      // websocket can request `since=` from this server run's clock origin.
      let (open, _) = try await Self.get(
        port: port, query: "EIO=4&transport=polling&replay=1&password=\(Self.password)")
      let sid = try Self.sessionID(from: open)
      let pollQuery = "EIO=4&transport=polling&sid=\(sid)"
      _ = try await Self.post(port: port, query: pollQuery, body: "40")
      let (connectBody, _) = try await Self.get(port: port, query: pollQuery)
      let connectJSON = try JSONValue.parse(Data(connectBody.dropFirst(2).utf8))
      let baseline = try #require(connectJSON["seq"]?.intValue)

      await sockets.broadcast(
        ServerEvent(
          name: .chatReadStatusChanged,
          fullPayload: .object(["chatGuid": .string("iMessage;-;+12025550143")]),
          notificationPayload: .null
        )
      )

      let ws = try await RawWebSocket.connect(
        port: port,
        path: "/socket.io/?EIO=3&transport=websocket&since=\(baseline)&password=\(Self.password)"
      )
      defer { ws.close() }

      #expect(try await ws.receive().hasPrefix("0{"))
      #expect(try await ws.receive() == "40")
      let replayed = try await ws.receive()
      #expect(replayed.contains("chat-read-status-changed"))
      #expect(replayed.contains("\"seq\":\(baseline + 1)"))
    }
  }
}

/// A minimal websocket client.
///
/// `URLSessionWebSocketTask` rather than a dependency: the test needs to speak RFC 6455 to
/// our own server, and pulling in a client library to prove the server works would test the
/// two against each other rather than against the protocol.
private final class RawWebSocket: @unchecked Sendable {

  private let task: URLSessionWebSocketTask

  private init(task: URLSessionWebSocketTask) {
    self.task = task
  }

  static func connect(port: Int, path: String) async throws -> RawWebSocket {
    let url = try #require(URL(string: "ws://127.0.0.1:\(port)\(path)"))
    let task = URLSession.shared.webSocketTask(with: url)
    task.resume()
    return RawWebSocket(task: task)
  }

  func send(_ text: String) async throws {
    try await task.send(.string(text))
  }

  func receive() async throws -> String {
    switch try await task.receive() {
    case .string(let text): text
    case .data(let data): String(decoding: data, as: UTF8.self)
    @unknown default: ""
    }
  }

  func close() {
    task.cancel(with: .normalClosure, reason: nil)
  }
}
