//  WireKey
//  Every field name on the helper wire, declared once.
//
//  `HelperAction` closes the vocabulary of COMMANDS: a case on each side, an exhaustive
//  switch, and a command that one side does not know fails to compile. This does the same
//  for the fields inside a command. Spelled as literals, `PrivateAPIClient` writes
//  `"selectedMessageGuid"` and `HelperDispatch` reads `"selectedMessageGuid"` in different
//  targets with nothing but a round-trip test connecting them: a typo on either side
//  compiles and surfaces as Messages "rejecting" a request nobody can see anything wrong
//  with.
//
//  This enum is that connection. The client builds payloads keyed by it, each dispatch reads
//  them by it, and every reply is built from it, so a field has exactly one spelling and a
//  renamed case is a compile error on both sides at once. `HelperVocabularyTests` scans the
//  files on either side of the socket and fails on a literal key, which is what keeps this
//  the ONLY spelling rather than the preferred one.
//
//  What it does NOT do is say which action carries which fields. `Requests.swift` does: each
//  request is a type whose encoding and decoding sit side by side, and each reply type's
//  codec sits beside it (`Replies.swift`), written by hand because this wire carries dates as
//  epoch milliseconds and "absent" as distinct from null, neither of which a synthesized
//  `Codable` produces. `HelperRequestRoundTripTests` sends every action through the socket
//  to a recording bridge and checks it arrives as sent and returns as answered.
//
//  The raw values ARE the wire: a case may be renamed freely, and a raw value changes only
//  with a `HelperProtocol.version` bump (`HelperProtocolFingerprintTests` pins them). They
//  look inconsistent (`avatar_path`, `account_name`, `Alias`) and are left that way: tidying
//  one is a protocol change that buys nothing.
//
//  Nothing but Foundation, like everything in this module: it travels into Messages.app.

import Foundation

/// A field name on the helper wire: a key in a request `data` object, a reply payload, or
/// an event frame.
package enum WireKey: String, Sendable, Hashable, CaseIterable, CustomStringConvertible {

  // MARK: Envelope
  //
  // The frame around a payload. Decoded by name on both sides (`HelperProtocol.Request`,
  // `HelperProtocol.Reply`) and written by the helper's socket client.

  case action
  case data
  case error
  /// The failure's kind, beside the sentence in `error`. See `PrivateAPIError.WireCode`.
  case errorCode
  /// The method a failure names, for the cases that carry one.
  case errorMethod
  /// What a feature this macOS lacks requires.
  case errorRequires
  case event
  case transactionId

  // MARK: Registration
  //
  // The `ping` a helper sends on connect.

  case process
  case protocolVersion
  /// Which observation-ladder rung the helper attached to.
  case events
  /// Which `HelperCapability`s resolved in the helper's process; see
  /// `HelperCapabilityReport`.
  case capabilities
  /// The reads that met a selector this macOS lacks; see `HelperMissingSelectorReport`.
  /// Carried by the `ping` and by every `heartbeat` reply.
  case missingSelectors
  /// One entry of `missingSelectors`: the class that was asked, and what it was asked.
  case className = "class"
  case selector

  // MARK: Conversation and message identity

  case chatGuid
  case messageGuid
  /// The message a reply, reaction or sticker is attached to.
  case selectedMessageGuid
  /// A poll's root message.
  case rootGuid
  /// A poll's current state message.
  case stateGuid
  case partIndex
  /// A send's reply: the new message's GUID, and the only key the server reads it from.
  /// `create-chat` answers under `chatGuid` and `messageGuid` instead.
  case identifier
  /// A send's reply: when the helper observed the send, in epoch milliseconds.
  case sentAt

  // MARK: Sending

  case message
  case subject
  case effectId
  case ddScan
  case textFormatting
  /// Epoch milliseconds: "Send Later".
  case scheduledFor
  case parts
  case text
  case attachment
  case mention
  case balloonBundleId
  /// Base64: the wire is JSON and an app message's payload is an archive.
  case payload
  case summary
  case filePath
  /// An app balloon continuing a session: the session's first message, which the helper
  /// sends the balloon as an update to (associated type 2). Absent on a first turn.
  case sessionOriginGuid
  case isAudioMessage

  // MARK: Text formatting entries

  case start
  case length
  case styles
  case effect

  // MARK: Stickers

  case xScalar
  case yScalar
  case scale
  case rotation
  case parentPreviewWidth
  case tapback
  case remove
  case accessibilityName
  case externalURI
  case byteCount
  /// `remove-stickers`: the store's own row identifiers, as dashed UUID strings.
  case identifiers

  // MARK: Polls

  case title
  case options
  case id
  case creatorHandle
  case canBeEdited
  case sessionId
  case optionIds

  // MARK: Editing and reactions

  case editedMessage
  case backwardsCompatibilityMessage
  case reactionType
  /// An emoji tapback's emoji.
  case reactionEmoji
  case path

  // MARK: Chats

  case addresses
  case service
  case newName
  case address
  case pinned
  case chats
  case deleted

  // MARK: Mute

  case isMuted
  case isIndefinite
  /// Epoch milliseconds. OMITTED for an indefinite mute: absence is the contract.
  case mutedUntil
  case syncToPairedDevice

  // MARK: Filtering and spam

  case isFiltered
  case filterCategory
  case isKnownSender
  case isInUnknownSendersFilter
  case wasDetectedAsSMSSpam
  case canReportJunk
  // ChatKit's presentation signals. Optional on the wire: a release that cannot answer omits
  // the key rather than sending `false`, which would read as "do not offer this".
  case shouldPresentSpamReasonPicker
  case isReportedAsSpam
  case wasDetectedAsSpam
  case isKnownChat
  case completedInitialChatMessagesLoad
  case isSMSSpamFilteringEnabled
  case saveInContacts
  case reportToCarrier
  case dryRun
  case category
  case messageCount
  case reportedToCarrier
  case filter

  // MARK: Presence, handles, account

  case typing
  case available
  case status
  case appleId
  case activeAlias
  case alias
  case aliases
  case vettedAliases
  case accountName = "account_name"
  case loginStatusMessage = "login_status_message"
  case smsForwardingEnabled = "sms_forwarding_enabled"
  case smsForwardingCapable = "sms_forwarding_capable"
  // The three keys inside an alias object. CAPITALIZED, because they are IMCore's own and
  // the reference passed `_aliasInfoForAlias:`'s dictionary through untouched; the app
  // reads `e['Alias']`. See `AccountAlias`.
  case aliasName = "Alias"
  case aliasStatus = "Status"
  case aliasIsUserVisible = "IsUserVisible"
  case handle
  case name
  case hasSharedNickname
  case avatarPath = "avatar_path"
  case shouldOffer

  // MARK: Messages in iCloud

  case isCloudSyncEnabled
  case isCloudSyncing
  case lastCloudSyncDate
  case isCloudSyncPaused
  case cloudSyncFailed
  case cloudSyncStatusText

  // MARK: Attachments

  case attachmentGuid

  // MARK: FindMy

  case provisioned
  case restricted
  case sharingDisabled
  case backend
  case activeDevice
  case isThisDevice
  case friends
  case friend
  case isSharingWithMe
  case isFollowingMyLocation
  case location
  case latitude
  case longitude
  case horizontalAccuracy
  case altitude
  case shortAddress
  case longAddress
  case label
  /// Epoch milliseconds.
  case lastUpdated
  case isLocatingInProgress
  case duration

  // MARK: FaceTime

  case callUUID
  case callStatus
  case video
  case isVideo
  case callerIDBlocked
  case displayName
  case conversationUUID
  /// The handle to admit. An address, despite the name.
  case handleUUID
  case groupUUID
  case url
  case urls
  case expiresAt
  case call
  case calls
  case members
  case nickname
  case isPending
  case isWaitingToBeLetIn
  case joinedFromLetMeIn
  case isActive
  case isLightweight
  case windows
  case dismissed
  case muted
  case sendingVideo
  case invalidated

  // The details `ft-call-status-changed` carries beyond `FaceTimeCall`'s codec, in the
  // snake_case the reference's FaceTime status handler reads them by.
  case endedError = "ended_error"
  case endedReason = "ended_reason"
  case imageURL = "image_url"
  case isOutgoing = "is_outgoing"
  case isSendingAudio = "is_sending_audio"
  case isSendingVideo = "is_sending_video"

  package var description: String { rawValue }
}

/// An unsolicited event a helper pushes to the server.
///
/// Spelled here rather than in the server's decoder so the emitting side writes each name
/// from the same enum the decoding side switches over. Each name's payload is one contract
/// type (`HelperEvents.swift`); renaming a case is free, and changing a raw value changes the
/// protocol, which is a `HelperProtocol.version` bump.
package enum HelperEventName: String, Sendable, CaseIterable {
  /// Registration, not an event: sent once on connect, carrying `HelperRegistration`.
  case ping
  case startedTyping = "started-typing"
  case stoppedTyping = "stopped-typing"
  case aliasesRemoved = "aliases-removed"
  case newFindMyLocation = "new-findmy-location"
  case faceTimeCallStatusChanged = "ft-call-status-changed"
}

// MARK: - Reading a payload by key

extension Dictionary where Key == String, Value == WireJSON {
  /// A request's `data`, or an event's fields, read by the typed key.
  package subscript(key: WireKey) -> WireJSON? { self[key.rawValue] }
}

// MARK: - Building a payload

/// A payload either side writes, keyed by `WireKey`: a request's `data`, a reply's, or an
/// event's fields.
///
/// A `WireJSON` object behind a typed front, so the helper writes with the same value model
/// the server reads with, and both encode through `JSONEncoder`. Built from `WireKey`s, with
/// each value converted through `WireValue` at construction, which is where the two rules of
/// this wire are applied once:
///
/// - **A nil is dropped, never written as a null.** Each side branches on key PRESENCE for
///   `mutedUntil`, `latitude` and the like, and an absent key is a different answer from a
///   null one.
/// - **A non-finite number is dropped the same way.** JSON has no form for NaN or infinity,
///   and a measured `Double` (a FindMy coordinate) can be either. Deciding here, when the
///   payload is built, means nothing downstream has to guard for it: the encoder never meets
///   a value it cannot write.
package struct WireObject: Sendable, Equatable, ExpressibleByDictionaryLiteral {

  /// The string-keyed form, as it goes on the wire.
  package private(set) var fields: [String: WireJSON]

  package init(_ pairs: [WireKey: (any WireValue)?]) {
    fields = [:]
    fields.reserveCapacity(pairs.count)
    for (key, value) in pairs {
      if let json = value?.wireJSON { fields[key.rawValue] = json }
    }
  }

  package init(dictionaryLiteral elements: (WireKey, (any WireValue)?)...) {
    fields = [:]
    fields.reserveCapacity(elements.count)
    for (key, value) in elements {
      if let json = value?.wireJSON { fields[key.rawValue] = json }
    }
  }

  /// Free-form fields the contract does not model: the FaceTime debug dump, whose keys
  /// are whatever the bridge found worth printing. The ONLY way a string key gets in, and
  /// it says so at the call site.
  package init(untyped fields: [String: String]) {
    self.fields = fields.mapValues(WireJSON.string)
  }

  package subscript(key: WireKey) -> WireJSON? {
    get { fields[key.rawValue] }
    set { fields[key.rawValue] = newValue }
  }

  /// Sets `key` to `value` by the same rules as the initializer: nil and non-finite drop it.
  package mutating func set(_ key: WireKey, _ value: (any WireValue)?) {
    fields[key.rawValue] = value?.wireJSON
  }

  /// The fields of both, `other`'s winning where a key is in each.
  package func merging(_ other: WireObject) -> WireObject {
    var merged = self
    merged.fields.merge(other.fields) { _, new in new }
    return merged
  }

  /// The payload as one JSON value.
  package var json: WireJSON { .object(fields) }
}

/// A value a `WireObject` can carry, and the JSON it becomes. Nil means "leave the key out".
package protocol WireValue {
  var wireJSON: WireJSON? { get }
}

extension String: WireValue {
  package var wireJSON: WireJSON? { .string(self) }
}

extension Bool: WireValue {
  package var wireJSON: WireJSON? { .bool(self) }
}

extension Int: WireValue {
  package var wireJSON: WireJSON? { .number(Double(self)) }
}

extension Double: WireValue {
  /// Nil for NaN and infinity: see `WireObject`.
  package var wireJSON: WireJSON? { isFinite ? .number(self) : nil }
}

extension WireJSON: WireValue {
  package var wireJSON: WireJSON? { self }
}

extension WireObject: WireValue {
  package var wireJSON: WireJSON? { json }
}

extension Optional: WireValue where Wrapped: WireValue {
  package var wireJSON: WireJSON? { self?.wireJSON }
}

extension Array: WireValue where Element: WireValue {
  /// An element with no JSON form (a non-finite number) is left out of the list.
  package var wireJSON: WireJSON? { .array(compactMap(\.wireJSON)) }
}

extension Dictionary: WireValue where Key == String, Value: WireValue {
  package var wireJSON: WireJSON? { .object(compactMapValues(\.wireJSON)) }
}
