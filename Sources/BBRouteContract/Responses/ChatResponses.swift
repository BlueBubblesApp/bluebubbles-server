//  ChatResponses
//  What the v2 chat routes answer with: the mute, filter and spam controls, a background's
//  description, and the presentation state; and the chat rows the pinned list shares with v1.
//
//  `filter_category` and every presentation field are LEFT OUT where this macOS cannot read
//  them, never sent as `0`, `false` or `null`: a client reads a missing key as "unknown".

/// What Messages' own transcript would present for a conversation.
///
/// Every field is LEFT OUT when this macOS cannot answer it, never sent as `false` or `null`:
/// the signals arrived in different releases, and a client reading a missing
/// `should_present_spam_reason_picker` as `false` hides a control that works.
package struct ChatPresentationResponse: ResponseShape {
  @OmittedWhenNil package var shouldPresentSpamReasonPicker: Bool?
  @OmittedWhenNil package var isReportedAsSpam: Bool?
  @OmittedWhenNil package var wasDetectedAsSmsSpam: Bool?
  @OmittedWhenNil package var wasDetectedAsSpam: Bool?
  @OmittedWhenNil package var isKnownChat: Bool?
  @OmittedWhenNil package var transcriptLoaded: Bool?
  @OmittedWhenNil package var smsSpamFilteringEnabled: Bool?

  package init(
    shouldPresentSpamReasonPicker: Bool?, isReportedAsSpam: Bool?, wasDetectedAsSmsSpam: Bool?,
    wasDetectedAsSpam: Bool?, isKnownChat: Bool?, transcriptLoaded: Bool?,
    smsSpamFilteringEnabled: Bool?
  ) {
    self.shouldPresentSpamReasonPicker = shouldPresentSpamReasonPicker
    self.isReportedAsSpam = isReportedAsSpam
    self.wasDetectedAsSmsSpam = wasDetectedAsSmsSpam
    self.wasDetectedAsSpam = wasDetectedAsSpam
    self.isKnownChat = isKnownChat
    self.transcriptLoaded = transcriptLoaded
    self.smsSpamFilteringEnabled = smsSpamFilteringEnabled
  }

  package static let example = Self(
    shouldPresentSpamReasonPicker: false, isReportedAsSpam: false, wasDetectedAsSmsSpam: false,
    wasDetectedAsSpam: false, isKnownChat: true, transcriptLoaded: false,
    smsSpamFilteringEnabled: true)

  package static let fieldDescriptions = [
    "should_present_spam_reason_picker":
      "Whether the transcript would offer the report-spam prompt. macOS 15 and later.",
    "is_reported_as_spam": "Whether this conversation has already been reported.",
    "was_detected_as_sms_spam": "Apple's own SMS spam detection.",
    "was_detected_as_spam": "Apple's own spam detection.",
    "is_known_chat": "Whether ChatKit considers the sender known. macOS 26 and later.",
    "transcript_loaded":
      "Whether Messages has loaded this conversation's transcript. A spam COUNT is only "
      + "meaningful when this is true: the count comes from the messages Messages has in "
      + "memory, not from the database. macOS 15 and later.",
    "sms_spam_filtering_enabled": "Whether SMS spam filtering is switched on at all.",
  ]
}

extension ResponseDeclaration {
  /// What `GET chat/:guid/presentation` answers with.
  package static let chatPresentationState = Self.object(
    ChatPresentationResponse.self,
    summary:
      "What Messages' own transcript would present for this conversation: whether to offer "
      + "the report-spam prompt, whether it has already been reported, and whether the "
      + "transcript has been loaded. Read from ChatKit, which is where the UI reads it, rather "
      + "than reconstructed from IMCore's filter state.\n\n"
      + "**Every field is optional, and a missing one means this macOS cannot answer, never "
      + "`false`.** The signals arrived in different releases: the prompt and the load flag "
      + "in macOS 15, the known-chat flag in macOS 26. Treating an absent "
      + "`should_present_spam_reason_picker` as `false` hides a control that works.")
}

/// Whether a conversation is muted, and until when.
package struct ChatMuteResponse: ResponseShape {
  package let isMuted: Bool
  package let isIndefinite: Bool
  package let mutedUntil: Int64?

  package init(isMuted: Bool, isIndefinite: Bool, mutedUntil: Int64?) {
    self.isMuted = isMuted
    self.isIndefinite = isIndefinite
    self.mutedUntil = mutedUntil
  }

  package static let example = Self(
    isMuted: true, isIndefinite: false, mutedUntil: 1_788_399_719_000)

  package static let fieldDescriptions = [
    "is_muted": "Whether alerts are hidden for this conversation now.",
    "is_indefinite": "Whether the mute has no end: Messages' own Hide Alerts.",
    "muted_until":
      "When the mute lifts, in epoch milliseconds. Null when it is not muted or never lifts.",
  ]
}

/// Whether the other side of a conversation is typing.
package struct ChatTypingResponse: ResponseShape {
  package let isTyping: Bool

  package init(isTyping: Bool) {
    self.isTyping = isTyping
  }

  package static let example = Self(isTyping: true)

  package static let fieldDescriptions = [
    "is_typing":
      "Whether Messages is showing a typing indicator from the other side of the "
      + "conversation now."
  ]
}

/// How Messages has filed a conversation.
package struct ChatFilterResponse: ResponseShape {
  package let isFiltered: Int
  package let isKnownSender: Bool
  package let isInUnknownSendersFilter: Bool
  package let wasDetectedAsSmsSpam: Bool
  package let canReportJunk: Bool
  @OmittedWhenNil package var filterCategory: Int?

  package init(
    isFiltered: Int, isKnownSender: Bool, isInUnknownSendersFilter: Bool,
    wasDetectedAsSmsSpam: Bool, canReportJunk: Bool, filterCategory: Int?
  ) {
    self.isFiltered = isFiltered
    self.isKnownSender = isKnownSender
    self.isInUnknownSendersFilter = isInUnknownSendersFilter
    self.wasDetectedAsSmsSpam = wasDetectedAsSmsSpam
    self.canReportJunk = canReportJunk
    self.filterCategory = filterCategory
  }

  package static let example = Self(
    isFiltered: 0, isKnownSender: true, isInUnknownSendersFilter: false,
    wasDetectedAsSmsSpam: false, canReportJunk: false, filterCategory: 1)

  package static let fieldDescriptions = [
    "is_filtered": "IMCore's filter state for the conversation, as the integer it stores.",
    "is_known_sender": "Whether the sender is known: in Contacts, or accepted.",
    "is_in_unknown_senders_filter": "Whether it sits under Unknown Senders.",
    "was_detected_as_sms_spam": "Apple's own SMS spam detection.",
    "can_report_junk": "Whether Messages would offer Report Junk for it.",
    "filter_category":
      "Which list it is filed under, as IMCore's integer. Absent on a macOS that cannot "
      + "read it, macOS 27 among them: read a missing key as unknown, never as the inbox.",
  ]
}

/// What marking a conversation as spam or junk did.
package struct ChatSpamResponse: ResponseShape {
  package let messageCount: Int
  package let reportedToCarrier: Bool
  package let dryRun: Bool
  package let filter: ChatFilterResponse

  package init(
    messageCount: Int, reportedToCarrier: Bool, dryRun: Bool, filter: ChatFilterResponse
  ) {
    self.messageCount = messageCount
    self.reportedToCarrier = reportedToCarrier
    self.dryRun = dryRun
    self.filter = filter
  }

  package static let example = Self(
    messageCount: 4, reportedToCarrier: false, dryRun: false, filter: ChatFilterResponse.example)

  package static let fieldDescriptions = [
    "message_count": "How many of the conversation's messages it covered.",
    "reported_to_carrier":
      "Whether it was reported to the carrier, which sends an SMS from this number and "
      + "cannot be withdrawn.",
    "dry_run": "Whether this was a dry run, which counts and changes nothing.",
    "filter": "How the conversation is filed now.",
  ]
}

/// What emptying a conversation did.
package struct ChatClearedResponse: ResponseShape {
  package let deleted: Bool

  package init(deleted: Bool) { self.deleted = deleted }

  package static let example = Self(deleted: true)

  package static let fieldDescriptions = [
    "deleted": "Whether Messages reported the history deleted. The conversation itself stays."
  ]
}

/// A conversation's background, when it is on this Mac.
package struct ChatBackgroundAvailableResponse: ResponseShape {
  package let available: Bool
  package let identifier: String
  package let contentType: String
  package let byteSize: Int
  package let luminance: Double?
  package let isHighKey: Bool?
  package let extensionIdentifier: String?

  package init(
    identifier: String, contentType: String, byteSize: Int, luminance: Double?,
    isHighKey: Bool?, extensionIdentifier: String?
  ) {
    self.available = true
    self.identifier = identifier
    self.contentType = contentType
    self.byteSize = byteSize
    self.luminance = luminance
    self.isHighKey = isHighKey
    self.extensionIdentifier = extensionIdentifier
  }

  package static let example = Self(
    identifier: "6A0B1C2D-3E4F-4051-8263-7485A6B7C8D9", contentType: "image/heic",
    byteSize: 482_133, luminance: 0.25, isHighKey: false,
    extensionIdentifier: "com.apple.messages.backgrounds")

  package static let fieldDescriptions = [
    "available": "Always true here: the image is on this Mac.",
    "identifier": "The background's identifier, which changes when it is replaced.",
    "content_type": "The image's MIME type.",
    "byte_size": "The image's size.",
    "luminance":
      "How light the image is, 0 to 1: what Messages tints its bubbles by, so a client "
      + "drawing a transcript over it can keep text legible. Null when Messages keeps none.",
    "is_high_key": "Whether the image is predominantly light. Null when Messages keeps none.",
    "extension_identifier": "The extension that made it. Null for a photo.",
  ]
}

/// A conversation's background, when it is not on this Mac.
package struct ChatBackgroundMissingResponse: ResponseShape {
  package let available: Bool
  package let identifier: String?

  package init(identifier: String?) {
    self.available = false
    self.identifier = identifier
  }

  package static let example = Self(identifier: "6A0B1C2D-3E4F-4051-8263-7485A6B7C8D9")

  package static let fieldDescriptions = [
    "available": "Always false here: the image is not on this Mac.",
    "identifier":
      "The background that is set but not downloaded, which a fetch can ask for. Null when "
      + "the conversation has no background at all.",
  ]
}

/// What asking for a conversation's background did.
package struct ChatBackgroundFetchResponse: ResponseShape {
  package let requested: Bool
  package let identifier: String?
  package let available: Bool

  package init(identifier: String?, available: Bool) {
    self.requested = true
    self.identifier = identifier
    self.available = available
  }

  package static let example = Self(
    identifier: "6A0B1C2D-3E4F-4051-8263-7485A6B7C8D9", available: true)

  package static let fieldDescriptions = [
    "requested": "Always true: the download was asked for.",
    "identifier": "The background asked for. Null when the conversation has none.",
    "available": "Whether it had arrived by the time the route answered.",
  ]
}

extension ResponseDeclaration {
  /// What `GET chat/:guid/typing` answers with.
  package static let chatTypingStatus = Self.object(
    ChatTypingResponse.self, summary: "Whether the other side of the conversation is typing.")

  /// What `GET chat/:guid/mute` answers with.
  package static let chatMuteState = Self.object(
    ChatMuteResponse.self, summary: "Whether the conversation is muted, and until when.")

  /// What `POST chat/:guid/mute` answers with.
  package static let chatMute = Self.object(
    ChatMuteResponse.self, summary: "The mute state, read back after muting.")

  /// What `DELETE chat/:guid/mute` answers with.
  package static let chatUnmute = Self.object(
    ChatMuteResponse.self, summary: "The mute state, read back after unmuting.")

  /// What `GET chat/:guid/filter` answers with.
  package static let chatFilterState = Self.object(
    ChatFilterResponse.self, summary: "How Messages has filed the conversation.")

  /// What `POST chat/:guid/filter` answers with.
  package static let chatSetFilter = Self.object(
    ChatFilterResponse.self, summary: "How the conversation is filed, read back after moving it.")

  /// What `POST chat/:guid/known` answers with.
  package static let chatMarkKnown = Self.object(
    ChatFilterResponse.self,
    summary: "How the conversation is filed, read back after accepting its sender.")

  /// What `POST chat/:guid/spam` answers with.
  package static let chatMarkSpam = Self.object(
    ChatSpamResponse.self,
    summary:
      "What marking the conversation as spam covered, and how it is filed now. Raises an "
      + "alert on this Mac unless it was a dry run.")

  /// What `POST chat/:guid/junk` answers with.
  package static let chatReportJunk = Self.object(
    ChatSpamResponse.self,
    summary:
      "What reporting the conversation as junk covered, and how it is filed now. Raises an "
      + "alert on this Mac unless it was a dry run.")

  /// What `DELETE chat/:guid/messages` answers with.
  package static let chatClearHistory = Self.object(
    ChatClearedResponse.self,
    summary:
      "Whether the history went. Not reversible, and gone from every device on the account; "
      + "refused without `{\"confirm\": true}`.")

  /// What `GET chat/:guid/background/info` answers with: one of two shapes, by whether the
  /// image is on this Mac.
  package static let chatBackgroundInfo = Self.oneOf(
    [
      ResponseVariant(
        ChatBackgroundAvailableResponse.self,
        when: "When the background is on this Mac: everything about it but the bytes."),
      ResponseVariant(
        ChatBackgroundMissingResponse.self,
        when:
          "When it is not: set but not downloaded (an `identifier`), or not set at all "
          + "(`identifier` null)."),
    ],
    summary:
      "Everything about the conversation's background except the bytes, which "
      + "`GET :guid/background` serves.")

  /// What `POST chat/:guid/background/fetch` answers with.
  package static let chatFetchBackground = Self.object(
    ChatBackgroundFetchResponse.self,
    summary:
      "Asks Messages to download the background, waiting up to `wait` seconds for it, and "
      + "says whether it arrived. Needs the Private API.")

  /// What `GET chat/pin` answers with.
  package static let chatPinned = Self.entityList(
    .chat,
    summary:
      "The pinned conversations, in DISPLAY ORDER: a client syncing pins keeps this order "
      + "rather than treating the list as a set.")

  /// What `POST chat/:guid/pin` answers with.
  package static let chatPin = Self.empty(
    summary: "Nothing. Read the conversation back to confirm the pin.")

  /// What `POST chat/:guid/share/contact/decline` answers with.
  package static let chatDeclineContactSharing = Self.empty(
    summary: "Nothing. Messages stops offering to share this account's card with the chat.")

  /// What `DELETE chat/:guid/pin` answers with.
  package static let chatUnpin = Self.empty(
    summary: "Nothing. The conversation is no longer pinned.")
}
