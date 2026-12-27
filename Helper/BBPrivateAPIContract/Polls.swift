//  BBPrivateAPIContract: Polls
//  Creating, updating and voting in a poll, and the app-message payload underneath it.
//
//  A poll is not a message kind. It is an iMessage app balloon, so `SendAppMessageRequest`
//  is the mechanism and the poll types are one use of it. Both are here because that use is
// the only one; a second app would move the generic payload out rather than
//  copying it.
//
//  See `docs/POLLS.md` for the wire format and what it costs to get wrong.

import Foundation

/// The Polls iMessage app, which is what a poll IS on the wire; see `docs/POLLS.md`.
package enum PollsApp {
  /// The extension's own bundle identifier, and the `appExtensionIdentifier` ChatKit takes.
  package static let extensionIdentifier = "com.apple.messages.Polls"
  /// `balloon_bundle_id` on every poll and vote row. `0000000000` is the team-id slot,
  /// which is literally that for Apple's own extensions.
  package static let balloonBundleID =
    "com.apple.messages.MSMessageExtensionBalloonPlugin:0000000000:com.apple.messages.Polls"
  package static let appName = "Polls"
}

package struct PollCreateRequest: Codable, Sendable, Equatable {
  package let chat: ChatIdentifier
  package let title: String
  /// In order. The helper mints each option's identifier.
  package let options: [String]

  package init(chat: ChatIdentifier, title: String, options: [String]) {
    self.chat = chat
    self.title = title
    self.options = options
  }
}

/// One option as the poll JSON carries it. `creatorHandle` nil means "this account", which
/// the helper fills in; the server does not know the login handle as reliably as IMCore.
package struct PollOptionSpec: Codable, Sendable, Equatable {
  package let id: String
  package let text: String
  package let creatorHandle: String?
  package let canBeEdited: Bool

  package init(id: String, text: String, creatorHandle: String? = nil, canBeEdited: Bool = false) {
    self.id = id
    self.text = text
    self.creatorHandle = creatorHandle
    self.canBeEdited = canBeEdited
  }
}

/// The poll re-sent in a new state: how a choice is added. Same session as the poll, the
/// COMPLETE option list (existing ones with their identifiers, new ones with fresh ones),
/// and the root's own creator; lands as an `associated_message_type` 2 update.
package struct PollUpdateRequest: Codable, Sendable, Equatable {
  package let chat: ChatIdentifier
  /// The poll's ROOT message. Naming it on the plugin payload is what makes ChatKit file
  /// the send as an update (`IMPluginPayload.isUpdate`) rather than a new poll; the
  /// session alone does not; measured, a same-session send landed as a second poll.
  package let rootGUID: MessageGUID
  package let sessionID: String
  package let title: String
  package let creatorHandle: String?
  package let options: [PollOptionSpec]

  package init(
    chat: ChatIdentifier, rootGUID: MessageGUID, sessionID: String, title: String,
    creatorHandle: String?, options: [PollOptionSpec]
  ) {
    self.chat = chat
    self.rootGUID = rootGUID
    self.sessionID = sessionID
    self.title = title
    self.creatorHandle = creatorHandle
    self.options = options
  }
}

/// One participant's COMPLETE selection on a poll, not a delta. Empty retracts every vote.
package struct PollVoteRequest: Codable, Sendable, Equatable {
  package let chat: ChatIdentifier
  /// The poll's LATEST state message (the newest type-2 update, or the type-3 root), which
  /// is what a vote is associated with. The server resolves it from the thread.
  package let stateGUID: MessageGUID
  /// The `MSSession` identifier every message of the poll shares, as a UUID string.
  package let sessionID: String
  package let optionIDs: [String]

  package init(chat: ChatIdentifier, stateGUID: MessageGUID, sessionID: String, optionIDs: [String])
  {
    self.chat = chat
    self.stateGUID = stateGUID
    self.sessionID = sessionID
    self.optionIDs = optionIDs
  }
}

// MARK: - The app-message payload a poll is sent as

/// An iMessage-app message: a balloon another app renders. Polls and Game Pigeon are both
/// this; so is anything else with an iMessage extension. The server builds the payload (it
/// is a keyed archive of Foundation types) and the helper only has to attach it to a
/// message, which is why this carries bytes rather than a model.
package struct SendAppMessageRequest: Codable, Sendable, Equatable {
  package let chat: ChatIdentifier
  /// The full `balloon_bundle_id`, including the
  /// `com.apple.messages.MSMessageExtensionBalloonPlugin:<team>:` prefix.
  package let balloonBundleID: String
  /// The archived `MSMessage` payload.
  package let payload: Data
  /// What the message reads as where the balloon cannot be drawn.
  package let summary: String?
  /// The balloon's image, already inside Messages' container: what a template layout's
  /// `image` becomes on the wire.
  ///
  /// **An attachment on the balloon message, not a field of the archive.** Measured on
  /// received third-party app balloons: the JPEG is joined to the message like any
  /// attachment (`hide_attachment = 1`) and the archive names no image at all. The helper
  /// hands it to ChatKit on the plugin payload, which is how an extension's own image
  /// travels; see `CKCompositions.appBalloon` in the helper.
  package let previewImagePath: String?
  /// The GUID of the session's FIRST message, when this balloon continues a session.
  ///
  /// Messages threads an iMessage app's turns through the association columns: every turn
  /// after the first is sent with `associatedMessageType` 2 and this GUID, and Messages on
  /// each device then rewrites the superseded turn to type 3 (the first pointing at itself, a
  /// later one keeping this pointer). The pointer is to the first turn, never the previous
  /// one (MEASURED across Game Pigeon games and polls with several turns, and on three turns
  /// this server sent). Without it a later turn is a balloon of its own, and the recipient's
  /// transcript shows every move as a separate bubble. Nil on a first turn.
  package let sessionOriginGUID: String?

  package init(
    chat: ChatIdentifier, balloonBundleID: String, payload: Data, summary: String? = nil,
    previewImagePath: String? = nil, sessionOriginGUID: String? = nil
  ) {
    self.chat = chat
    self.balloonBundleID = balloonBundleID
    self.payload = payload
    self.summary = summary
    self.previewImagePath = previewImagePath
    self.sessionOriginGUID = sessionOriginGUID
  }
}
