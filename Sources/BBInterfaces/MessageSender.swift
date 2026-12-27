//  MessageSender
//  Sending a message: the backend choice, the four sends and the two associations.
//
//  One job: turning a send request into a `SendOutcome`. The wait for the row it wrote is
//  `SentMessages`, which this holds; the read path is `MessageReader`. See
//  `docs/agents/imessage.md` for the backend-by-backend table this implements.
//
//  A reaction and a sticker are here rather than with the edits because they ARE sends: each
//  is a new row carrying an association, made through the helper's `MessageSending` role.

import BBAppleScript
import BBCore
import BBEvents
import BBIMessage
import BBLicenseModel
import BBPrivateAPI
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Logging

package struct MessageSender: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any PrivateAPIConnection & MessageSending

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let reader: MessageReader
  private let sentMessages: SentMessages
  /// Where an attachment is copied so Messages can read it; see `AttachmentStaging`.
  private let staging: AttachmentStaging
  private let appleScript: AppleScriptMessageSender
  /// The macOS this server is running on, for the gates on formatting, emoji reactions and
  /// Send Later. Injected so each gate can be tested for either answer; see
  /// `MessageInterfaces`.
  private let osMajorVersion: Int
  private let logger: Logger

  package init(
    subscription: SubscriptionGate,
    reader: MessageReader,
    privateAPI: Helper?,
    staging: AttachmentStaging,
    appleScript: AppleScriptMessageSender,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.subscription = subscription
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.sentMessages = SentMessages(reader: reader, events: events, logger: logger)
    self.staging = staging
    self.appleScript = appleScript
    self.osMajorVersion = osMajorVersion
    self.logger = logger
  }

  /// Which backend a send will use.
  ///
  /// Reported rather than discovered: the Private API is an enhancement, not a
  /// prerequisite, and a user without it should be told what they have rather than meeting
  /// a failure at the moment they try to send.
  package enum SendBackend: String, Sendable {
    case privateAPI = "private-api"
    case appleScript = "apple-script"
  }

  /// The Private API only when the MESSAGES helper is registered. A FaceTime helper on its
  /// own socket sends nothing, and a send that chose the Private API on its account failed
  /// with a 500 instead of going through AppleScript.
  package func availableBackend() async -> SendBackend {
    if await door.isConnected(to: HelperHost.messages) {
      return .privateAPI
    }
    return .appleScript
  }

  /// What a send produced.
  ///
  /// The two backends confirm a send differently, and neither confirms it the way the
  /// other does: the Private API reports the GUID Messages assigned, while AppleScript reports
  /// the chat it resolved the send to and no GUID at all. Both facts are kept so a caller can
  /// correlate whichever it has with the row the change detector later announces.
  package struct SendOutcome: Sendable {
    package let backend: SendBackend
    /// The GUID Messages assigned, when the backend reports one.
    package let messageGUID: String?
    /// The chat the message was sent to, as the backend resolved it.
    package let chatGUID: String?
    /// The row Messages wrote, once it appeared. See `awaitSentMessage`.
    ///
    /// Optional because hydration can time out or the read can fail, and a send that reached
    /// Messages must not be reported as a failure because the row was slow or unreadable; see
    /// `serialize`, which falls back to the identifiers.
    package let message: MessageReader.MessageProjection?

    package init(
      backend: SendBackend,
      messageGUID: String? = nil,
      chatGUID: String? = nil,
      message: MessageReader.MessageProjection? = nil
    ) {
      self.backend = backend
      self.messageGUID = messageGUID
      self.chatGUID = chatGUID
      self.message = message
    }
  }

  // MARK: - What a send is asked for
  //
  // One request type per send, all three nested here and all three carrying the same five
  // fields for the association a send can have: `chatGUID`, `subject`, `effectID`,
  // `replyToGUID`, `partIndex`: one calling convention for one operation family.
  //
  // `partIndex` is `Int` on text and `Int?` on the other two, and that is NOT drift to
  // tidy. The contract's `replyPartIndex` is `Int?`, so a text send always sends a value
  // (0 unless asked otherwise) while an attachment or multipart send omits it entirely.
  // Whether the helper distinguishes nil from 0 is its business; making them agree here
  // would change what goes over the wire on one of the two.

  package struct SendTextRequest: Sendable {
    package var chatGUID: String
    package var text: String
    package var subject: String?
    package var effectID: String?
    package var replyToGUID: String?
    package var partIndex: Int
    /// v1's `ddScan`: send the text the way Messages' own compose field does, so a URL in it
    /// goes out as a link balloon with whatever preview Messages fetches. Private API only.
    package var scanForLinks: Bool
    /// Inline styles and effects by UTF-16 range. Private API only, macOS 15 and later.
    package var formatting: [FormattedRange]
    /// "Send Later": when Messages should deliver this. Nil sends now.
    package var scheduledFor: Date?
    /// Forces AppleScript even when the Private API is available. The current server
    /// exposes this as `method`, and clients use it.
    package var forcedBackend: SendBackend?
    /// The client's own id for this send, echoed on the event that announces the sent
    /// row; see `announceMatch`.
    package var tempGUID: String?
    /// The caller named something only the Private API carries that this request has no
    /// field for: v1's `attributedBody`, or a `ddScan` given at all, even as false. It
    /// decides only which sentence an empty send is refused with; see `requireContent()`.
    package var impliesPrivateAPI: Bool

    package init(
      chatGUID: String,
      text: String,
      subject: String? = nil,
      effectID: String? = nil,
      replyToGUID: String? = nil,
      partIndex: Int = 0,
      scanForLinks: Bool = false,
      formatting: [FormattedRange] = [],
      scheduledFor: Date? = nil,
      forcedBackend: SendBackend? = nil,
      tempGUID: String? = nil,
      impliesPrivateAPI: Bool = false
    ) {
      self.chatGUID = chatGUID
      self.text = text
      self.subject = subject
      self.effectID = effectID
      self.replyToGUID = replyToGUID
      self.partIndex = partIndex
      self.scanForLinks = scanForLinks
      self.formatting = formatting
      self.scheduledFor = scheduledFor
      self.forcedBackend = forcedBackend
      self.tempGUID = tempGUID
      self.impliesPrivateAPI = impliesPrivateAPI
    }

    /// The backend a send's CONTENT is judged against, which is deliberately not the one
    /// `sendText` goes on to choose.
    ///
    /// The default is AppleScript, and any field AppleScript cannot carry implies the
    /// Private API. This decides what a caller may ask for; `sendText` decides what this
    /// server can do about it, and refuses a Private API field it cannot send separately.
    var judgedBackend: SendBackend {
      let implied =
        impliesPrivateAPI || subject != nil || effectID != nil || replyToGUID != nil
        || scanForLinks || !formatting.isEmpty || scheduledFor != nil
      return implied ? .privateAPI : (forcedBackend ?? .appleScript)
    }

    /// Refuses a send with nothing in it.
    ///
    /// **Every text send meets this rule, whoever makes it**: `message/text`, Send Later, the
    /// scheduler and the app. The rule is the reference's, and it is in two halves that are
    /// easy to collapse into one and wrong if you do. An empty `text` is legal on its own;
    /// whether the send may go out empty is decided by the backend it is judged against:
    /// AppleScript needs text because it has nothing else to send, and the Private API needs
    /// text OR a subject because either one carries the message. A subject-only send is
    /// therefore accepted, as the reference accepts it.
    ///
    /// The reference's wording, because a client that surfaces the error has been showing
    /// these sentences.
    package func requireContent() throws {
      switch judgedBackend {
      case .appleScript:
        guard !text.isEmpty else {
          throw InterfaceError.invalidRequest(
            "A 'message' is required when sending via AppleScript")
        }
      case .privateAPI:
        guard !text.isEmpty || !(subject ?? "").isEmpty else {
          throw InterfaceError.invalidRequest(
            "A 'message' or 'subject' is required when sending via the Private API")
        }
      }
    }
  }

  package struct SendAttachmentRequest: Sendable {
    package var chatGUID: String
    package var filePath: String
    /// A voice memo. Its own composition in Messages, which is why it cannot carry a
    /// subject, an effect or a reply; see `sendAttachment`.
    package var isAudioMessage: Bool
    package var subject: String?
    package var effectID: String?
    package var replyToGUID: String?
    package var partIndex: Int?
    /// As on `SendTextRequest`.
    package var tempGUID: String?
    /// The backend the client forced, as on `SendTextRequest`. An association overrides it:
    /// a send that names a subject, an effect or a reply goes through the helper's multipart
    /// action whatever this says, as the reference's validator overrides it too.
    package var forcedBackend: SendBackend?

    package init(
      chatGUID: String,
      filePath: String,
      isAudioMessage: Bool = false,
      subject: String? = nil,
      effectID: String? = nil,
      replyToGUID: String? = nil,
      partIndex: Int? = nil,
      tempGUID: String? = nil,
      forcedBackend: SendBackend? = nil
    ) {
      self.chatGUID = chatGUID
      self.filePath = filePath
      self.isAudioMessage = isAudioMessage
      self.subject = subject
      self.effectID = effectID
      self.replyToGUID = replyToGUID
      self.partIndex = partIndex
      self.tempGUID = tempGUID
      self.forcedBackend = forcedBackend
    }

    /// The multipart send this becomes when it carries an association.
    ///
    /// The helper's single-file action has no field for a subject, an effect or a reply, so
    /// a send that names one goes through the multipart action as a one-part message: same
    /// file, same row, with the association the client asked for. Written here rather than
    /// inline so the two requests cannot disagree about what carries over.
    var asMultipart: SendMultipartRequest {
      SendMultipartRequest(
        chatGUID: chatGUID,
        parts: [MessagePart(attachmentPath: filePath)],
        subject: subject,
        effectID: effectID,
        replyToGUID: replyToGUID,
        partIndex: partIndex,
        tempGUID: tempGUID
      )
    }

    /// Whether this names something the single-file action cannot carry.
    var needsMultipart: Bool {
      subject != nil || effectID != nil || replyToGUID != nil
    }
  }

  package struct SendMultipartRequest: Sendable {
    package var chatGUID: String
    /// In the order they arrive, and that order is the point of the route: mention indices
    /// are positional, so a dropped part renumbers every part after it.
    package var parts: [MessagePart]
    package var subject: String?
    package var effectID: String?
    package var replyToGUID: String?
    package var partIndex: Int?
    /// v1's `ddScan`, as on `SendTextRequest`.
    package var scanForLinks: Bool
    /// As on `SendTextRequest`.
    package var tempGUID: String?

    package init(
      chatGUID: String,
      parts: [MessagePart],
      subject: String? = nil,
      effectID: String? = nil,
      replyToGUID: String? = nil,
      partIndex: Int? = nil,
      scanForLinks: Bool = false,
      tempGUID: String? = nil
    ) {
      self.chatGUID = chatGUID
      self.parts = parts
      self.subject = subject
      self.effectID = effectID
      self.replyToGUID = replyToGUID
      self.partIndex = partIndex
      self.scanForLinks = scanForLinks
      self.tempGUID = tempGUID
    }
  }

  /// What a sticker send is asked for: the file, the message part it is placed on, and how.
  package struct SendStickerRequest: Sendable {
    package var chatGUID: String
    package var filePath: String
    /// The message the sticker is placed on.
    package var targetGUID: String
    package var partIndex: Int
    /// Where on the bubble, as the client's sticker picker reports it; centered unless said.
    package var placement: StickerPlacement
    /// Sent as a tapback (type 2007) instead of a placed sticker, which snaps it to the
    /// tapback spot and replaces this account's previous one.
    package var asTapback: Bool
    /// Takes a tapback sticker back (3007).
    package var isRemoval: Bool
    /// As on `SendTextRequest`.
    package var tempGUID: String?

    package init(
      chatGUID: String,
      filePath: String,
      targetGUID: String,
      partIndex: Int = 0,
      placement: StickerPlacement = .centered,
      asTapback: Bool = false,
      isRemoval: Bool = false,
      tempGUID: String? = nil
    ) {
      self.chatGUID = chatGUID
      self.filePath = filePath
      self.targetGUID = targetGUID
      self.partIndex = partIndex
      self.placement = placement
      self.asTapback = asTapback
      self.isRemoval = isRemoval
      self.tempGUID = tempGUID
    }
  }

  /// Sends a text message through whichever backend is available.
  ///
  /// The Private API is preferred when connected because it supports subjects, effects and
  /// replies; AppleScript supports none of those. When a request asks for a feature the
  /// chosen backend cannot deliver, that is reported rather than silently dropped: a reply
  /// that arrives as an ordinary message looks like the server ignored the user.
  package func sendText(_ request: SendTextRequest) async throws -> SendOutcome {
    let backend = try await prepare(request)
    let started = sentMessages.logSending(
      "text", backend: backend, chat: request.chatGUID,
      extra: [
        "forced": .stringConvertible(request.forcedBackend != nil),
        "chars": .stringConvertible(request.text.count),
        "subject": .stringConvertible(request.subject != nil),
        "effect": .string(request.effectID ?? "-"),
        "reply": .string(request.replyToGUID ?? "-"),
        "scheduled": .stringConvertible(request.scheduledFor != nil),
        "ddScan": .stringConvertible(request.scanForLinks),
      ])
    switch backend {
    case .privateAPI: return try await sendThroughHelper(request, since: started)
    case .appleScript: return try await sendThroughAppleScript(request, since: started)
    }
  }

  /// The backend a client forced, and otherwise the Private API whenever the Messages helper
  /// is connected. A forced Private API is kept with no helper, so the send is refused rather
  /// than made through AppleScript the client asked not to use.
  private func backend(forcing forced: SendBackend?) async -> SendBackend {
    if let forced { return forced }
    return await availableBackend()
  }

  /// Refuses what no backend may send, and picks the backend.
  private func prepare(_ request: SendTextRequest) async throws -> SendBackend {
    // First, so every caller is refused for an empty send before anything else is judged:
    // the HTTP route has always answered this ahead of formatting or the backend.
    try request.requireContent()
    let backend = await backend(forcing: request.forcedBackend)
    try Self.checkFormatting(
      request.formatting, text: request.text, majorVersion: osMajorVersion,
      reported: request.formatting.isEmpty ? nil : await door.reported(.textFormatting))
    if let scheduledFor = request.scheduledFor {
      try await subscription.require(.sendLater)
      try await requireSendLaterSupported()
      try SendLaterInterface.checkScheduledDate(scheduledFor)
    }
    return backend
  }

  private func sendThroughHelper(
    _ request: SendTextRequest, since started: ContinuousClock.Instant
  ) async throws -> SendOutcome {
    try requireHelper(for: "sending a message")
    let sent = try await withMessages(for: "sending a message") { privateAPI in
      try await privateAPI.sendMessage(
        SendMessageRequest(
          chat: ChatIdentifier(request.chatGUID),
          text: request.text,
          subject: request.subject,
          effectId: request.effectID,
          replyTo: request.replyToGUID.map { MessageGUID($0) },
          replyPartIndex: request.partIndex,
          scanForLinks: request.scanForLinks,
          formatting: request.formatting,
          scheduledFor: request.scheduledFor
        )
      )
    }
    return await sentMessages.finished(
      SendOutcome(
        backend: .privateAPI,
        messageGUID: sent.guid.rawValue,
        message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue)
      ), since: started, tempGUID: request.tempGUID)
  }

  private func sendThroughAppleScript(
    _ request: SendTextRequest, since started: ContinuousClock.Instant
  ) async throws -> SendOutcome {
    try refuseWhatAppleScriptCannotSend(request)
    // Stamped BEFORE the send. Messages back-dates rows by a second or so, and a window
    // that opens after the script returns misses them.
    let sentAt = SentMessages.hydrationWindowStart()
    let resolved = try await throughMessages {
      try await appleScript.send(chatGUID: request.chatGUID, text: request.text)
    }
    return await sentMessages.finished(
      SendOutcome(
        backend: .appleScript,
        chatGUID: resolved,
        message: try await sentMessages.awaitSentMessage(
          inChat: Self.hydrationScope(resolved), text: request.text, sentAfter: sentAt
        )
      ), since: started, tempGUID: request.tempGUID)
  }

  /// Stated rather than dropped. A client that asked for a reply and got a plain message
  /// would look like the server ignored it.
  private func refuseWhatAppleScriptCannotSend(_ request: SendTextRequest) throws {
    // Which feature, for the log: the 400 the client gets names them all.
    var needs: [String] = []
    if request.subject != nil { needs.append("subject") }
    if request.effectID != nil { needs.append("effect") }
    if request.replyToGUID != nil { needs.append("reply") }
    if !request.formatting.isEmpty { needs.append("formatting") }
    if request.scheduledFor != nil { needs.append("scheduled") }
    if request.scanForLinks { needs.append("ddScan") }
    guard !needs.isEmpty else { return }
    logger.debug(
      "Refused a send AppleScript cannot make",
      metadata: ["needs": .string(needs.joined(separator: ","))])
    throw InterfaceError.invalidRequest(
      "subjects, effects, replies, text formatting, Send Later and link scanning "
        + "(`ddScan`) need the Private API; this server is sending through AppleScript"
    )
  }

  /// Sends one file.
  ///
  /// The reply, effect and subject fields are the reference's `sendAttachmentSync`
  /// parameters (`subject`, `effectId`, `selectedMessageGuid`, `partIndex`), and its
  /// validator forces the Private API whenever one is present. The helper's single-file
  /// action carries none of them, so a send that names one goes through the multipart
  /// action as a one-part message instead: same file, same row, with the association
  /// the client asked for. A voice memo cannot travel that way (`isAudioMessage` is its own
  /// composition), so an audio message keeps the plain path and the fields are refused
  /// rather than silently dropped.
  ///
  /// The backend is the one the request forces, and otherwise the Private API whenever the
  /// helper is connected. A forced Private API with no helper is refused, never sent through
  /// AppleScript instead.
  package func sendAttachment(_ request: SendAttachmentRequest) async throws
    -> SendOutcome
  {
    let backend = await backend(forcing: request.forcedBackend)
    let chatGUID = request.chatGUID
    let filePath = request.filePath
    guard FileManager.default.fileExists(atPath: filePath) else {
      throw InterfaceError.invalidRequest(
        "the file named by this request is not available; upload it again with "
          + "/api/v1/attachment/upload")
    }

    if request.needsMultipart {
      guard !request.isAudioMessage else {
        throw InterfaceError.invalidRequest(
          "a voice memo cannot carry a subject, an effect or a reply"
        )
      }
      return try await sendMultipart(request.asMultipart)
    }

    // Size and extension, never the name: a file name is whatever the person called it.
    let size = (try? FileManager.default.attributesOfItem(atPath: filePath)[.size] as? Int) ?? 0
    let started = sentMessages.logSending(
      "attachment", backend: backend, chat: chatGUID,
      extra: [
        "bytes": .stringConvertible(size),
        "ext": .string((filePath as NSString).pathExtension.lowercased()),
        "audio": .stringConvertible(request.isAudioMessage),
        "forced": .stringConvertible(request.forcedBackend != nil),
      ])

    switch backend {
    case .privateAPI:
      try requireHelper(for: "sending an attachment")
      // Messages cannot read outside its container; see AttachmentStaging. Staged before
      // `withMessages`, because a copy that fails is this server's, not Messages'.
      let staged = try staging.stage(filePath)
      let sent = try await withMessages(for: "sending an attachment") { privateAPI in
        // Qualified: the nested `SendAttachmentRequest` above shadows the contract's
        // inside this type, and they are different shapes: one is what a caller asks
        // for, the other is what goes to the helper.
        try await privateAPI.sendAttachment(
          BBPrivateAPIContract.SendAttachmentRequest(
            chat: ChatIdentifier(chatGUID),
            filePath: staged,
            isAudioMessage: request.isAudioMessage
          )
        )
      }
      return await sentMessages.finished(
        SendOutcome(
          backend: backend,
          messageGUID: sent.guid.rawValue,
          message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue)
        ), since: started, tempGUID: request.tempGUID)

    case .appleScript:
      // The attachment row's `text` is the transfer's filename placeholder, not anything
      // the caller supplied, so there is no text to match on. The reference has the same
      // problem and solves it the same way: its awaiter is registered with the attachment
      // NAME as the text, so the window plus "from me, newest, in this chat" is what
      // identifies it.
      // Staged here too: the sandbox that stops the helper reading outside Messages'
      // container stops Messages itself, however the file is handed to it.
      let staged = try staging.stage(filePath)
      let sentAt = SentMessages.hydrationWindowStart()
      let resolved = try await throughMessages {
        try await appleScript.send(chatGUID: chatGUID, attachmentPath: staged)
      }
      return await sentMessages.finished(
        SendOutcome(
          backend: backend,
          chatGUID: resolved,
          message: try await sentMessages.awaitNewestSentMessage(
            inChat: Self.hydrationScope(resolved), sentAfter: sentAt)
        ), since: started, tempGUID: request.tempGUID)
    }
  }

  /// Sends a message assembled from ordered parts: text, attachments and mentions
  /// interleaved.
  ///
  /// Private-API only, and deliberately not falling back: AppleScript can send text and it
  /// can send a file, but it cannot produce ONE message containing both in a chosen order.
  /// Falling back would silently turn a single rich message into several plain ones, which
  /// is a worse outcome than a clear refusal.
  package func sendMultipart(_ request: SendMultipartRequest) async throws
    -> SendOutcome
  {
    try requireHelper(for: "multipart messages")
    let parts = request.parts
    guard !parts.isEmpty else {
      throw InterfaceError.invalidRequest("at least one part is required")
    }
    let formattingReported = await door.reported(.textFormatting)
    for part in parts {
      try Self.checkFormatting(
        part.formatting, text: part.text ?? "", majorVersion: osMajorVersion,
        reported: formattingReported)
    }
    for part in parts {
      guard let path = part.attachmentPath else { continue }
      guard FileManager.default.fileExists(atPath: path) else {
        throw InterfaceError.invalidRequest(
          "the file named by this request is not available; upload it again with "
            + "/api/v1/attachment/upload")
      }
    }

    let started = sentMessages.logSending(
      "multipart", backend: .privateAPI, chat: request.chatGUID,
      extra: [
        "parts": .stringConvertible(parts.count),
        "files": .stringConvertible(parts.filter { $0.attachmentPath != nil }.count),
        "subject": .stringConvertible(request.subject != nil),
        "effect": .string(request.effectID ?? "-"),
        "reply": .string(request.replyToGUID ?? "-"),
      ])
    // Staged first, for the reason `sendAttachment` gives.
    let stagedParts = try staging.stage(parts: parts)
    let sent = try await withMessages(for: "multipart messages") { api in
      // Qualified for the same reason as `sendAttachment` above.
      try await api.sendMultipart(
        BBPrivateAPIContract.SendMultipartRequest(
          chat: ChatIdentifier(request.chatGUID),
          parts: stagedParts,
          subject: request.subject,
          effectId: request.effectID,
          replyTo: request.replyToGUID.map { MessageGUID($0) },
          replyPartIndex: request.partIndex,
          scanForLinks: request.scanForLinks
        )
      )
    }
    return await sentMessages.finished(
      SendOutcome(
        backend: .privateAPI,
        messageGUID: sent.guid.rawValue,
        message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue)
      ), since: started, tempGUID: request.tempGUID)
  }

  // MARK: - Private-API-only operations
  //
  // Each of these throws `unavailableWithoutPrivateAPI` rather than a generic failure, so a
  // client can tell "this needs a feature you do not have" from "this went wrong".

  /// Sends a tapback and answers with the tapback's OWN message.
  ///
  /// A reaction is an ordinary message carrying an association, so it gets a row of its own
  /// and the route returns that row: not the message being reacted to. Same hydration as a
  /// send, because it IS a send.
  package func react(
    chatGUID: String,
    targetGUID: String,
    reaction: String,
    partIndex: Int = 0,
    emoji: String? = nil
  ) async throws -> SendOutcome {
    try requireHelper(for: "reactions")
    guard let type = ReactionType(rawValue: reaction) else {
      throw InterfaceError.invalidRequest("unknown reaction type: \(reaction)")
    }
    // `emoji` / `-emoji` carry the emoji in its own field; without one there is nothing
    // to send. A named tapback ignores the field rather than refusing it.
    if type.isEmoji {
      try Self.checkEmojiReactionSupported(
        majorVersion: osMajorVersion, reported: await door.reported(.emojiReactions))
      if (emoji ?? "").isEmpty {
        throw InterfaceError.invalidRequest("an `emoji` is required for the emoji reaction")
      }
    }
    // The reference reads the target first and refuses a reaction to a message it does not
    // have, before reaching Messages at all, so a bad `selectedMessageGuid` is a 400 rather
    // than whatever IMCore says about it.
    try await reader.requireMessage(targetGUID)
    logger.messageMutation(
      "Reacting to a message", guid: targetGUID, chat: chatGUID,
      extra: ["reaction": .string(reaction), "partIndex": .stringConvertible(partIndex)])

    let sent = try await withMessages(for: "reactions") { api in
      try await api.react(
        ReactionRequest(
          chat: ChatIdentifier(chatGUID),
          target: MessageGUID(targetGUID),
          reaction: type,
          partIndex: partIndex,
          emoji: type.isEmoji ? emoji : nil
        )
      )
    }
    return SendOutcome(
      backend: .privateAPI,
      messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue)
    )
  }

  /// Places a sticker on a message part and answers with the sticker's OWN message.
  ///
  /// The reaction route's shape with an attachment's input: a sticker is an association
  /// (`associatedMessageType` 1000, the value the serializer already spells `"sticker"`)
  /// whose payload is a file transfer, so it needs the target message a tapback needs and
  /// the staged file an attachment needs. Same hydration as a send, because it IS a send:
  /// the row appears in chat.db with `associated_message_guid = p:<part>/<target>` and an
  /// attachment row flagged `is_sticker`.
  ///
  /// Private API only: AppleScript has no notion of an association at all.
  package func sendSticker(_ request: SendStickerRequest) async throws -> SendOutcome {
    try await subscription.require(.stickers)
    let chatGUID = request.chatGUID
    let filePath = request.filePath
    let targetGUID = request.targetGUID
    let partIndex = request.partIndex
    let asTapback = request.asTapback
    try requireHelper(for: "stickers")
    guard FileManager.default.fileExists(atPath: filePath) else {
      throw InterfaceError.invalidRequest(
        "the file named by this request is not available; upload it again with "
          + "/api/v1/attachment/upload")
    }
    // As `react`: a target this server does not have is a 400, before Messages is asked.
    try await reader.requireMessage(targetGUID)
    logger.messageMutation(
      "Sending a sticker", guid: targetGUID, chat: chatGUID,
      extra: ["partIndex": .stringConvertible(partIndex), "tapback": .stringConvertible(asTapback)])

    // Messages cannot read outside its container; see AttachmentStaging. Staged before
    // `withMessages`, because a copy that fails is this server's, not Messages'.
    let staged = try staging.stage(filePath)
    let sent = try await withMessages(for: "stickers") { api in
      try await api.sendSticker(
        // Qualified: the nested request shadows the contract's inside this type.
        BBPrivateAPIContract.SendStickerRequest(
          chat: ChatIdentifier(chatGUID),
          filePath: staged,
          target: MessageGUID(targetGUID),
          partIndex: partIndex,
          placement: request.placement,
          asTapback: asTapback,
          isRemoval: request.isRemoval
        )
      )
    }
    let outcome = SendOutcome(
      backend: .privateAPI,
      messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue)
    )
    // The sticker is a row of its own, so a client that drew a placeholder for it needs
    // the match the other sends publish. Nothing is published without a `tempGuid`.
    await sentMessages.announceMatch(outcome, tempGUID: request.tempGUID)
    return outcome
  }

  /// The chat GUID an AppleScript send's row is looked for under.
  ///
  /// The spelling AppleScript accepted, when that spelling REQUIRED its service: an SMS send
  /// was checked to be on SMS, so its row is in the SMS conversation and nowhere else. Every
  /// other send is looked for across the whole conversation (`any;`, which names every
  /// spelling), because an iMessage send is one Messages may deliver by its own fallback,
  /// and on a macOS before 26 that row can land in the address's SMS chat rather than the
  /// one the request named. Scoping it to the iMessage row would miss it and wait out the
  /// whole hydration window for a send that worked.
  static func hydrationScope(_ resolved: String) -> String {
    guard let guid = ChatGUID(resolved), guid.requiredService == nil else { return resolved }
    return guid.with(servicePrefix: ChatGUID.anyServicePrefix).description
  }

  /// Send Later's gate, for a text send that names a delivery time: the check
  /// `SendLaterInterface.requireSendLaterSupported` makes, against this sender's helper.
  private func requireSendLaterSupported() async throws {
    try SendLaterInterface.checkSendLaterSupported(
      majorVersion: osMajorVersion, schemaRecordsSchedules: reader.recordsSchedules,
      reported: await door.reported(.sendLater))
  }

  /// Emoji reactions arrived with macOS 15 / iOS 18 and are refused below it, before the
  /// helper is asked: Sonoma has neither `IMEmojiTapback` nor `IMTapbackSender`, and the
  /// fallback send path there cannot carry an emoji. Same shape as the text-formatting gate.
  static func checkEmojiReactionSupported(majorVersion: Int, reported: Bool? = nil) throws {
    guard
      PrivateAPICapability.emojiReactions.isAvailable(
        onMajorVersion: majorVersion, reported: reported)
    else {
      throw InterfaceError.invalidRequest(
        "Emoji reactions are only supported on macOS Sequoia (15) and newer"
      )
    }
  }

  /// The reference's two gates on `textFormatting`, then its range rules.
  ///
  /// macOS 15 is where the attributes appeared; the reference refuses below it with this
  /// sentence, and so does this. Ranges are checked against the UTF-16 length, because
  /// that is the unit the attributes are applied in.
  static func checkFormatting(
    _ ranges: [FormattedRange], text: String, majorVersion: Int, reported: Bool? = nil
  ) throws {
    guard !ranges.isEmpty else { return }
    let capability = PrivateAPICapability.textFormatting
    if !capability.isAvailable(onMajorVersion: majorVersion, reported: reported) {
      throw InterfaceError.invalidRequest(
        "Text formatting is only supported on macOS Sequoia (15) and newer"
      )
    }
    do {
      try FormattedRange.validate(ranges, utf16Length: text.utf16.count)
    } catch let error as TextFormattingError {
      throw InterfaceError.invalidRequest(error.description)
    }
  }
}
