//  EventBusTests
//
//  Three things are being guarded:
//    1. Default-off enforcement: a default server emits legacy-v1 to every target no matter
//       what a client advertises. "Available but unused" drifts into "used" without a test.
//    2. The bus suppresses nothing: every sink is offered every event, and the only per-event
//       rule it applies is pacing. The push suppressions are Firebase's own subscription.
//    3. A slow subscriber must not delay ingestion, and a shutdown must not wait for one
//       for ever. This is the property every `EventSink` relies on.

import BBCore
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBEvents

// MARK: - Doubles

func makeEvent(
  _ name: EventName,
  full: JSONValue = .object(["full": .bool(true), "text": .string("hi")]),
  notification: JSONValue = .object(["text": .string("hi")])
) -> ServerEvent {
  ServerEvent(name: name, fullPayload: full, notificationPayload: notification)
}

// MARK: - Routing

@Suite("Event routing")
struct EventRoutingTests {

  /// The rate limit stays on the event, whatever it is delivered over: it is the
  /// reference's pacing between a batch's items.
  @Test("FindMy locations are paced, and nothing else is")
  func pacing() {
    #expect(EventPacing.minimumInterval(for: .newFindMyLocation) == .milliseconds(250))
    for name in [
      EventName.newMessage, .updatedMessage, .groupNameChange, .incomingFaceTime,
      .typingIndicator, .iMessageAliasesRemoved,
    ] {
      #expect(EventPacing.minimumInterval(for: name) == nil, "\(name) should not be paced")
    }
  }

  /// The reference's two push suppressions are asserted at their home,
  /// `FirebaseProvider.referenceSubscription`; see `NotificationSubscriptionTests`. What is
  /// asserted here is that the BUS does not apply them, because doing so took them away from
  /// every other notification transport too: ntfy is a webhook under v1 and receives both.
  @Test("The bus offers the reference's push-suppressed events to every sink")
  func typingIndicatorReachesEveryLane() async {
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    let push = RecordingSink(id: .push)
    let webhook = RecordingSink(id: .webhook)
    for sink in [socket, push, webhook] { await bus.register(sink) }

    await bus.emit(makeEvent(.typingIndicator))
    await bus.emit(makeEvent(.newFindMyLocation), rateLimitKey: "device-a")
    await bus.flushPending(within: .seconds(5))

    for sink in [socket, push, webhook] {
      #expect(await sink.names() == [.typingIndicator, .newFindMyLocation], "\(sink.id)")
    }
  }

  @Test("The rate limit is keyed, so a busy chat cannot starve a quiet one")
  func rateLimitIsKeyed() async {
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)

    // A pinned instant, not the wall clock. Emitting three times and trusting them to
    // land inside 250ms works until the machine is busy, at which point the second emit
    // genuinely falls outside the window and the test fails for a reason unrelated to
    // what it is checking.
    let instant = ContinuousClock.now
    await bus.emit(makeEvent(.newFindMyLocation), rateLimitKey: "device-a", now: instant)
    await bus.settle()
    await bus.emit(
      makeEvent(.newFindMyLocation), rateLimitKey: "device-a",
      now: instant.advanced(by: .milliseconds(10))
    )
    await bus.emit(makeEvent(.newFindMyLocation), rateLimitKey: "device-b", now: instant)
    await bus.settle()

    // Device A's first position and device B's: B is not held behind A.
    #expect(await socket.names().count == 2)

    // A's second position is COALESCED, not dropped: it is delivered once the window
    // passes. A position discarded leaves every client holding a stale one.
    await bus.flushPending(within: .seconds(5))
    #expect(await socket.names().count == 3)
  }

  /// The reference emits every item of a FindMy batch, paced 250ms apart. One bucket shared
  /// by every device delivered the first position and the newest, and every device in
  /// between kept a stale position on every client.
  @Test("A burst of positions from many devices delivers one per device")
  func findMyBurstDeliversEveryDevice() async {
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)

    let instant = ContinuousClock.now
    for device in 0..<10 {
      await bus.emit(
        makeEvent(.newFindMyLocation), rateLimitKey: "device-\(device)", now: instant)
    }
    await bus.flushPending(within: .seconds(5))
    await bus.settle()

    #expect(await socket.names().count == 10)
  }

  @Test("Each interval gets its own limiter, so the first one built does not set everyone's")
  func limiterPerInterval() async {
    let bus = EventBus()
    let quarterSecond = await bus.limiter(for: .milliseconds(250))
    let oneSecond = await bus.limiter(for: .seconds(1))
    #expect(await quarterSecond.interval == .milliseconds(250))
    #expect(await oneSecond.interval == .seconds(1))
    // And reused: a fresh limiter per call would make every event look like the first.
    let reusedQuarterSecond = await bus.limiter(for: .milliseconds(250)) === quarterSecond
    #expect(reusedQuarterSecond)
  }
}

// MARK: - Projections

@Suite("Payload projections")
struct ProjectionTests {

  @Test("The socket gets the full payload and push gets the trimmed one")
  func projectionsDiffer() async {
    // Mixing these up is the most likely way to break clients while every test passes:
    // the notification variant sheds ~18 fields, and a socket client reads them.
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    let push = RecordingSink(id: .push, projection: .notification)
    await bus.register(socket)
    await bus.register(push)

    await bus.emit(makeEvent(.newMessage))
    await bus.settle()

    guard case .object(let socketPayload)? = await socket.payloads.first,
      case .object(let pushPayload)? = await push.payloads.first
    else {
      Issue.record("Expected both sinks to receive an object")
      return
    }
    #expect(socketPayload["full"] != nil)
    #expect(pushPayload["full"] == nil)
  }

  @Test("An event with no separate notification payload uses the full one")
  func projectionsCoincide() {
    let event = ServerEvent(name: .helloWorld, fullPayload: .null)
    #expect(event.payload(for: .full) == event.payload(for: .notification))
  }
}

// MARK: - Sink independence

@Suite("Sink independence")
struct SinkIndependenceTests {

  @Test("emit returns before delivery, and each lane keeps its order")
  func emitDoesNotWaitAndLanesAreOrdered() async {
    // The message poller emits from its loop. If emit waited for delivery, one slow
    // webhook would hold back the next new-message event for every socket client.
    //
    // Not timed: the sink cannot finish until the test releases it, so both emits returning
    // with nothing delivered is the proof. An emit that waited would wait out the delivery
    // timeout and the delivery with it, and the order check below would find nothing.
    let bus = EventBus(deliveryTimeout: .seconds(5))
    let slow = RecordingSink(id: .webhook)
    await slow.hold()
    await bus.register(slow)

    await bus.emit(makeEvent(.newMessage))
    await bus.emit(makeEvent(.updatedMessage))
    #expect(await slow.names().isEmpty, "a delivery finished before the sink was released")

    await slow.release()
    await bus.settle()
    #expect(await slow.names() == [.newMessage, .updatedMessage])
  }

  @Test("settle on an idle bus returns at once")
  func settleWhenIdle() async {
    let bus = EventBus()
    await bus.register(RecordingSink(id: .socket, projection: .full))
    await bus.settle()
    #expect(await bus.activeSinks == [.socket])
  }

  @Test("One sink hanging does not block another")
  func slowSinkDoesNotBlockOthers() async {
    // A webhook endpoint that hangs must not delay socket delivery. Each sink has its own
    // lane with a per-event timeout, so the socket lands while the webhook waits.
    let bus = EventBus(deliveryTimeout: .milliseconds(200))
    let socket = RecordingSink(id: .socket, projection: .full)
    let webhook = RecordingSink(id: .webhook)
    await webhook.setDelay(.seconds(30))
    await bus.register(socket)
    await bus.register(webhook)

    let started = ContinuousClock.now
    await bus.emit(makeEvent(.newMessage))
    await bus.settle()
    let elapsed = ContinuousClock.now - started

    #expect(await socket.names() == [.newMessage])
    #expect(await webhook.names().isEmpty, "The slow sink should have timed out")
    #expect(elapsed < .seconds(5), "The bus waited on the hung sink for \(elapsed)")
  }

  @Test("A sink that throws does not affect its siblings")
  func throwingSinkIsIsolated() async {
    struct FailingSink: EventSink {
      let id = SinkID("failing")
      func accepts(_ event: ServerEvent) async -> Bool { true }
      func deliver(_ event: ServerEvent) async throws {
        struct Boom: Error {}
        throw Boom()
      }
    }

    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)
    await bus.register(FailingSink())

    await bus.emit(makeEvent(.newMessage))
    await bus.settle()
    #expect(await socket.names() == [.newMessage])
  }

  @Test("An install with no push sink is a valid deployment")
  func socketOnlyInstall() async {
    // Not a degraded state. A socket-only install must emit no warnings and lose no
    // events, which is why an unconfigured sink is never registered rather than
    // registered-and-disabled.
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)

    #expect(await bus.activeSinks == [.socket])
    await bus.emit(makeEvent(.newMessage))
    await bus.settle()
    #expect(await socket.names() == [.newMessage])
  }
}

// MARK: - Shutdown

/// A sink whose delivery does not return, and does not observe cancellation, until the test
/// opens the gate: the endpoint that accepts a connection and never answers.
private struct HangingSink: EventSink {
  let id = SinkID("hanging")
  let gate = OnceContinuation<Void>()
  func accepts(_ event: ServerEvent) async -> Bool { true }
  func deliver(_ event: ServerEvent) async throws {
    // `value()` throws only an error it was resumed with, and the gate is only opened.
    try? await gate.value()
  }
}

@Suite("Shutdown flush")
struct ShutdownFlushTests {

  /// It called an unbounded settle, which waits for every queued event on every lane: a few
  /// hundred events in front of an endpoint that never answers is hours, and the services
  /// stop only after it.
  @Test("flushPending stops waiting at its deadline and counts what it abandoned")
  func flushIsBounded() async {
    // The bus's own per-event timeout is far longer than the flush's, so only the flush's
    // bound can end this wait.
    let bus = EventBus(deliveryTimeout: .seconds(600))
    let hanging = HangingSink()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(hanging)
    await bus.register(socket)

    for _ in 0..<3 { await bus.emit(makeEvent(.newMessage)) }
    let abandoned = await bus.flushPending(within: .milliseconds(200))

    // One in delivery and two behind it on the hung lane, and whatever of the socket's had
    // not drained yet (nothing, on any machine that is not wedged).
    #expect((3...6).contains(abandoned))
    hanging.gate.resume(returning: ())
    await bus.settle()
    #expect(await bus.backlog() == 0)
    #expect(await socket.names().count == 3)
  }

  @Test("A flush with nothing stuck abandons nothing")
  func flushWhenHealthy() async {
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)
    await bus.emit(makeEvent(.newMessage))
    #expect(await bus.flushPending(within: .seconds(5)) == 0)
    #expect(await socket.names() == [.newMessage])
  }
}

// MARK: - Codec negotiation

@Suite("Codec negotiation")
struct CodecNegotiationTests {

  @Test("A default server emits legacy-v1 however capable the client claims to be")
  func serverPreferenceIsACeiling() async throws {
    // THE default-off test. A client cannot opt itself into a codec the server has not
    // enabled, which is what keeps "switchable" from becoming "switched".
    let negotiator = CodecNegotiator.legacyOnly()
    let capable = TargetCapabilities(
      supportedCodecs: [.legacyV1, .referenceV2, .sealedV2],
      publicKey: Data(repeating: 7, count: 32)
    )
    #expect(negotiator.resolve(for: capable).identifier == .legacyV1)
  }

  @Test("legacy-v1 passes the payload through unchanged")
  func legacyIsTransparent() async throws {
    let event = makeEvent(.newMessage)
    let encoded = try await LegacyPayloadCodec().encode(
      event, projection: .full, capabilities: .legacy
    )
    #expect(encoded.body == event.fullPayload)
    #expect(encoded.codec == .legacyV1)
  }

  @Test("A default server advertises only what it has")
  func advertisedCodecs() {
    #expect(CodecNegotiator.legacyOnly().supportedIdentifiers == ["legacy-v1"])
  }

  @Test("sealed-v2 without a key falls back rather than failing")
  func sealedWithoutKeyFallsBack() {
    struct StubCodec: EventPayloadCodec {
      let identifier: CodecIdentifier
      func encode(
        _ event: ServerEvent, projection: PayloadProjection,
        capabilities: TargetCapabilities
      ) async throws -> EncodedPayload {
        EncodedPayload(codec: identifier, body: .null)
      }
    }

    let negotiator = CodecNegotiator(
      serverPreference: .sealedV2,
      codecs: [
        LegacyPayloadCodec(),
        StubCodec(identifier: .referenceV2),
        StubCodec(identifier: .sealedV2),
      ]
    )
    // Claims sealed-v2 but registered no public key.
    let capabilities = TargetCapabilities(supportedCodecs: [.sealedV2, .referenceV2, .legacyV1])
    #expect(negotiator.resolve(for: capabilities).identifier == .referenceV2)
  }
}

// MARK: - Webhook matching

@Suite("Webhook subscription matching")
struct WebhookMatchingTests {

  @Test("A wildcard subscription matches everything")
  func wildcard() {
    let target = WebhookTarget(id: 1, url: "https://example.com", events: ["*"])
    #expect(target.matches(.newMessage))
    #expect(target.matches(.typingIndicator))
  }

  @Test("The singular alias the UI offers matches the plural event we emit")
  func aliasMatching() {
    // The settings picker offers `imessage-alias-removed`; the event is emitted as
    // `imessage-aliases-removed`. Exact-match-only makes that subscription silently
    // dead, which is indistinguishable from a broken webhook.
    let target = WebhookTarget(
      id: 1, url: "https://example.com", events: ["imessage-alias-removed"]
    )
    #expect(target.matches(.iMessageAliasesRemoved))
  }

  @Test("An unsubscribed event does not match")
  func noMatch() {
    let target = WebhookTarget(id: 1, url: "https://example.com", events: ["new-message"])
    #expect(target.matches(.newMessage))
    #expect(!target.matches(.typingIndicator))
  }
}
