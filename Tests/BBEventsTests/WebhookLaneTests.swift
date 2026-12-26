//  WebhookLaneTests
//  One webhook that does not answer delays only itself, and stops being tried on every event.
//
//  A sink that awaits every matching webhook per event before the bus hands it the next lets
//  an endpoint that never answers cost every other webhook its timeout on every event. What
//  is pinned here is behavior, driven by a transport the test controls and a clock it moves
//  by hand: nothing sleeps.

import BBCore
import BBDiagnostics
import BBEvents
import BBHTTPClient
import BBTestCore
import BBTestSupport
import Foundation
import Testing

/// A transport whose endpoints the test scripts: one can be held (it never answers until the
/// test opens it, and ignores cancellation, as a black-holed connection does), one can be told
/// to fail, and everything posted is recorded per URL, in order.
private actor ScriptedTransport: HTTPTransport {
  private(set) var posts: [String: [Data]] = [:]
  private(set) var attempts: [String: Int] = [:]
  private var failing: Set<String> = []
  private var held: [String: OnceContinuation<Void>] = [:]

  func hold(_ url: String) -> OnceContinuation<Void> {
    let gate = OnceContinuation<Void>()
    held[url] = gate
    return gate
  }

  func fail(_ url: String, _ failing: Bool = true) {
    if failing { self.failing.insert(url) } else { self.failing.remove(url) }
  }

  func posts(to url: String) -> [Data] { posts[url] ?? [] }
  func attempts(at url: String) -> Int { attempts[url] ?? 0 }

  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    let (url, body) = (request.url.absoluteString, request.body ?? Data())
    attempts[url, default: 0] += 1
    // `value()` throws only an error it was resumed with, and a gate is only opened.
    if let gate = held[url] { try? await gate.value() }
    if failing.contains(url) { return HTTPResponse(status: 503) }
    posts[url, default: []].append(body)
    return HTTPResponse(status: 200)
  }
}

/// The webhook list, which the test edits as the API would.
private actor Table {
  var targets: [WebhookTarget]
  init(_ targets: [WebhookTarget]) { self.targets = targets }
  func remove(_ id: Int64) { targets.removeAll { $0.id == id } }
}

private let dead = "https://dead.example.com/hook"
private let healthy = "https://healthy.example.com/hook"

private func message(_ text: String) -> ServerEvent {
  ServerEvent(name: .newMessage, fullPayload: .object(["text": .string(text)]))
}

/// The `text` of every body posted, in order.
private func texts(_ bodies: [Data]) throws -> [String] {
  try bodies.map { body in
    let object = try JSONSerialization.jsonObject(with: body) as? [String: Any]
    let data = object?["data"] as? [String: Any]
    return data?["text"] as? String ?? ""
  }
}

@Suite("Webhook lanes")
struct WebhookLaneTests {

  @Test("A black-holed webhook does not delay another, and each keeps its order")
  func deadTargetDelaysOnlyItself() async throws {
    let transport = ScriptedTransport()
    let gate = await transport.hold(dead)
    let table = Table([
      WebhookTarget(id: 1, url: dead, events: ["*"]),
      WebhookTarget(id: 2, url: healthy, events: ["*"]),
    ])
    let sink = WebhookSink(targets: { await table.targets }, transport: transport)

    for index in 1...3 { try await sink.deliver(message("BB test \(index)")) }

    // All three reach the healthy endpoint while the dead one is still on its first.
    try await waitUntil("the healthy webhook's three deliveries") {
      await transport.posts(to: healthy).count == 3
    }
    #expect(
      try texts(await transport.posts(to: healthy)) == ["BB test 1", "BB test 2", "BB test 3"])
    #expect(await transport.attempts(at: dead) == 1)
    #expect(await sink.backlog == 3)

    gate.resume(returning: ())
    await sink.settle()
    #expect(try texts(await transport.posts(to: dead)) == ["BB test 1", "BB test 2", "BB test 3"])
  }

  private static func json(_ body: Data) throws -> NSDictionary {
    try JSONSerialization.jsonObject(with: body) as? NSDictionary ?? [:]
  }

  /// The body is the one the test send posts: a lane changes when it is sent, never what.
  @Test("What a lane posts is exactly what WebhookDelivery.send posts")
  func bytesUnchanged() async throws {
    let target = WebhookTarget(id: 1, url: healthy, events: ["*"])
    let viaSink = ScriptedTransport()
    let sink = WebhookSink(targets: { [target] }, transport: viaSink)
    try await sink.deliver(message("BB test bytes"))
    await sink.settle()

    let direct = ScriptedTransport()
    try await WebhookDelivery.send(
      message("BB test bytes"), to: target, negotiator: .legacyOnly(), transport: direct)
    // Compared as JSON rather than as bytes: the serializer writes an object's keys in the
    // dictionary's order, which two encodings of one event need not share.
    let laned = try await viaSink.posts(to: healthy).map(Self.json)
    let sent = try await direct.posts(to: healthy).map(Self.json)
    #expect(laned.count == 1)
    #expect(laned == sent)
  }

  /// A webhook that keeps failing is paused at the alert's threshold, so the alert can say so,
  /// and probed at a doubling interval rather than tried on every event.
  @Test("A persistently failing webhook is paused, probed, and closed by a success")
  func breaker() async throws {
    let transport = ScriptedTransport()
    await transport.fail(dead)
    let clock = ManualClock()
    let alerts = RecordingAlerts()
    let tracker = WebhookDeliveryTracker()
    let breaker = WebhookBreaker.standard
    let sink = WebhookSink(
      targets: { [WebhookTarget(id: 1, url: dead, events: ["*"])] },
      transport: transport, alerts: alerts, deliveries: tracker, clock: clock)

    func send(_ count: Int) async throws {
      for _ in 0..<count { try await sink.deliver(message("BB test breaker")) }
      await sink.settle()
    }

    // Up to the threshold, every event is tried.
    try await send(breaker.opensAfter)
    #expect(await transport.attempts(at: dead) == breaker.opensAfter)
    let raised = await alerts.alerts
    #expect(raised.count == 1)
    #expect(raised.first?.body.contains("failed \(breaker.opensAfter) times in a row") == true)
    #expect(raised.first?.body.contains("Other webhooks are not affected") == true)

    // Paused: nothing is attempted until the pause has passed.
    try await send(5)
    #expect(await transport.attempts(at: dead) == breaker.opensAfter)

    // The first event after the pause is a probe; it fails, and the pause doubles.
    clock.advance(by: breaker.initialPause + .seconds(1))
    try await send(3)
    #expect(await transport.attempts(at: dead) == breaker.opensAfter + 1)
    clock.advance(by: breaker.initialPause + .seconds(1))
    try await send(1)
    #expect(
      await transport.attempts(at: dead) == breaker.opensAfter + 1,
      "the second pause is twice the first")

    // The endpoint recovers; the next probe succeeds and closes the breaker.
    await transport.fail(dead, false)
    clock.advance(by: breaker.initialPause * 2)
    try await send(3)
    #expect(await transport.posts(to: dead).count == 3)
    #expect(await tracker.state(for: 1)?.consecutiveFailures == 0)
    // One alert for the whole episode.
    #expect(await alerts.alerts.count == 1)
  }

  /// The row, the alert and the breaker read one counter, so a test send that succeeds (the
  /// endpoint just answered) ends the pause as well as the streak.
  @Test("A successful test send closes the breaker")
  func testSendCloses() async throws {
    let transport = ScriptedTransport()
    await transport.fail(dead)
    let tracker = WebhookDeliveryTracker()
    let clock = ManualClock()
    let sink = WebhookSink(
      targets: { [WebhookTarget(id: 1, url: dead, events: ["*"])] },
      transport: transport, deliveries: tracker, clock: clock)
    for _ in 0..<WebhookBreaker.standard.opensAfter {
      try await sink.deliver(message("BB test probe"))
    }
    await sink.settle()

    await transport.fail(dead, false)
    await tracker.record(id: 1, url: dead, event: "hello-world", outcome: .delivered, at: clock.now)
    try await sink.deliver(message("BB test after"))
    await sink.settle()
    #expect(try texts(await transport.posts(to: dead)) == ["BB test after"])
  }

  @Test("The pause doubles from its first length and stops at its ceiling")
  func pauseSchedule() {
    let breaker = WebhookBreaker(
      opensAfter: 3, initialPause: .seconds(30), maximumPause: .seconds(100))
    #expect(breaker.pause(afterConsecutiveFailures: 2) == nil)
    #expect(breaker.pause(afterConsecutiveFailures: 3) == .seconds(30))
    #expect(breaker.pause(afterConsecutiveFailures: 4) == .seconds(60))
    #expect(breaker.pause(afterConsecutiveFailures: 5) == .seconds(100))
    #expect(breaker.pause(afterConsecutiveFailures: 500) == .seconds(100))
  }

  @Test("A deleted webhook gets nothing more, including what was queued for it")
  func deletedTargetIsRetired() async throws {
    let transport = ScriptedTransport()
    let gate = await transport.hold(dead)
    let table = Table([
      WebhookTarget(id: 1, url: dead, events: ["*"]),
      WebhookTarget(id: 2, url: healthy, events: ["*"]),
    ])
    let sink = WebhookSink(targets: { await table.targets }, transport: transport)
    try await sink.deliver(message("BB test 1"))
    try await sink.deliver(message("BB test 2"))
    // The first is in flight on the held endpoint, the second queued behind it.
    try await waitUntil("the first post to the held webhook") {
      await transport.attempts(at: dead) == 1
    }

    await table.remove(1)
    try await sink.deliver(message("BB test 3"))
    gate.resume(returning: ())
    await sink.settle()

    #expect(await transport.attempts(at: dead) == 1)
    #expect(await transport.posts(to: healthy).count == 3)
    #expect(await sink.backlog == 0)
  }

  @Test("reconcileTargets cancels deleted lanes and forgets their tracker state immediately")
  func reconcileTargetsRetiresAndForgets() async throws {
    let transport = ScriptedTransport()
    let gate = await transport.hold(dead)
    let tracker = WebhookDeliveryTracker()
    await tracker.record(id: 1, url: dead, event: "new-message", outcome: .failed("HTTP 500"))
    await tracker.record(id: 2, url: healthy, event: "new-message", outcome: .delivered)
    let table = Table([
      WebhookTarget(id: 1, url: dead, events: ["*"]),
      WebhookTarget(id: 2, url: healthy, events: ["*"]),
    ])
    let sink = WebhookSink(
      targets: { await table.targets }, transport: transport, deliveries: tracker)

    try await sink.deliver(message("BB test 1"))
    try await sink.deliver(message("BB test 2"))
    try await waitUntil("the first post to the held webhook") {
      await transport.attempts(at: dead) == 1
    }

    // Delete webhook 1 without delivering any subsequent event.
    await sink.reconcileTargets(keeping: [2])
    gate.resume(returning: ())
    await sink.settle()

    #expect(await transport.attempts(at: dead) == 1)
    #expect(await tracker.state(for: 1) == nil)
    #expect(await tracker.state(for: 2) != nil)
  }
}
