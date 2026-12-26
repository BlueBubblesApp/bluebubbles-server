//  FirebaseProvider
//  Firebase Cloud Messaging as one transport of the notification sink.
//
//  `PushService` knows how to send a notification and `NotificationSink` knows how to fan
//  an event out to every transport; this is what joins them. With no provider registered
//  nothing fails: push is configured, `server/info` reports it active, and Android clients
//  receive nothing unless they happen to hold a socket open.
//
//  Deliberately a separate type rather than making `PushService` conform to
//  `NotificationProvider`: the service is usable on its own (setup sends a test
//  notification, the restart watcher publishes a URL) and dragging the provider protocol
//  into it would make every one of those callers depend on the event layer.
//
//  See `docs/EVENTS.md`.

import BBCore
import BBEvents
import Foundation
import Logging

/// One registered device as the provider sends to it: its token and what it declared.
package struct PushTarget: Sendable {
  package let token: String
  package let capabilities: TargetCapabilities

  package init(token: String, capabilities: TargetCapabilities = .legacy) {
    self.token = token
    self.capabilities = capabilities
  }
}

package struct FirebaseProvider: NotificationProvider {

  /// Static as well as a member, so the service that DETACHES it names the same constant
  /// the provider declares. Two spellings of a provider id means one side detaches nothing
  /// and the other keeps delivering after its service has stopped.
  package static let identifier = "firebase"
  package var providerID: String { Self.identifier }
  package let subscription: EventSubscription

  /// An event the reference keeps off FCM, and why.
  package struct Suppression: Sendable {
    package let event: EventName
    /// Why, for the suppression table in `docs/EVENTS.md`, which is generated from this.
    package let reason: String
  }

  /// What the reference keeps off FCM, transcribed from the call sites that pass
  /// `emitMessage(type, data, priority, sendFcmMessage: false)`.
  ///
  /// It lives here rather than on the bus because it is a fact about FIREBASE, not
  /// about notifications: the reference delivers both events to webhooks, and ntfy (a
  /// webhook under v1) receives them. Applied at the bus it would take them away from every
  /// other transport too.
  package static let suppressed: [Suppression] = [
    Suppression(
      event: .typingIndicator,
      reason: "An indicator delivered through push arrives *after* the message it was "
        + "announcing, which is worse than not sending it"),
    Suppression(
      event: .newFindMyLocation,
      reason: "Location updates arrive in bursts and would burn FCM quota"),
  ]

  /// What the reference sends over FCM: everything `suppressed` does not name.
  ///
  /// `.allExcept` and not `.only`, so an event type added later reaches FCM without anyone
  /// remembering to list it.
  package static let referenceSubscription = EventSubscription.allExcept(
    Set(suppressed.map(\.event)))

  private let service: PushService
  private let targets: @Sendable () async -> [PushTarget]
  private let negotiator: CodecNegotiator
  private let logger: Logger

  package init(
    service: PushService,
    targets: @escaping @Sendable () async -> [PushTarget],
    negotiator: CodecNegotiator = .legacyOnly(),
    subscription: EventSubscription = FirebaseProvider.referenceSubscription,
    logger: Logger = Logger(label: "bluebubbles.push.firebase")
  ) {
    self.subscription = subscription
    self.service = service
    self.targets = targets
    self.negotiator = negotiator
    self.logger = logger
  }

  /// Configured, with somewhere to send. Both are ordinary states: a socket-only install
  /// is a supported deployment, not a broken one.
  package var isReady: Bool {
    get async {
      guard await service.isConfigured else { return false }
      return await !targets().isEmpty
    }
  }

  package func send(_ event: ServerEvent) async throws {
    let devices = await targets()
    guard !devices.isEmpty else {
      logger.debug(
        "No registered devices; not sending",
        metadata: ["event": .string(event.name.rawValue)])
      return
    }

    // One payload per group of devices that resolve alike, and one multicast per group.
    // Under the default ceiling (`legacy-v1`) every device resolves the same, so this is the
    // single send it always was and the bytes are unchanged. A raised ceiling splits off the
    // devices that declared more: `reference-v2` ones share a payload, and each `sealed-v2`
    // device gets its own, because the body is sealed to that device's key.
    for group in Self.groups(devices, negotiator: negotiator) {
      // `.notification` here rather than from a sink property: the codec is FIREBASE's
      // business: `legacy-v1`, `reference-v2` and `sealed-v2` describe what the BlueBubbles
      // client app can parse, which is nothing to do with ntfy or a webhook.
      let encoded = try await group.codec.encode(
        event, projection: .notification, capabilities: group.capabilities
      )

      // `{ type, data }`, with `data` a JSON STRING rather than an object.
      //
      // FCM data payloads are string-to-string maps, so the nesting has to be flattened
      // somewhere. The current server flattens it here (`{ type, data: JSON.stringify(d) }`)
      // and every shipped client parses that shape. Sending a structured payload would
      // be tidier and would break all of them.
      guard let serialized = String(data: try encoded.body.serialize(), encoding: .utf8) else {
        logger.warning(
          "Could not serialize a notification payload",
          metadata: [
            "event": .string(event.name.rawValue),
            "codec": .string(group.codec.identifier.rawValue),
          ])
        continue
      }

      await service.send(
        data: ["type": event.name.rawValue, "data": serialized],
        to: group.tokens,
        priority: event.priority == .high ? .high : .normal
      )
    }
  }

  /// Devices that would receive the same bytes.
  package struct Group: Sendable {
    package let codec: any EventPayloadCodec
    package let capabilities: TargetCapabilities
    package var tokens: [String]
  }

  /// The devices split by what they resolve to, in the order each group's first device
  /// registered. Static so the split can be asserted without a configured Firebase project.
  package static func groups(
    _ devices: [PushTarget], negotiator: CodecNegotiator
  ) -> [Group] {
    var groups: [Group] = []
    var index: [String: Int] = [:]
    for device in devices {
      let codec = negotiator.resolve(for: device.capabilities)
      // Only a sealed payload depends on the key; every other codec encodes alike for
      // every device that resolved to it.
      let sealed = codec.identifier == .sealedV2
      let key =
        codec.identifier.rawValue
        + (sealed ? ":" + (device.capabilities.publicKey?.base64EncodedString() ?? "") : "")
      if let at = index[key] {
        groups[at].tokens.append(device.token)
      } else {
        index[key] = groups.count
        // The first device's declaration encodes for the group. Only `sealed-v2` reads it
        // (the key), and a sealed group is one key.
        groups.append(
          Group(codec: codec, capabilities: device.capabilities, tokens: [device.token]))
      }
    }
    return groups
  }
}
