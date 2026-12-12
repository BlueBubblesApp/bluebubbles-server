//  NotificationSinkTests
//  One sink, many transports, each on its own lane.
//
//  Firebase and ntfy were two sinks with two copies of the policy, and the copies had already
//  drifted: the push sink routed `.push` and the ntfy sink routed `.webhook`, so the same
//  ntfy topic received a different event set depending on how it had been configured.
//
//  What is asserted here is the part that is easy to get wrong and invisible when it is: a
//  provider that fails or hangs must not take the others down with it, and a subscription
//  must be able to narrow without being able to widen.

import BBCore
import BBTestCore
import Foundation
import Testing

@testable import BBEvents

private actor Recorder {
  private(set) var received: [String] = []
  func record(_ name: String) { received.append(name) }

  /// What one provider received, in order. Providers are independent lanes, so the order
  /// BETWEEN them is not a property anything promises.
  func received(by providerID: String) -> [String] {
    received.filter { $0.hasPrefix("\(providerID):") }
  }
}

/// Records what it was sent, and can be told to be unready, to fail, or to hang until a gate
/// opens.
private struct RecordingProvider: NotificationProvider {
  let providerID: String
  var subscription: EventSubscription = .all
  var ready = true
  var failure: (any Error)?
  var gate: OnceContinuation<Void>?
  let recorder: Recorder

  var isReady: Bool { get async { ready } }

  func send(_ event: ServerEvent) async throws {
    // `value()` throws only an error it was resumed with, and the gate is only opened.
    if let gate { try? await gate.value() }
    if let failure { throw failure }
    await recorder.record("\(providerID):\(event.name.rawValue)")
  }
}

private struct Boom: Error {}

private func event(_ name: EventName) -> ServerEvent {
  ServerEvent(name: name, fullPayload: .object([:]))
}

extension NotificationSink {
  /// Hands one event over and waits for every provider's lane to finish with it.
  fileprivate func deliverAndSettle(_ event: ServerEvent) async throws {
    try await deliver(event)
    await settle()
  }
}

@Suite("Notification sink")
struct NotificationSinkTests {

  @Test("Every ready provider receives the event")
  func fansOutToAll() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(RecordingProvider(providerID: "firebase", recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))

    try await sink.deliverAndSettle(event(.newMessage))
    #expect(
      await recorder.received.sorted() == ["firebase:new-message", "ntfy:new-message"])
  }

  /// The reason they share a sink at all. One dead transport is one provider that logged,
  /// not one dead sink: the others still deliver.
  @Test("A provider that throws does not stop the others")
  func oneFailureDoesNotStopTheRest() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(
      RecordingProvider(providerID: "firebase", failure: Boom(), recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))

    // Does not throw: the sink absorbs it, because the bus would otherwise treat one
    // expired FCM token as a total delivery failure.
    try await sink.deliverAndSettle(event(.newMessage))
    #expect(await recorder.received == ["ntfy:new-message"])
  }

  /// They were called one after the other, per event, so an FCM request that took its whole
  /// timeout held every ntfy notification behind it. Now each has a lane.
  @Test("A provider that hangs does not delay the others")
  func oneHangDoesNotDelayTheRest() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    let gate = OnceContinuation<Void>()
    await sink.attach(RecordingProvider(providerID: "firebase", gate: gate, recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))

    try await sink.deliver(event(.newMessage))
    try await sink.deliver(event(.updatedMessage))
    // Nothing here waits on Firebase: ntfy's two arrive while it is still stuck on its first.
    try await waitUntil("ntfy's two notifications") {
      await recorder.received(by: "ntfy").count == 2
    }
    #expect(await recorder.received(by: "firebase").isEmpty)
    #expect(await sink.backlog == 2)

    gate.resume(returning: ())
    await sink.settle()
    #expect(
      await recorder.received(by: "firebase") == [
        "firebase:new-message", "firebase:updated-message",
      ])
  }

  @Test("A subscription narrows which events a provider sees")
  func subscriptionNarrows() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(
      RecordingProvider(
        providerID: "ntfy", subscription: .only([.newMessage]), recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "firebase", recorder: recorder))

    try await sink.deliverAndSettle(event(.newMessage))
    try await sink.deliverAndSettle(event(.chatReadStatusChanged))

    #expect(await recorder.received(by: "ntfy") == ["ntfy:new-message"])
    #expect(
      await recorder.received(by: "firebase") == [
        "firebase:new-message", "firebase:chat-read-status-changed",
      ])
  }

  /// `.all` is the shipping default and must mean "whatever reaches the sink", not a list
  /// someone has to keep in step with `EventName`. A new event type reaches Firebase without
  /// anyone remembering to add it, which is how it behaves today.
  @Test("The default subscription includes an event nobody enumerated")
  func allIncludesEverything() {
    #expect(EventSubscription.all.includes(.newMessage))
    #expect(EventSubscription.all.includes(EventName("an-event-invented-later")))
    #expect(!EventSubscription.only([.newMessage]).includes(.chatReadStatusChanged))
  }

  @Test("An unready provider is skipped, and the sink declines when none are ready")
  func readiness() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(
      RecordingProvider(providerID: "firebase", ready: false, recorder: recorder))

    #expect(await sink.accepts(event(.newMessage)) == false)
    try await sink.deliverAndSettle(event(.newMessage))
    #expect(await recorder.received.isEmpty)

    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))
    #expect(await sink.accepts(event(.newMessage)) == true)
  }

  /// Re-attaching replaces. A service that restarts would otherwise leave its old provider
  /// behind and every notification would go out twice.
  @Test("Re-attaching a provider replaces rather than duplicates")
  func attachIsIdempotent() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))

    try await sink.deliverAndSettle(event(.newMessage))
    #expect(await recorder.received == ["ntfy:new-message"])
    #expect(await sink.attachedProviderIDs == ["ntfy"])
  }

  @Test("Detaching one provider leaves the others delivering")
  func detachIsSurgical() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(RecordingProvider(providerID: "firebase", recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))
    await sink.detach(providerID: "ntfy")

    try await sink.deliverAndSettle(event(.newMessage))
    #expect(await recorder.received == ["firebase:new-message"])
  }

  @Test("The sink takes the notification projection")
  func projection() {
    #expect(NotificationSink().projection == .notification)
  }
}

/// Where the reference's push suppressions live, and why ntfy is not subject to them.
///
/// Applied at the bus, a suppression on `typing-indicator` and `new-findmy-location` read as
/// a rule about notifications, and it is a rule about FIREBASE: the reference delivers both
/// to webhooks, and ntfy is a webhook under v1, so applying it to the push lane silently took
/// them away from ntfy.
///
/// `FirebaseProvider` owns the transcription. The bus carries everything.
@Suite("Notification subscriptions")
struct NotificationSubscriptionTests {

  /// The two the reference passes `sendFcmMessage: false` for, and nothing else.
  @Test("Firebase's default declines exactly the reference's two")
  func firebaseDeclinesTheReferenceTwo() {
    let reference = EventSubscription.allExcept([.typingIndicator, .newFindMyLocation])
    #expect(!reference.includes(.typingIndicator))
    #expect(!reference.includes(.newFindMyLocation))
    for name in [
      EventName.newMessage, .updatedMessage, .chatReadStatusChanged,
      .incomingFaceTime, .iMessageAliasesRemoved,
    ] {
      #expect(reference.includes(name), "\(name) is not one the reference suppresses")
    }
  }

  /// `.allExcept` picks up an event type invented later; `.only` deliberately does not.
  @Test("allExcept admits a new event type, only does not")
  func allExceptAdmitsNewEvents() {
    let later = EventName("an-event-invented-later")
    #expect(EventSubscription.allExcept([.typingIndicator]).includes(later))
    #expect(!EventSubscription.only([.newMessage]).includes(later))
  }

  /// The point of the whole move: an ntfy topic on the default `*` receives the two events
  /// Firebase declines, which is what it received under v1 as a webhook.
  @Test("A default ntfy subscription receives what Firebase declines")
  func ntfyReceivesWhatFirebaseDeclines() async throws {
    let recorder = Recorder()
    let sink = NotificationSink()
    await sink.attach(
      RecordingProvider(
        providerID: "firebase",
        subscription: .allExcept([.typingIndicator, .newFindMyLocation]),
        recorder: recorder))
    await sink.attach(RecordingProvider(providerID: "ntfy", recorder: recorder))

    try await sink.deliverAndSettle(event(.typingIndicator))
    try await sink.deliverAndSettle(event(.newMessage))

    #expect(await recorder.received(by: "firebase") == ["firebase:new-message"])
    #expect(
      await recorder.received(by: "ntfy") == ["ntfy:typing-indicator", "ntfy:new-message"])
  }

  /// A topic on a public relay is readable by anyone who knows its name, so an event with no
  /// text must not fall back to the whole payload, handles and chat GUIDs included.
  @Test("An ntfy body without message text is a fixed sentence, never the payload")
  func ntfyBodyNeverCarriesThePayload() {
    let event = ServerEvent(
      name: .participantAdded,
      fullPayload: .object([
        "guid": .string("any;+;chat000000000000000001"),
        "participants": .array([.object(["address": .string("+12025550143")])]),
      ]))
    let body = NtfyProvider.body(for: event)
    #expect(body == NtfyProvider.genericBody)
    #expect(!body.contains("chat000000000000000001"))
    #expect(!body.contains("+12025550143"))

    let message = ServerEvent(
      name: .newMessage, fullPayload: .object(["text": .string("BB test body")]))
    #expect(NtfyProvider.body(for: message) == "BB test body")
  }
}
