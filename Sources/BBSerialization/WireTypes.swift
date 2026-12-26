//  WireTypes
//  How the message and attachment serializers are configured for each audience.
//
//  Rules that hold throughout the serializers, each of which a client depends on:
//    - Dates are epoch MILLISECONDS, or null. Never ISO strings.
//    - A field absent from this macOS version is ABSENT from the JSON, not null. Clients
//      distinguish the two.
//    - The `.notification` audience strips ~18 fields; that trimmed variant is what FCM and
//      webhooks receive, while the socket gets the full one.
//    - Key names are frozen. `address` comes from `handle.id`, `isExpired` from
//      `message.isExpirable`: both renames the wire format requires.
//
//  The value type these are built from and its writer, `JSONValue.serialize()`, and the
//  `JSONObjectBuilder` that keeps an absent key absent, live in BBCore so layers below this
//  one can build JSON too; see those files' headers. The response envelope is BBHTTPAPI's
//  (`ResponseEnvelope.swift`). What is here is the serializer configuration.
//
//  See `docs/agents/decisions/architecture.md`.

import Foundation

// MARK: - Serializer configuration

/// Which projection is wanted: the whole object, or the one FCM and webhooks carry. A
/// message, and the handle, chats and attachments nested in it, each shed their own
/// fields for the notification; each serializer lists them in its `audience == .full`
/// block.
package enum WireAudience: Sendable {
  /// What the socket and the HTTP API send.
  case full
  /// What a push or a webhook carries.
  case notification
}

package struct MessageSerializerConfig: Sendable {
  package var parseAttributedBody: Bool
  /// How much of the decoded attributed body to emit. Defaults to the legacy shape, which
  /// is the only one existing clients know how to read.
  package var attributedBodyFormat: AttributedBodyWireFormat = .legacy
  package var parseMessageSummary: Bool
  package var parsePayloadData: Bool
  package var loadChatParticipants: Bool
  package var includeChats: Bool

  package init(
    parseAttributedBody: Bool = false,
    parseMessageSummary: Bool = false,
    parsePayloadData: Bool = false,
    loadChatParticipants: Bool = true,
    includeChats: Bool = true
  ) {
    self.parseAttributedBody = parseAttributedBody
    self.parseMessageSummary = parseMessageSummary
    self.parsePayloadData = parsePayloadData
    self.loadChatParticipants = loadChatParticipants
    self.includeChats = includeChats
  }

  /// What the socket receives: everything.
  package static let full = MessageSerializerConfig(
    parseAttributedBody: true, parseMessageSummary: true, parsePayloadData: true,
    loadChatParticipants: false, includeChats: true
  )

  /// What every notification transport and every webhook receives: the smaller CONTENT
  /// shape, and nothing to do with size.
  ///
  /// FCM's 4 KB limit is a constraint of one transport, imposed by Google, and does not
  /// belong in a projection that webhooks, ntfy and anything else built later all consume:
  /// ntfy's limit is configurable by whoever runs the server, a UnifiedPush endpoint's
  /// belongs to a distributor this server cannot see, and a webhook has none at all. The
  /// cap lives in `FCMSender`, next to Google's own rejection. See `docs/EVENTS.md`.
  /// Participants ARE loaded here and are NOT on `.full`, which looks backwards and is the
  /// reference's own arrangement: its socket emit passes `loadChatParticipants: false`
  /// explicitly, while its notification emit passes only `enforceMaxSize` and inherits
  /// `true` from `DEFAULT_MESSAGE_CONFIG`. A push for a group chat carries the roster; the
  /// socket payload does not, because a socket client can ask.
  ///
  /// It also makes the FCM trim mean something: participants are what `FCMSender` sheds when
  /// a payload is over 4 KB, and with them never loaded there would be nothing to shed.
  package static let notification = MessageSerializerConfig(
    loadChatParticipants: true, includeChats: true
  )

  /// The notification shape for an UPDATE, which is not the same as for a new message.
  ///
  /// The reference splits `updated-message` into two emits with two configs: the socket gets
  /// `loadChatParticipants: false, includeChats: true` (that is `.full`), and the FCM emit
  /// gets `loadChatParticipants: false, includeChats: false`, under the comment "Since this
  /// is a message update, we do not need to include the participants or chats". We were
  /// sending `.notification` to both, so every edit, unsend, reaction and read receipt
  /// carried a chat object and its whole roster.
  ///
  /// **The socket must keep its chats**, and that is not a preference. The app reads
  /// `payload.data['chats'].first` with no null guard on the updated-message branch —
  /// `attachments` on the line below it uses `?? const []` and `chats` deliberately does not
  /// — so an updated-message without a chat throws inside the client's handler. This applies
  /// to the NOTIFICATION projection only.
  package static let notificationUpdate = MessageSerializerConfig(
    loadChatParticipants: false, includeChats: false
  )

  /// `message-send-error`: participants off, chats ON.
  ///
  /// Not the same as `.notificationUpdate`, though both are "an update". The reference
  /// serializes this one with `{ loadChatParticipants: false }` and nothing else, so
  /// `includeChats` falls through to `DEFAULT_MESSAGE_CONFIG`'s `true` — its comment says
  /// only "we don't need to include the participants". A client that has just failed to
  /// send still needs to know which conversation failed.
  package static let notificationSendError = MessageSerializerConfig(
    loadChatParticipants: false, includeChats: true
  )

  /// The SOCKET shape of the six group events (`participant-added`, `group-name-change`,
  /// `group-icon-changed` and the rest): chats WITH their participants, and none of the
  /// parsed blobs.
  ///
  /// The reverse of `.full` on both counts, and that is the contract: the reference emits
  /// each group event to the socket with `loadChatParticipants: true, includeChats: true` and
  /// nothing else, so the attributed body, summary and payload stay unparsed. The roster is
  /// the point of these events: the app answers each one by refiling the chat from
  /// `chats.first`, so a participant change without the participants tells it nothing.
  package static let groupEvent = MessageSerializerConfig(
    loadChatParticipants: true, includeChats: true
  )

  /// The notification shape of `group-name-change` alone: chats without their participants.
  ///
  /// The reference's rename emit is the one group event that passes
  /// `loadChatParticipants: false` to its notification serialize; the other five pass no
  /// config and get `.notification`. A rename does not move the roster.
  package static let notificationGroupRename = MessageSerializerConfig(
    loadChatParticipants: false, includeChats: true
  )
}

package struct AttachmentSerializerConfig: Sendable {
  /// `convertAttachments` on the message routes: whether `mimeType` and `transferName`
  /// describe the file the download will SERVE rather than the one iMessage stored.
  ///
  /// The reference converts HEIC and CAF while serializing and reports the converted type and
  /// name, so under the default `true` a HEIC on disk is `image/jpeg` named `X.heic.jpeg` on
  /// the wire, and under `false` it is the row as stored. This server converts on download, so
  /// the flag moves no bytes here; what it decides is what the metadata SAYS, through
  /// `AttachmentDelivery`, which the download consults for the bytes so the two cannot
  /// disagree.
  package var convert: Bool
  /// `height`, `width` and `metadata`. On by default, as the reference's is.
  package var loadMetadata: Bool

  // The reference's other two flags, `loadData` and `includeMessageGuids`, have no field
  // here because no response this server sends can carry them. `includeMessageGuids` is
  // set true nowhere in the reference; `loadData` only by the socket `get-attachment`
  // command, and this server answers no inbound socket commands.
  // Both defaulted false in `DEFAULT_ATTACHMENT_CONFIG`, so neither `messages` nor `data` is
  // on any attachment an HTTP route or an event carries, there or here.

  package init(convert: Bool = true, loadMetadata: Bool = true) {
    self.convert = convert
    self.loadMetadata = loadMetadata
  }

  package static let `default` = AttachmentSerializerConfig()
}
