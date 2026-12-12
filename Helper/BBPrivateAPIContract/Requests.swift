//  BBPrivateAPIContract: Requests
//  Every request the server sends a helper, one type per action.
//
//  Each type below is one `HelperRequest`: the action it is sent as, its budget, its reply
//  type, and its fields' encoding (`wire`, which only the server writes) beside their
//  decoding (`init(wire:)`, which only a helper reads). A field therefore has one spelling,
//  one type and one rule for absence, and a request cannot be dropped or defaulted on one
//  side alone. `HelperRequestRoundTripTests` sends every action through the real socket to a
//  recording bridge and checks both that what arrived equals what was sent and that what the
//  client returned equals what the bridge answered.
//
//  A request whose fields the contract already models as a role method's argument
//  (`SendMessageRequest`, `ChatMuteRequest`, …) conforms itself, and is named in the
//  namespace by a typealias so a dispatch reads `MessagesHelper.SendMessage` for every action
//  alike. The rest are small structs here.
//
//  THE RULES, which are `WireCodec.swift`'s: a field the request requires and the payload
//  lacks, or carries with the wrong type, is `PrivateAPIError.protocolMismatch` naming the
//  request and the field: a server and a helper from different builds, never something
//  Messages decided. An optional field is OMITTED when it has no value, never sent as null.
//  Times are epoch milliseconds.
//
//  Split by role: this file holds the namespaces, the shapes several requests share, and the
//  sends, stickers and polls; `Requests+Chats.swift` the scheduled and sent messages, chats,
//  muting, filtering and presence; `Requests+Account.swift` handles, the account, FindMy,
//  liveness and FaceTime.
//
//  Changing a field, a reply type or a budget here changes the protocol: bump
//  `HelperProtocol.version`, and `HelperProtocolFingerprintTests` says so if you do not.
//
//  Foundation only: this is compiled into Messages.app and FaceTime.app, so nothing here may
//  trap on a malformed payload.

import Foundation

// MARK: - Namespaces

/// Every request the Messages helper understands, one type per `MessagesHelperAction`.
package enum MessagesHelper {}

/// Every request the FaceTime helper understands, one type per `FaceTimeHelperAction`.
package enum FaceTimeHelper {}

// MARK: - Sending

extension MessagesHelper {
  package typealias SendMessage = SendMessageRequest
  package typealias SendMultipart = SendMultipartRequest
  package typealias SendAppMessage = SendAppMessageRequest
  package typealias SendAttachment = SendAttachmentRequest
  package typealias SendReaction = ReactionRequest
  package typealias SendSticker = SendStickerRequest
  package typealias SaveSticker = SaveStickerRequest
  package typealias CreatePoll = PollCreateRequest
  package typealias UpdatePoll = PollUpdateRequest
  package typealias VotePoll = PollVoteRequest
  package typealias SetChatMute = ChatMuteRequest
  package typealias StartSharingFindMyLocation = FindMyShareRequest
}

extension SendMessageRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendMessage
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .message: text,
      .subject: subject,
      .effectId: effectId,
      .selectedMessageGuid: replyTo?.rawValue,
      .partIndex: replyPartIndex,
      .ddScan: scanForLinks,
      .textFormatting: formatting.wireList,
      .scheduledFor: scheduledFor?.wireMilliseconds,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      text: try wire.string(.message),
      subject: try wire.optionalString(.subject),
      effectId: try wire.optionalString(.effectId),
      replyTo: try wire.optionalString(.selectedMessageGuid).map { MessageGUID($0) },
      replyPartIndex: try wire.optionalInt(.partIndex),
      scanForLinks: try wire.bool(.ddScan),
      formatting: try wire.formatting(),
      scheduledFor: try wire.optionalDate(.scheduledFor))
  }
}

extension SendMultipartRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendMultipart
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .parts: parts.map(\.wire),
      .subject: subject,
      .effectId: effectId,
      .selectedMessageGuid: replyTo?.rawValue,
      .partIndex: replyPartIndex,
      .ddScan: scanForLinks,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      parts: try wire.decodeList(.parts),
      subject: try wire.optionalString(.subject),
      effectId: try wire.optionalString(.effectId),
      replyTo: try wire.optionalString(.selectedMessageGuid).map { MessageGUID($0) },
      replyPartIndex: try wire.optionalInt(.partIndex),
      scanForLinks: try wire.bool(.ddScan))
  }
}

extension MessagePart: WireCodable {
  package var wire: WireObject {
    [
      .text: text,
      .attachment: attachmentPath,
      .mention: mention,
      .textFormatting: formatting.wireList,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      text: try wire.optionalString(.text),
      attachmentPath: try wire.optionalString(.attachment),
      mention: try wire.optionalString(.mention),
      formatting: try wire.formatting())
  }
}

extension FormattedRange: WireCodable {
  package var wire: WireObject {
    [
      .start: start,
      .length: length,
      .styles: styles.map(\.rawValue),
      .effect: effect?.rawValue,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      start: try wire.int(.start),
      length: try wire.int(.length),
      styles: try wire.strings(.styles).map { name in
        guard let style = TextStyle(rawValue: name) else {
          throw PrivateAPIError.protocolMismatch(
            "\(wire.context) names a text style '\(name)' this helper does not know")
        }
        return style
      },
      effect: wire.contains(.effect) ? try wire.value(.effect, as: TextEffect.self) : nil)
  }
}

extension SendAppMessageRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendAppMessage
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .balloonBundleId: balloonBundleID,
      // Base64: the wire is JSON and the payload is an archive.
      .payload: payload.base64EncodedString(),
      .summary: summary,
      // The same key an attachment send uses: it is the file this action sends.
      .filePath: previewImagePath,
      .sessionOriginGuid: sessionOriginGUID,
    ]
  }

  package init(wire: WireReader) throws {
    guard let payload = Data(base64Encoded: try wire.string(.payload)) else {
      throw PrivateAPIError.protocolMismatch(
        "\(wire.context) carries a 'payload' that is not base64")
    }
    self.init(
      chat: try wire.chat(),
      balloonBundleID: try wire.string(.balloonBundleId),
      payload: payload,
      summary: try wire.optionalString(.summary),
      previewImagePath: try wire.optionalString(.filePath),
      sessionOriginGUID: try wire.optionalString(.sessionOriginGuid))
  }
}

extension SendAttachmentRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendAttachment
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [.chatGuid: chat.rawValue, .filePath: filePath, .isAudioMessage: isAudioMessage]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(), filePath: try wire.string(.filePath),
      isAudioMessage: try wire.bool(.isAudioMessage))
  }
}

extension ReactionRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendReaction
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .selectedMessageGuid: target.rawValue,
      .reactionType: reaction.rawValue,
      .partIndex: partIndex,
      .reactionEmoji: emoji,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      target: try wire.message(.selectedMessageGuid),
      reaction: try wire.value(.reactionType, as: ReactionType.self),
      partIndex: try wire.int(.partIndex),
      emoji: try wire.optionalString(.reactionEmoji))
  }
}

// MARK: - Stickers

extension SendStickerRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.sendSticker
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .filePath: filePath,
      .selectedMessageGuid: target.rawValue,
      .partIndex: partIndex,
      .xScalar: placement.xScalar,
      .yScalar: placement.yScalar,
      .scale: placement.scale,
      .rotation: placement.rotation,
      .parentPreviewWidth: placement.parentPreviewWidth,
      .tapback: asTapback,
      .remove: isRemoval,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      filePath: try wire.string(.filePath),
      target: try wire.message(.selectedMessageGuid),
      partIndex: try wire.int(.partIndex),
      placement: StickerPlacement(
        xScalar: try wire.double(.xScalar),
        yScalar: try wire.double(.yScalar),
        scale: try wire.double(.scale),
        rotation: try wire.double(.rotation),
        parentPreviewWidth: try wire.double(.parentPreviewWidth)),
      asTapback: try wire.bool(.tapback),
      isRemoval: try wire.bool(.remove))
  }
}

extension SaveStickerRequest: MessagesHelperRequest {
  package typealias Reply = SavedSticker
  package static let action = MessagesHelperAction.saveSticker
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [.filePath: filePath, .name: name, .accessibilityName: accessibilityName]
  }

  package init(wire: WireReader) throws {
    self.init(
      filePath: try wire.string(.filePath),
      name: try wire.optionalString(.name),
      accessibilityName: try wire.optionalString(.accessibilityName))
  }
}

extension MessagesHelper {
  package struct RemoveStickers: MessagesHelperRequest {
    package typealias Reply = NoReply
    package static let action = MessagesHelperAction.removeStickers
    package static let budget = HelperActionBudget.change
    package let identifiers: [String]

    package init(identifiers: [String]) { self.identifiers = identifiers }
    package var wire: WireObject { [.identifiers: identifiers] }
    package init(wire: WireReader) throws { self.init(identifiers: try wire.strings(.identifiers)) }
  }
}

// MARK: - Polls

extension PollCreateRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.createPoll
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [.chatGuid: chat.rawValue, .title: title, .options: options]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(), title: try wire.string(.title), options: try wire.strings(.options))
  }
}

extension PollUpdateRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.updatePoll
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .rootGuid: rootGUID.rawValue,
      .sessionId: sessionID,
      .title: title,
      .creatorHandle: creatorHandle,
      .options: options.map(\.wire),
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      rootGUID: try wire.message(.rootGuid),
      sessionID: try wire.string(.sessionId),
      title: try wire.string(.title),
      creatorHandle: try wire.optionalString(.creatorHandle),
      options: try wire.decodeList(.options))
  }
}

extension PollOptionSpec: WireCodable {
  package var wire: WireObject {
    [.id: id, .text: text, .creatorHandle: creatorHandle, .canBeEdited: canBeEdited]
  }

  package init(wire: WireReader) throws {
    self.init(
      id: try wire.string(.id),
      text: try wire.string(.text),
      creatorHandle: try wire.optionalString(.creatorHandle),
      canBeEdited: try wire.bool(.canBeEdited))
  }
}

extension PollVoteRequest: MessagesHelperRequest {
  package typealias Reply = SentMessage
  package static let action = MessagesHelperAction.votePoll
  package static let budget = HelperActionBudget.change

  package var wire: WireObject {
    [
      .chatGuid: chat.rawValue,
      .stateGuid: stateGUID.rawValue,
      .sessionId: sessionID,
      .optionIds: optionIDs,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      chat: try wire.chat(),
      stateGUID: try wire.message(.stateGuid),
      sessionID: try wire.string(.sessionId),
      optionIDs: try wire.strings(.optionIds))
  }
}

// MARK: - Shapes several requests share

/// The shape shared by a request that names one message in one chat and nothing else.
package protocol MessageInChatRequest: WireCodable {
  var message: MessageGUID { get }
  var chat: ChatIdentifier { get }
  init(_ message: MessageGUID, chat: ChatIdentifier)
}

extension MessageInChatRequest {
  package var wire: WireObject { [.chatGuid: chat.rawValue, .messageGuid: message.rawValue] }
  package init(wire: WireReader) throws { self.init(try wire.message(), chat: try wire.chat()) }
}

/// The shape shared by a request that names one chat and nothing else.
package protocol ChatOnlyRequest: WireCodable {
  var chat: ChatIdentifier { get }
  init(_ chat: ChatIdentifier)
}

extension ChatOnlyRequest {
  package var wire: WireObject { [.chatGuid: chat.rawValue] }
  package init(wire: WireReader) throws { self.init(try wire.chat()) }
}

/// The shape shared by a request that names one address and nothing else.
package protocol AddressOnlyRequest: WireCodable {
  var address: String { get }
  init(address: String)
}

extension AddressOnlyRequest {
  package var wire: WireObject { [.address: address] }
  package init(wire: WireReader) throws { self.init(address: try wire.string(.address)) }
}

/// The shape shared by a request that carries nothing.
package protocol FieldlessRequest: WireCodable {
  init()
}

extension FieldlessRequest {
  package var wire: WireObject { [:] }
  package init(wire: WireReader) throws { self.init() }
}

/// The shape the spam and junk reports share: one `ChatSpamRequest`.
package protocol SpamReportRequest: WireCodable {
  var request: ChatSpamRequest { get }
  init(_ request: ChatSpamRequest)
}

extension SpamReportRequest {
  package var wire: WireObject {
    [
      .chatGuid: request.chat.rawValue,
      .reportToCarrier: request.reportToCarrier,
      .dryRun: request.dryRun,
    ]
  }

  package init(wire: WireReader) throws {
    self.init(
      ChatSpamRequest(
        chat: try wire.chat(), reportToCarrier: try wire.bool(.reportToCarrier),
        dryRun: try wire.bool(.dryRun)))
  }
}

/// The shape shared by a FaceTime request that names one call and nothing else.
package protocol CallOnlyRequest: WireCodable {
  var callUUID: String { get }
  init(callUUID: String)
}

extension CallOnlyRequest {
  package var wire: WireObject { [.callUUID: callUUID] }
  package init(wire: WireReader) throws { self.init(callUUID: try wire.string(.callUUID)) }
}

/// The shape shared by a FaceTime request that names one conversation and nothing else.
package protocol ConversationOnlyRequest: WireCodable {
  var conversationUUID: String { get }
  init(conversationUUID: String)
}

extension ConversationOnlyRequest {
  package var wire: WireObject { [.conversationUUID: conversationUUID] }
  package init(wire: WireReader) throws {
    self.init(conversationUUID: try wire.string(.conversationUUID))
  }
}

// MARK: - Fields several requests read and write

extension Array where Element == FormattedRange {
  /// `textFormatting`, dropped when there is none so a plain send carries no such key.
  var wireList: [WireObject]? { isEmpty ? nil : map(\.wire) }
}

extension WireReader {
  func chat(_ key: WireKey = .chatGuid) throws -> ChatIdentifier {
    ChatIdentifier(try string(key))
  }

  func message(_ key: WireKey = .messageGuid) throws -> MessageGUID {
    MessageGUID(try string(key))
  }

  /// `textFormatting`; absent is plain text.
  func formatting() throws -> [FormattedRange] {
    contains(.textFormatting) ? try decodeList(.textFormatting) : []
  }
}
