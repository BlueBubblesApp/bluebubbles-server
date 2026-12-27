//  BBPrivateAPIContract: Events
//  What the helper reports back, unprompted.
//
//
//  Inbound events are NOT polled. The helper observes them from inside Messages.app; see
//  `EventObservation` and `docs/OBSERVATION_LADDER.md`. That mechanism is the most
//  version-fragile part of the port, and a moved selector must cost the event, never the
//  process.

import Foundation

package enum PrivateAPIEvent: Sendable {
  /// Sent by the helper immediately on connect, naming the app it is injected into.
  ///
  /// Announced only once the transport has accepted it, so `protocolVersion` is always
  /// `HelperProtocol.version`; it stays in the case because it is what was reported.
  /// `eventRung` names the observation ladder rung it managed to attach to
  /// (`"daemon-listener"`, or `"none"`).
  case helperRegistered(host: HelperHost, protocolVersion: Int?, eventRung: String?)
  /// A helper connected and its registration was refused, so it was never counted as
  /// connected: it reported a protocol version other than `HelperProtocol.version`, or
  /// named a different app from the one its socket serves. `reason` is a clause for a
  /// sentence ("it speaks protocol version 2, …"). `host` is nil when the registration
  /// named no app a helper is written for, or could not be read far enough to say. Raised by
  /// the transport, never sent by a helper.
  case helperRefused(host: HelperHost?, reason: String)
  /// The helper's socket closed. Raised by the transport, never sent by a helper: a process
  /// that crashed or was quit says nothing on the way out.
  case helperDisconnected(host: HelperHost)
  /// A registered helper reported reading a selector its macOS lacks that it had not
  /// reported before (`HelperMissingSelector`). `selectors` is its whole list so far. Raised
  /// by the transport off the `ping` or a `heartbeat` reply, never sent as an event, so the
  /// runtime republishes its state and a screen shows the list without polling.
  case helperSelectorsMissing(host: HelperHost, selectors: [HelperMissingSelector])
  case typingChanged(chat: ChatIdentifier, isTyping: Bool)
  case iMessageAliasesRemoved(aliases: [String])
  /// A friend's FindMy entry changed: a position arrived, a targeted refresh landed, or
  /// someone started or stopped sharing. Carries the friend as the `findmy-friends` reply
  /// does, read fresh off IMCore when the notification fired, so the server merges it
  /// through the same cache rules as a refresh and announces it only when something moved.
  ///
  /// This is the whole of how a refresh's RESULT reaches a client. `refreshFindMyFriends`
  /// only asks Apple; the positions come back one device at a time, later, and each one
  /// arrives here.
  case findMyLocationUpdated(friend: FindMyFriend)
  /// A call changed state. Carries the parsed call, so a client sees `incoming` /
  /// `answered` / `disconnected` as a typed status rather than a magic number. The raw
  /// payload is still forwarded for fields the contract does not model.
  case faceTimeCallChanged(call: FaceTimeCall, payload: [String: String])
  // There is no membership event. The FaceTime helper installs no conversation delegate,
  // because an incomplete one crashes FaceTime.app (see `FaceTimeBridge.ensureClient`), so
  // the hand-off polls `faceTimeMembers` for who has joined.
}
