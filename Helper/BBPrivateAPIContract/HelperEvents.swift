//  BBPrivateAPIContract: HelperEvents
//  What a helper pushes to the server unprompted, encoded and decoded in one place.
//
//  An event frame is `{"event": <HelperEventName>, …fields}`. The fields of each name are one
//  contract type, and `HelperEvent` is the one switch from a name to its type in each
//  direction: the helper builds a case and writes its `wire`, and the server reads the frame
//  back with `init(name:wire:)`. An event emitted as a loose dictionary and read key by key
//  needs a tolerance on the server for every shape a helper might send, and nothing then
//  stops the two sides drifting apart.
//
//  A frame whose fields do not decode is a helper from another build: the server logs it and
//  drops it, which is all an unsolicited frame with nobody waiting on it allows.

import Foundation

/// One event, as the helper sends it and the server reads it.
package enum HelperEvent: Sendable, Equatable {
  /// `ping`: registration, sent once on connect.
  case registration(HelperRegistration)
  /// `started-typing` or `stopped-typing`, by `TypingEvent.isTyping`.
  case typing(TypingEvent)
  /// `aliases-removed`. No helper observes it yet; see `EventObservation`.
  case aliasesRemoved(AliasesRemovedEvent)
  /// `new-findmy-location`: a friend, encoded as the `findmy-friends` reply encodes one.
  case findMyLocation(FindMyFriend)
  /// `ft-call-status-changed`.
  case faceTimeCallStatus(FaceTimeCallStatusEvent)

  package var name: HelperEventName {
    switch self {
    case .registration: .ping
    case .typing(let event): event.isTyping ? .startedTyping : .stoppedTyping
    case .aliasesRemoved: .aliasesRemoved
    case .findMyLocation: .newFindMyLocation
    case .faceTimeCallStatus: .faceTimeCallStatusChanged
    }
  }

  /// The frame's fields, beside `event`.
  package var wire: WireObject {
    switch self {
    case .registration(let registration): registration.wire
    case .typing(let event): event.wire
    case .aliasesRemoved(let event): event.wire
    case .findMyLocation(let friend): friend.wire
    case .faceTimeCallStatus(let event): event.wire
    }
  }

  /// Reads an event frame's fields, named after the event in any error.
  package init(name: HelperEventName, fields: [String: WireJSON]) throws {
    let wire = try WireReader(event: name, fields: fields)
    switch name {
    case .ping: self = .registration(try HelperRegistration(wire: wire))
    case .startedTyping: self = .typing(try TypingEvent(wire: wire, isTyping: true))
    case .stoppedTyping: self = .typing(try TypingEvent(wire: wire, isTyping: false))
    case .aliasesRemoved: self = .aliasesRemoved(try AliasesRemovedEvent(wire: wire))
    case .newFindMyLocation: self = .findMyLocation(try FindMyFriend(wire: wire))
    case .faceTimeCallStatusChanged:
      self = .faceTimeCallStatus(try FaceTimeCallStatusEvent(wire: wire))
    }
  }
}

/// What a helper sends on connect, before anything else.
///
/// `protocolVersion` is the one field whose place never moves: the server reads it before
/// decoding the rest, so a helper from another build is refused naming its version rather
/// than failing to decode.
package struct HelperRegistration: WireCodable, Sendable, Equatable {
  /// The app the helper is injected into, on the wire as its bundle identifier.
  package let host: HelperHost
  package let protocolVersion: Int
  /// Which observation-ladder rung the helper attached to (`"daemon-listener"`, `"none"`).
  package let eventRung: String
  /// Which contract capabilities resolved in the helper's process, by capability id. Empty
  /// from a helper that checks none (FaceTime's).
  package let capabilities: [String: Bool]
  /// The reads it has met so far that its macOS lacks.
  package let missingSelectors: HelperMissingSelectorReport

  package init(
    host: HelperHost, protocolVersion: Int = HelperProtocol.version, eventRung: String,
    capabilities: [String: Bool] = [:],
    missingSelectors: HelperMissingSelectorReport = HelperMissingSelectorReport(selectors: [])
  ) {
    self.host = host
    self.protocolVersion = protocolVersion
    self.eventRung = eventRung
    self.capabilities = capabilities
    self.missingSelectors = missingSelectors
  }

  package var wire: WireObject {
    [
      .process: host.bundleIdentifier,
      .protocolVersion: protocolVersion,
      .events: eventRung,
      // Omitted rather than empty when this helper checks nothing.
      .capabilities: capabilities.isEmpty ? nil : capabilities,
      // Omitted while empty, which is every helper on a release it was written against.
      .missingSelectors: missingSelectors.wire,
    ]
  }

  package init(wire: WireReader) throws {
    // A name that is no app a helper is written for is refused rather than registered: the
    // server routes every action by host, and a host it cannot name could only be answered
    // by the wrong helper.
    let process = try wire.string(.process)
    guard let host = HelperHost(rawValue: process) else {
      throw PrivateAPIError.protocolMismatch(
        process.isEmpty
          ? "\(wire.context) names no process"
          : "\(wire.context) names an app no helper is written for")
    }
    self.init(
      host: host,
      protocolVersion: try wire.int(.protocolVersion),
      eventRung: try wire.string(.events),
      capabilities: try wire.optionalFlags(.capabilities) ?? [:],
      missingSelectors: try HelperMissingSelectorReport(field: .missingSelectors, of: wire))
  }
}

/// Someone started or stopped typing in a chat.
package struct TypingEvent: Sendable, Equatable {
  package let chat: ChatIdentifier
  package let isTyping: Bool

  package init(chat: ChatIdentifier, isTyping: Bool) {
    self.chat = chat
    self.isTyping = isTyping
  }

  /// Whether they are typing is the event's NAME, so it is not among the fields.
  package var wire: WireObject { [.chatGuid: chat.rawValue] }

  /// An empty `chatGuid` is refused like a missing one: decoded, it reached clients as a
  /// typing indicator for no chat, which a client cannot place and can only show wrongly.
  package init(wire: WireReader, isTyping: Bool) throws {
    let chat = try wire.string(.chatGuid)
    guard !chat.isEmpty else {
      throw PrivateAPIError.protocolMismatch("a typing event's 'chatGuid' is empty")
    }
    self.init(chat: ChatIdentifier(chat), isTyping: isTyping)
  }
}

/// Aliases the account lost.
package struct AliasesRemovedEvent: WireCodable, Sendable, Equatable {
  package let aliases: [String]
  package init(aliases: [String]) { self.aliases = aliases }
  package var wire: WireObject { [.aliases: aliases] }
  package init(wire: WireReader) throws { self.init(aliases: try wire.strings(.aliases)) }
}

/// A call's status changed: the call through `FaceTimeCall`'s codec, which the reply to
/// `facetime-active-calls` uses too, plus the details a client's status event carries that
/// the codec does not model, in the snake_case those clients read them by.
///
/// Each detail is absent when TelephonyUtilities could not give it; the call is still
/// announced.
package struct FaceTimeCallStatusEvent: WireCodable, Sendable, Equatable {
  package let call: FaceTimeCall
  package let endedError: String?
  package let endedReason: String?
  package let imageURL: String?
  package let isOutgoing: Bool?
  package let isSendingAudio: Bool?
  package let isSendingVideo: Bool?

  package init(
    call: FaceTimeCall, endedError: String? = nil, endedReason: String? = nil,
    imageURL: String? = nil, isOutgoing: Bool? = nil, isSendingAudio: Bool? = nil,
    isSendingVideo: Bool? = nil
  ) {
    self.call = call
    self.endedError = endedError
    self.endedReason = endedReason
    self.imageURL = imageURL
    self.isOutgoing = isOutgoing
    self.isSendingAudio = isSendingAudio
    self.isSendingVideo = isSendingVideo
  }

  package var wire: WireObject {
    call.wire.merging([
      .endedError: endedError,
      .endedReason: endedReason,
      .imageURL: imageURL,
      .isOutgoing: isOutgoing,
      .isSendingAudio: isSendingAudio,
      .isSendingVideo: isSendingVideo,
    ])
  }

  package init(wire: WireReader) throws {
    let call = try FaceTimeCall(wire: wire)
    // A call with no UUID is nothing a client can act on.
    guard !call.callUUID.isEmpty else {
      throw PrivateAPIError.protocolMismatch("\(wire.context) carries a call with no UUID")
    }
    self.init(
      call: call,
      endedError: try wire.optionalString(.endedError),
      endedReason: try wire.optionalString(.endedReason),
      imageURL: try wire.optionalString(.imageURL),
      isOutgoing: try wire.optionalBool(.isOutgoing),
      isSendingAudio: try wire.optionalBool(.isSendingAudio),
      isSendingVideo: try wire.optionalBool(.isSendingVideo))
  }
}
