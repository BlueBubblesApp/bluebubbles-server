//  HelperEventTranslator
//  What the injected helpers report, said in the client's vocabulary.
//
//  The helpers report typing, aliases going away, FindMy positions and FaceTime calls as
//  `PrivateAPIEvent`s. A client knows none of those: it knows `typing-indicator`,
//  `new-findmy-location`, `incoming-facetime` and `ft-call-status-changed`, each with a frozen
//  payload. This is the whole of that translation, so it can be tested without a helper, a
//  registry or an event bus; the service that owns the helper feeds it and emits what it
//  answers.
//
//  Three of the translations need something a pure mapping does not have: the
//  `facetime_incoming_handoff` setting, a chat.db handle for the caller, and the FindMy
//  cache. Those arrive as `Lookups`, so the rules here stay the rules and a test supplies
//  the answers.
//
//  **The calls already announced are bounded.** A ringing call is announced once however
//  many status changes it goes through, which needs a memory of the calls seen. A call that
//  has ended is forgotten, and the memory holds at most `rememberedCalls`, forgetting the
//  oldest first, so a server that runs for months does not keep a UUID per call it ever saw.

import BBCore
import BBEvents
import BBPrivateAPIContract
import Foundation

package actor HelperEventTranslator {

  /// What a translation has to ask of the rest of the server.
  package struct Lookups: Sendable {
    /// `facetime_incoming_handoff`, read per call so a change applies to the next one.
    package var faceTimeCallingEnabled: @Sendable () async -> Bool
    /// The caller's chat.db handle, serialized, or nil for an address chat.db has never seen
    /// (the reference's `null`). Asked only when the setting above is on.
    package var serializedHandle: @Sendable (_ address: String) async -> JSONValue?
    /// Merges a pushed FindMy position into the cache, and answers what is now recorded and
    /// the friend's contact name, or nil when the cache did not change.
    package var recordFindMy: @Sendable (FindMyFriend) async -> (FindMyFriend, name: String?)?

    package init(
      faceTimeCallingEnabled: @escaping @Sendable () async -> Bool,
      serializedHandle: @escaping @Sendable (_ address: String) async -> JSONValue?,
      recordFindMy: @escaping @Sendable (FindMyFriend) async -> (FindMyFriend, name: String?)?
    ) {
      self.faceTimeCallingEnabled = faceTimeCallingEnabled
      self.serializedHandle = serializedHandle
      self.recordFindMy = recordFindMy
    }
  }

  /// One event for the bus, and the key its rate limit coalesces on.
  package struct Announcement: Sendable {
    package let event: ServerEvent
    package let rateLimitKey: String?
  }

  /// How many calls are remembered as announced. Far more than can ring at once, and few
  /// enough that the memory is a constant.
  package static let rememberedCalls = 64

  private let lookups: Lookups
  /// The calls seen, oldest first. An array, because "forget the oldest" needs an order and
  /// the bound keeps a linear search trivial.
  private var seenCalls: [String] = []

  package init(lookups: Lookups) {
    self.lookups = lookups
  }

  /// How many calls are remembered now. For the test that holds the bound.
  package var rememberedCallCount: Int { seenCalls.count }

  /// What `event` becomes on the bus, or nil when a client is told nothing.
  package func translate(_ event: PrivateAPIEvent, now: Date = Date()) async -> Announcement? {
    switch event {
    case .faceTimeCallChanged(let call, let payload):
      // Before any await, so two status changes of one call cannot both read it as new.
      let isNew = noteSeen(call)
      let calling = await lookups.faceTimeCallingEnabled()
      let handle: JSONValue? =
        if calling, let address = call.handle?.value {
          await lookups.serializedHandle(address)
        } else { nil }
      return Self.faceTimeEvent(
        call, payload: payload, calling: calling, isNewSession: isNew, handle: handle, now: now)

    case .findMyLocationUpdated(let friend):
      // Merged FIRST, through the cache's rules, and announced only when the cache changed.
      // A refresh only asks Apple; this is where its answers arrive, one device at a time,
      // and the same position reported twice is not an event.
      guard let (recorded, name) = await lookups.recordFindMy(friend) else { return nil }
      return Self.findMyEvent(for: recorded, name: name)

    default:
      return Self.serverEvent(for: event)
    }
  }

  /// Records `call` and answers whether it is the first status change seen for it. An ended
  /// call is forgotten rather than recorded: nothing is announced on its account again.
  private func noteSeen(_ call: FaceTimeCall) -> Bool {
    let known = seenCalls.firstIndex(of: call.callUUID)
    if call.status == .disconnected {
      if let known { seenCalls.remove(at: known) }
      return known == nil
    }
    guard known == nil else { return false }
    seenCalls.append(call.callUUID)
    if seenCalls.count > Self.rememberedCalls { seenCalls.removeFirst() }
    return true
  }

  // MARK: - The mappings

  /// The events that need nothing but themselves.
  ///
  /// The rate-limit key matters for FindMy: locations arrive as a batch covering every
  /// device, and keying on the DEVICE is what makes the limiter deliver each device's newest
  /// position rather than one device's and nobody else's.
  package static func serverEvent(for event: PrivateAPIEvent) -> Announcement? {
    switch event {
    case .helperRegistered, .helperDisconnected, .helperRefused, .helperSelectorsMissing:
      // Connection bookkeeping, not something a client is told about. A refusal is the
      // runtime's to raise as an alert, and a missing selector the transport's to log.
      return nil

    case .typingChanged(let chat, let isTyping):
      let payload = JSONValue.object([
        "guid": .string(chat.rawValue),
        "display": .bool(isTyping),
      ])
      return Announcement(
        event: ServerEvent(
          name: .typingIndicator, fullPayload: payload, notificationPayload: payload),
        rateLimitKey: chat.rawValue)

    case .iMessageAliasesRemoved(let aliases):
      let payload = JSONValue.object([
        "aliases": .array(aliases.map(JSONValue.string))
      ])
      return Announcement(
        event: ServerEvent(
          name: .iMessageAliasesRemoved, fullPayload: payload, notificationPayload: payload),
        rateLimitKey: nil)

    case .findMyLocationUpdated, .faceTimeCallChanged:
      // Need the lookups; `translate` handles both.
      return nil
    }
  }

  /// A pushed position as the reference announces it: ONE `FindMyLocationItem`, the same
  /// frozen shape `GET icloud/findmy/friends` lists, so a client parses the event and the
  /// route with one decoder.
  ///
  /// Keyed by the friend's `handle`, so the rate limit coalesces one person's positions and
  /// never another's. One shared key let a burst of N devices through as two.
  package static func findMyEvent(for friend: FindMyFriend, name: String? = nil) -> Announcement {
    let body = FindMyInterface.serialize(v1: friend, name: name)
    return Announcement(
      event: ServerEvent(name: .newFindMyLocation, fullPayload: body, notificationPayload: body),
      rateLimitKey: friend.handle)
  }

  /// A call's status change as the reference announces it, which depends on its
  /// `facetime_calling` setting, here `facetime_incoming_handoff`:
  ///
  /// - **Off**: only a call ringing here, as `incoming-facetime`, and the payload is a JSON
  ///   STRING, `{"caller": …, "timestamp": …}`, stringified "to maintain backwards compat".
  /// - **On**: `ft-call-status-changed` in a fixed snake_case shape. An outgoing call and an
  ///   answered one are not announced, and an incoming one only the first time.
  ///
  /// Nil when the reference would send nothing, including a status change with no address:
  /// the reference reads `handle.value` unguarded and throws before it emits.
  package static func faceTimeEvent(
    _ call: FaceTimeCall, payload: [String: String], calling: Bool, isNewSession: Bool,
    handle: JSONValue?, now: Date
  ) -> Announcement? {
    guard calling else {
      guard call.status == .incoming else { return nil }
      var object: [String: JSONValue] = ["timestamp": .int64(now.epochMilliseconds)]
      if let caller = call.handle?.value { object["caller"] = .string(caller) }
      guard let text = try? JSONValue.object(object).serialize() else { return nil }
      let body = JSONValue.string(String(decoding: text, as: UTF8.self))
      return Announcement(
        event: ServerEvent(name: .incomingFaceTime, fullPayload: body, notificationPayload: body),
        rateLimitKey: call.callUUID)
    }
    switch call.status {
    case .outgoing, .answered: return nil
    case .incoming where !isNewSession: return nil
    default: break
    }
    guard let address = call.handle?.value else { return nil }
    // The helper's details are read by `WireKey`, the spelling the FaceTime helper writes
    // them with; the keys of `body` are the client's wire.
    func detail(_ key: WireKey) -> JSONValue {
      payload[key.rawValue].map(JSONValue.string) ?? .null
    }
    func flag(_ key: WireKey) -> Bool? {
      payload[key.rawValue].map { Bool(loose: $0) ?? false }
    }
    let body = JSONValue.object([
      "uuid": .string(call.callUUID),
      "status": .string(call.status.name),
      "status_id": .int(call.status.rawValue),
      "ended_error": detail(.endedError),
      "ended_reason": detail(.endedReason),
      "address": .string(address),
      "handle": handle ?? .null,
      "image_url": detail(.imageURL),
      "is_outgoing": .bool(flag(.isOutgoing) ?? false),
      "is_audio": .bool(flag(.isSendingAudio) ?? false),
      "is_video": .bool(flag(.isSendingVideo) ?? call.isVideo),
    ])
    return Announcement(
      event: ServerEvent(
        name: .faceTimeCallStatusChanged, fullPayload: body, notificationPayload: body),
      rateLimitKey: call.callUUID)
  }
}
