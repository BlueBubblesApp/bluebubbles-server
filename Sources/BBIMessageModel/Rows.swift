//  Rows
//  Value types over chat.db rows.
//
//  Deliberately dumb: they hold columns and nothing else. Business rules live above them, so
//  a schema change touches one layer.
//
//  Declared apart from the readers that fill them, because a module that only READS a row
//  (the MCP tools) would otherwise link GRDB and every chat.db reader to name one, and a
//  module that can name a reader can run it. Mapping a row's cells is
//  `RowMapping.swift` in `BBIMessage`, through the package-visible initializer each type
//  carries; nothing outside this package can build a row from parts.
//
//  An optional here is NOT a statement about the schema. `MappedRow.optional` reads an absent
//  column, a NULL cell and a mistyped one alike as nil, and several columns every schema has
//  are nullable (`text`, `subject`, `handle_id`). A field whose column only some schemas
//  have, and whose key the wire therefore leaves out where the column is absent, is a
//  `SchemaColumn` in `IMessageRow.schemaVariant`, which carries that distinction; the
//  optional of the same name beside it is its value alone, for readers that only want that.

import BBCore
import Foundation
import Logging

/// The fields of a message that can move after it is written: what the change detector holds
/// for each GUID and compares to decide that a message was updated.
///
/// One type for both row shapes it is taken from, the narrow fingerprint query and a fully
/// hydrated `IMessageRow`, so a field added to one cannot be missing from the other. A
/// fingerprint the detector cached from one shape and compares against the other would then
/// report that field as moved on every tick, or never.
package struct MessageFingerprint: Sendable, Hashable {
  /// Converted exactly as `IMessageRow` converts them: a zero column is "not set" and
  /// reads as nil, so a fingerprint taken from either row shape compares equal.
  package let date: AppleTimestamp?
  package let dateRead: AppleTimestamp?
  package let dateDelivered: AppleTimestamp?
  package let datePlayed: AppleTimestamp?
  package let dateEdited: AppleTimestamp?
  package let dateRetracted: AppleTimestamp?
  package let didNotifyRecipient: Bool?
  package let error: Int
  /// `associated_message_type`. It moves once in a row's life and only on an app balloon:
  /// Messages rewrites the turn a session update supersedes to 3 when the update lands (the
  /// first turn from 0, a later one from 2), on the sending Mac as well as on the recipient's
  /// device, and nothing else in the row changes. A client drawing a session as one balloon
  /// has to hear that a turn is now superseded, so the rewrite is an update rather than a
  /// silent edit. MEASURED on 27.0.1 with turns this server sent.
  package let associatedMessageType: Int

  package init(
    date: AppleTimestamp?, dateRead: AppleTimestamp?, dateDelivered: AppleTimestamp?,
    datePlayed: AppleTimestamp?, dateEdited: AppleTimestamp?, dateRetracted: AppleTimestamp?,
    didNotifyRecipient: Bool?, error: Int, associatedMessageType: Int
  ) {
    self.date = date
    self.dateRead = dateRead
    self.dateDelivered = dateDelivered
    self.datePlayed = datePlayed
    self.dateEdited = dateEdited
    self.dateRetracted = dateRetracted
    self.didNotifyRecipient = didNotifyRecipient
    self.error = error
    self.associatedMessageType = associatedMessageType
  }

  package init(_ message: IMessageRow) {
    self.init(
      date: message.date, dateRead: message.dateRead, dateDelivered: message.dateDelivered,
      datePlayed: message.datePlayed, dateEdited: message.dateEdited,
      dateRetracted: message.dateRetracted, didNotifyRecipient: message.didNotifyRecipient,
      error: message.error, associatedMessageType: message.associatedMessageType)
  }
}

/// A message's identity and its fingerprint: one row of the change detector's query. See
/// `ChangeFeed.messageFingerprints`.
package struct MessageFingerprintRow: Sendable, Hashable {
  package let rowID: Int64
  package let guid: String
  package let fingerprint: MessageFingerprint

  package init(rowID: Int64, guid: String, fingerprint: MessageFingerprint) {
    self.rowID = rowID
    self.guid = guid
    self.fingerprint = fingerprint
  }
}

/// When a chat was last read: one row of the change detector's chat query. See
/// `ChangeFeed.chatReadMarks(readAfter:)`.
///
/// Keyed by `rowID`, never by `guid`: the GUID is carried only to be put on the wire, because
/// it is not comparable (`ChatGUID`), and the ROWID is what the detector remembers.
package struct ChatReadMark: Sendable, Hashable {
  package let rowID: Int64
  package let guid: String
  /// `chat.last_read_message_timestamp`, raw. Never nil here: the query selects only rows
  /// whose value is past a floor, and an unset column is zero.
  package let lastRead: AppleTimestamp

  package init(rowID: Int64, guid: String, lastRead: AppleTimestamp) {
    self.rowID = rowID
    self.guid = guid
    self.lastRead = lastRead
  }
}

package struct IMessageRow: Sendable {

  package let rowID: Int64
  package let guid: String
  /// Frequently NULL; the real content is in `attributedBody`.
  package let text: String?
  package let attributedBody: Data?
  package let subject: String?
  package let handleID: Int64?
  package let otherHandle: Int64?
  package let country: String?
  package let service: String?
  package let error: Int

  package let date: AppleTimestamp?
  package let dateRead: AppleTimestamp?
  package let dateDelivered: AppleTimestamp?
  package let datePlayed: AppleTimestamp?
  package let timeExpressiveSendPlayed: AppleTimestamp?

  package let isDelivered: Bool
  package let isFromMe: Bool
  package let isRead: Bool
  package let isSent: Bool
  package let isEmpty: Bool
  package let isDelayed: Bool
  package let isAutoReply: Bool
  package let isSystemMessage: Bool
  package let isServiceMessage: Bool
  package let isForward: Bool
  package let isArchived: Bool
  package let isAudioMessage: Bool
  package let isPlayed: Bool
  package let isCorrupt: Bool
  package let isSpam: Bool
  package let isExpirable: Bool
  package let hasDDResults: Bool
  package let wasDataDetected: Bool
  package let wasDeduplicated: Bool
  package let cacheHasAttachments: Bool
  package let cacheRoomnames: String?

  package let itemType: Int
  package let groupTitle: String?
  package let groupActionType: Int
  package let shareStatus: Int?
  package let shareDirection: Int?
  package let balloonBundleID: String?
  package let expressiveSendStyleID: String?
  /// Prefixed: `p:0/GUID`, `bp:GUID`, or bare. The prefix is meaningful.
  package let associatedMessageGUID: String?
  package let associatedMessageType: Int
  /// The emoji of an emoji tapback (types 2006 / 3006). SEQUOIA and later; nil elsewhere.
  ///
  /// This said Sonoma. `SchemaProfile` lists `associated_message_emoji` as a Sequoia
  /// addition, `MessageMutation.checkEmojiReactionSupported` gates on macOS 15, and the
  /// committed fixtures agree: `chat-sonoma.db` has no such column and `chat-sequoia.db`
  /// has it. Three places right and one wrong is the shape that gets believed.
  package let associatedMessageEmoji: String?
  /// Send Later. 2 means the user scheduled it; 0 means an ordinary message.
  package let scheduleType: Int
  /// Where a scheduled message is in its life. 1 is scheduled and undelivered.
  package let scheduleState: Int

  // High Sierra and later.
  package let threadOriginatorGUID: String?
  package let threadOriginatorPart: String?
  package let replyToGUID: String?

  /// The fields whose column only some schemas have, each saying whether this one does. The
  /// serializer emits a key for one exactly when it is `present`.
  package struct SchemaVariant: Sendable {
    /// High Sierra and later.
    package let payloadData: SchemaColumn<Data>
    package let messageSummaryInfo: SchemaColumn<Data>
    /// Ventura and later. A zero date is unset, and `present(nil)`.
    package let dateEdited: SchemaColumn<AppleTimestamp>
    package let dateRetracted: SchemaColumn<AppleTimestamp>
    package let partCount: SchemaColumn<Int>
    /// Monterey and later.
    package let wasDeliveredQuietly: SchemaColumn<Bool>
    package let didNotifyRecipient: SchemaColumn<Bool>

    package init(
      payloadData: SchemaColumn<Data>,
      messageSummaryInfo: SchemaColumn<Data>,
      dateEdited: SchemaColumn<AppleTimestamp>,
      dateRetracted: SchemaColumn<AppleTimestamp>,
      partCount: SchemaColumn<Int>,
      wasDeliveredQuietly: SchemaColumn<Bool>,
      didNotifyRecipient: SchemaColumn<Bool>
    ) {
      self.payloadData = payloadData
      self.messageSummaryInfo = messageSummaryInfo
      self.dateEdited = dateEdited
      self.dateRetracted = dateRetracted
      self.partCount = partCount
      self.wasDeliveredQuietly = wasDeliveredQuietly
      self.didNotifyRecipient = didNotifyRecipient
    }
  }
  package let schemaVariant: SchemaVariant

  // The values of `schemaVariant`, nil for an absent column and an empty cell alike.
  package var payloadData: Data? { schemaVariant.payloadData.value }
  package var messageSummaryInfo: Data? { schemaVariant.messageSummaryInfo.value }
  package var dateEdited: AppleTimestamp? { schemaVariant.dateEdited.value }
  package var dateRetracted: AppleTimestamp? { schemaVariant.dateRetracted.value }
  package var partCount: Int? { schemaVariant.partCount.value }
  package var wasDeliveredQuietly: Bool? { schemaVariant.wasDeliveredQuietly.value }
  package var didNotifyRecipient: Bool? { schemaVariant.didNotifyRecipient.value }

  /// Every stored field, for the readers in `BBIMessage` that map a row's cells.
  package init(
    rowID: Int64,
    guid: String,
    text: String?,
    attributedBody: Data?,
    subject: String?,
    handleID: Int64?,
    otherHandle: Int64?,
    country: String?,
    service: String?,
    error: Int,
    date: AppleTimestamp?,
    dateRead: AppleTimestamp?,
    dateDelivered: AppleTimestamp?,
    datePlayed: AppleTimestamp?,
    timeExpressiveSendPlayed: AppleTimestamp?,
    isDelivered: Bool,
    isFromMe: Bool,
    isRead: Bool,
    isSent: Bool,
    isEmpty: Bool,
    isDelayed: Bool,
    isAutoReply: Bool,
    isSystemMessage: Bool,
    isServiceMessage: Bool,
    isForward: Bool,
    isArchived: Bool,
    isAudioMessage: Bool,
    isPlayed: Bool,
    isCorrupt: Bool,
    isSpam: Bool,
    isExpirable: Bool,
    hasDDResults: Bool,
    wasDataDetected: Bool,
    wasDeduplicated: Bool,
    cacheHasAttachments: Bool,
    cacheRoomnames: String?,
    itemType: Int,
    groupTitle: String?,
    groupActionType: Int,
    shareStatus: Int?,
    shareDirection: Int?,
    balloonBundleID: String?,
    expressiveSendStyleID: String?,
    associatedMessageGUID: String?,
    associatedMessageType: Int,
    associatedMessageEmoji: String?,
    scheduleType: Int,
    scheduleState: Int,
    threadOriginatorGUID: String?,
    threadOriginatorPart: String?,
    replyToGUID: String?,
    schemaVariant: SchemaVariant
  ) {
    self.rowID = rowID
    self.guid = guid
    self.text = text
    self.attributedBody = attributedBody
    self.subject = subject
    self.handleID = handleID
    self.otherHandle = otherHandle
    self.country = country
    self.service = service
    self.error = error
    self.date = date
    self.dateRead = dateRead
    self.dateDelivered = dateDelivered
    self.datePlayed = datePlayed
    self.timeExpressiveSendPlayed = timeExpressiveSendPlayed
    self.isDelivered = isDelivered
    self.isFromMe = isFromMe
    self.isRead = isRead
    self.isSent = isSent
    self.isEmpty = isEmpty
    self.isDelayed = isDelayed
    self.isAutoReply = isAutoReply
    self.isSystemMessage = isSystemMessage
    self.isServiceMessage = isServiceMessage
    self.isForward = isForward
    self.isArchived = isArchived
    self.isAudioMessage = isAudioMessage
    self.isPlayed = isPlayed
    self.isCorrupt = isCorrupt
    self.isSpam = isSpam
    self.isExpirable = isExpirable
    self.hasDDResults = hasDDResults
    self.wasDataDetected = wasDataDetected
    self.wasDeduplicated = wasDeduplicated
    self.cacheHasAttachments = cacheHasAttachments
    self.cacheRoomnames = cacheRoomnames
    self.itemType = itemType
    self.groupTitle = groupTitle
    self.groupActionType = groupActionType
    self.shareStatus = shareStatus
    self.shareDirection = shareDirection
    self.balloonBundleID = balloonBundleID
    self.expressiveSendStyleID = expressiveSendStyleID
    self.associatedMessageGUID = associatedMessageGUID
    self.associatedMessageType = associatedMessageType
    self.associatedMessageEmoji = associatedMessageEmoji
    self.scheduleType = scheduleType
    self.scheduleState = scheduleState
    self.threadOriginatorGUID = threadOriginatorGUID
    self.threadOriginatorPart = threadOriginatorPart
    self.replyToGUID = replyToGUID
    self.schemaVariant = schemaVariant
  }

  /// The message text, preferring `attributedBody` when `text` is empty.
  ///
  /// Mirrors `universalText(true)`: attachment placeholders stripped, whitespace trimmed.
  package func universalText() -> String? {
    universalText(decoded: nil)
  }

  /// - Parameter decoded: a body the caller has ALREADY decoded, or nil to decode here.
  ///
  /// The serializer decodes `attributedBody` for its own field a few lines after asking for
  /// this, so without somewhere to hand the result the same typedstream was parsed twice for
  /// every row of every page. It is passed rather than returned because the caller only has
  /// one when it needed one anyway: `text` being present means neither path decodes at all.
  package func universalText(decoded: AttributedBody?) -> String? {
    Self.universalText(
      text: text, attributedBody: attributedBody, decoded: decoded,
      logMetadata: ["messageGuid": .string(guid)])
  }

  /// What a message says, from whichever column holds it: THE rule, for the wire `text` and
  /// for the search index alike.
  ///
  /// `text` when it has anything in it, cleaned; otherwise the decoded `attributedBody`,
  /// cleaned the same way. The indexer once resolved this itself, without the trim and from
  /// the decoder's raw `string`, so the index and the response disagreed about what a
  /// message said, and its decode failures vanished. Static, so a caller holding the two
  /// columns rather than a row reaches the same answer.
  ///
  /// `logMetadata` identifies the row in the one line a failed decode writes: a GUID or a
  /// ROWID, neither of them personal data.
  package static func universalText(
    text: String?, attributedBody: Data?, decoded: AttributedBody? = nil,
    logMetadata: Logger.Metadata
  ) -> String? {
    if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      return AttributedBodyDecoder.cleanText(text)
    }
    if let decoded {
      return decoded.text.isEmpty ? nil : decoded.text
    }
    guard let attributedBody, !attributedBody.isEmpty else { return nil }
    // REPORTED, not swallowed. The rule is that a `try?` says where the failure goes, and
    // this one named nowhere and logged nothing: a blob the shim rejects — the torn-row
    // case `BBTypedStreamShim` exists for — became a null body and, through this method, a
    // null `text`. A message with no words, and no trace anywhere of why.
    //
    // The error's `reason` is the shim's own and carries no message content.
    do {
      let decoded = try AttributedBodyDecoder.decode(attributedBody)
      return decoded.text.isEmpty ? nil : decoded.text
    } catch {
      var metadata = logMetadata
      metadata["reason"] = .string(String(describing: error))
      Rows.logger.debug(
        "Could not decode an attributedBody; the message will have no text",
        metadata: metadata)
      return nil
    }
  }

  /// A reaction targets a message, optionally a specific part.
  ///
  /// `associated_message_guid` carries a prefix that encodes which: `p:0/GUID` means part
  /// 0, `bp:GUID` is the balloon-plugin form, and a bare GUID targets the whole message.
  package var associatedMessageTarget: (guid: String, partIndex: Int)? {
    guard let raw = associatedMessageGUID, !raw.isEmpty else { return nil }
    if raw.hasPrefix("p:") {
      let body = raw.dropFirst(2)
      let pieces = body.split(separator: "/", maxSplits: 1)
      if pieces.count == 2, let index = Int(pieces[0]) {
        return (String(pieces[1]), index)
      }
      return (String(body), 0)
    }
    if raw.hasPrefix("bp:") {
      return (String(raw.dropFirst(3)), 0)
    }
    return (raw, 0)
  }
}

package struct ChatRow: Sendable {
  package let rowID: Int64
  package let guid: String
  /// 43 is a group, 45 a direct message. The serializers branch on this.
  package let style: Int
  package let chatIdentifier: String?
  package let serviceName: String?
  package let displayName: String?
  package let roomName: String?
  package let isArchived: Bool
  package let isFiltered: Bool
  package let groupID: String?
  package let lastAddressedHandle: String?
  /// When this chat was last read on any of the account's devices, or nil if it never has been.
  /// Only rises: marking a chat unread leaves it where it was, so it does not say a chat is read.
  package let lastReadMessageTimestamp: AppleTimestamp?
  /// The raw `properties` blob: a binary plist, decoded by the serializer.
  ///
  /// Kept undecoded here for the same reason `attributedBody` is: decoding belongs at the
  /// wire boundary, where the shim's exception barrier already lives.
  package let properties: Data?

  package var isGroup: Bool { style == 43 }

  /// The `style` of a one-to-one chat.
  package static let directStyle = 45

  /// Every stored field, for the readers in `BBIMessage` that map a row's cells.
  package init(
    rowID: Int64,
    guid: String,
    style: Int,
    chatIdentifier: String?,
    serviceName: String?,
    displayName: String?,
    roomName: String?,
    isArchived: Bool,
    isFiltered: Bool,
    groupID: String?,
    lastAddressedHandle: String?,
    lastReadMessageTimestamp: AppleTimestamp?,
    properties: Data?
  ) {
    self.rowID = rowID
    self.guid = guid
    self.style = style
    self.chatIdentifier = chatIdentifier
    self.serviceName = serviceName
    self.displayName = displayName
    self.roomName = roomName
    self.isArchived = isArchived
    self.isFiltered = isFiltered
    self.groupID = groupID
    self.lastAddressedHandle = lastAddressedHandle
    self.lastReadMessageTimestamp = lastReadMessageTimestamp
    self.properties = properties
  }
}

package struct HandleRow: Sendable {
  package let rowID: Int64
  /// The address. Serialized as `address`, not `id`: a rename the wire format requires.
  package let id: String
  package let country: String?
  package let service: String
  package let uncanonicalizedID: String?
  package let personCentricID: String?

  /// Every stored field, for the readers in `BBIMessage` that map a row's cells.
  package init(
    rowID: Int64,
    id: String,
    country: String?,
    service: String,
    uncanonicalizedID: String?,
    personCentricID: String?
  ) {
    self.rowID = rowID
    self.id = id
    self.country = country
    self.service = service
    self.uncanonicalizedID = uncanonicalizedID
    self.personCentricID = personCentricID
  }
}

package struct AttachmentRow: Sendable {
  package let rowID: Int64
  package let guid: String
  /// Uses `~` paths, and the file may be purged to iCloud.
  package let filename: String?
  package let uti: String?
  package let mimeType: String?
  package let transferName: String?
  package let totalBytes: Int64
  package let transferState: Int
  package let isOutgoing: Bool
  package let isSticker: Bool
  package let hideAttachment: Bool
  package let originalGUID: String?
  package let createdDate: AppleTimestamp?
  /// Where a placed sticker sits on its parent, from `sticker_user_info`. Nil for anything
  /// that is not a placed sticker; see `StoredStickerPlacement`.
  package let stickerPlacement: StoredStickerPlacement?

  /// Every stored field, for the readers in `BBIMessage` that map a row's cells.
  package init(
    rowID: Int64,
    guid: String,
    filename: String?,
    uti: String?,
    mimeType: String?,
    transferName: String?,
    totalBytes: Int64,
    transferState: Int,
    isOutgoing: Bool,
    isSticker: Bool,
    hideAttachment: Bool,
    originalGUID: String?,
    createdDate: AppleTimestamp?,
    stickerPlacement: StoredStickerPlacement?
  ) {
    self.rowID = rowID
    self.guid = guid
    self.filename = filename
    self.uti = uti
    self.mimeType = mimeType
    self.transferName = transferName
    self.totalBytes = totalBytes
    self.transferState = transferState
    self.isOutgoing = isOutgoing
    self.isSticker = isSticker
    self.hideAttachment = hideAttachment
    self.originalGUID = originalGUID
    self.createdDate = createdDate
    self.stickerPlacement = stickerPlacement
  }

  /// Expands the stored `~` path. Absence of the file is a state, not an error: it may
  /// have been purged to iCloud and be re-downloadable through the Private API.
  package var resolvedPath: String? {
    guard let filename else { return nil }
    if filename.hasPrefix("~") {
      return NSString(string: filename).expandingTildeInPath
    }
    return filename
  }
}

/// The logger for what goes wrong building a row from cells that did convert. One for the
/// file rather than one per row type, which would be a logger per message. A cell that does
/// not convert is reported by `MappedRow` itself, in BBPersistence.
enum Rows {
  static let logger = Logger(label: "bluebubbles.imessage.rows")
}
