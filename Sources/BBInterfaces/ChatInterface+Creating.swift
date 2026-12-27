//  ChatInterface+Creating
//  Making a chat that does not exist yet.
//
//  The one part of this interface with two entirely different implementations behind it: a
//  one-to-one chat goes through AppleScript, and a group chat needs either the Private API or
//  the user-installed Shortcut. See `create` for which is chosen and why.

import BBAppleScript
import BBCore
import BBIMessage
import BBIMessageModel
import BBMedia
import BBPrivateAPI
import BBPrivateAPIContract
import BBSerialization
import BBShortcuts
import Foundation
import Logging

extension ChatInterface {

  // MARK: - Creating a chat

  /// A chat that has just been created, with what the reference hands back alongside it.
  ///
  /// **`POST /chat/new` does not answer with a GUID.** The reference answers with the whole
  /// chat, participants and messages included, and the client's `tempGuid` on each message,
  /// so a client can match the message it rendered optimistically against the row Messages
  /// actually wrote. A bare `{"guid": "…"}` is twelve keys short of the contract, and
  /// nothing compares it: the recorded reference response is in
  /// `Fixtures/http/post_api_v1_chat_new-…json` and the replay harness deny-lists the route
  /// as a send.
  package struct CreatedChat: Sendable {
    package let projection: ChatProjection
    /// The message the create SENT, when the backend could name it.
    ///
    /// The Private API path can whenever it sent one: the helper names it. AppleScript
    /// matches the row back by text, the way every other AppleScript send does. The Shortcut path never
    /// can — the Shortcuts send action returns nothing at all — so a group created without
    /// the helper reports `messages: []`: the same shape with one fewer element, not a
    /// missing key.
    package let firstMessage: MessageReader.MessageProjection?

    package var guid: String { projection.row.guid }
  }

  /// What one backend managed to name. Always the chat; the message when it can.
  private struct CreateOutcome {
    let guid: String
    let message: MessageReader.MessageProjection?
  }

  /// Creates a chat and returns it, with its participants and its first message.
  ///
  /// THREE BACKENDS, AND THE ORDER IS NOT NEGOTIABLE
  /// ----------------------------------------------
  /// 1. **The Private API**, when connected. It creates either kind, needs no first
  ///    message, and returns the GUID directly.
  /// 2. **AppleScript**, for a ONE-TO-ONE chat only. It cannot create anything explicitly:
  ///    `make new chat` has been a stub since Big Sur, three releases below this package's
  ///    floor, so the chat comes into existence as a side effect of sending to the
  ///    participant. That is why a first message is required without the helper.
  /// 3. **The Shortcut**, for a GROUP, and only if the user has installed it. There is no
  ///    other route: `is.workflow.actions.sendmessage` is the only messaging action on the
  ///    system, and AppleScript has no group path on any supported macOS.
  ///
  /// **Do not add an AppleScript attempt before the Shortcut for groups.** It cannot
  /// succeed on macOS 14, 15 or 26, and the failed round trip would be paid on every group
  /// a user creates. See `MessagesScripts` for the measurements.
  package func create(
    addresses: [String],
    service: String = "iMessage",
    message: String? = nil
  ) async throws -> CreatedChat {
    guard !addresses.isEmpty else {
      throw InterfaceError.invalidRequest("at least one address is required")
    }

    // The Messages helper specifically: the FaceTime helper cannot create a chat.
    if await door.isConnected(to: HelperHost.messages) {
      logCreating(via: "private-api", participants: addresses.count, service: service)
      let created = try await withMessages(for: "creating a chat") { privateAPI in
        try await privateAPI.createChat(
          addresses: addresses, service: service, message: message
        )
      }
      return try await completed(try await resolveCreated(created), via: "private-api")
    }

    // Everything below creates the chat BY SENDING, so there has to be something to send.
    // Stated as a 400 with the reason rather than a generic failure: the caller can fix it,
    // and the Private API genuinely does not need it, so "a message is required" alone
    // would read as a contradiction of the documented contract.
    guard let message, !message.isEmpty else {
      throw InterfaceError.invalidRequest(
        "a message is required when creating a chat without the Private API, because the "
          + "chat is created by sending the first message"
      )
    }

    let resolved = MessagingService(rawValue: service) ?? .iMessage
    if addresses.count == 1 {
      logCreating(via: "apple-script", participants: 1, service: service)
      return try await completed(
        try await createDirectChat(
          address: addresses[0], service: resolved, message: message
        ), via: "apple-script")
    }
    logCreating(via: "shortcut", participants: addresses.count, service: service)
    return try await completed(
      try await createGroupChat(
        addresses: addresses, service: resolved, message: message
      ), via: "shortcut")
  }

  /// Turns a backend's answer into the chat a client is handed.
  ///
  /// One place, after all three backends, so the response body cannot depend on which one
  /// ran. Participants are loaded because the reference serializes with
  /// `DEFAULT_CHAT_CONFIG` (`includeParticipants: true`) and its own create loads the chat
  /// `withParticipants: true`; a client reads `.participants.length` to decide whether it
  /// has a group.
  private func completed(_ outcome: CreateOutcome, via backend: String) async throws
    -> CreatedChat
  {
    guard let row = try await chatReads.chat(guid: outcome.guid) else {
      // The send succeeded and the row is not readable. Reported rather than papered over:
      // there is no chat to serialize, and answering 200 with a body built from a GUID we
      // guessed would hand a client an object describing a chat that is not there.
      throw InterfaceError.messagesUnconfirmed(
        "The chat was created, but it could not be found in the message database. It may "
          + "still appear in Messages."
      )
    }
    logCreated(row.guid, via: backend)
    return CreatedChat(
      projection: ChatProjection(
        row: row,
        participants: try await chatReads.participants(chatGUID: row.guid),
        lastMessage: nil,
        // The `with=lastMessage` pair, which this route is not: `messages` here carries the
        // message that was just sent, and `lastMessage` is not a key `chat/new` emits.
        wantsLastMessage: false
      ),
      firstMessage: outcome.message
    )
  }

  /// Waits for the rows behind a Private API create: the chat, and the message it sent.
  ///
  /// The helper names both (`NewChat`), so each is looked up by its own GUID. The wait is
  /// for BOTH, because the response carries the message as `messages[0]` and a client
  /// matches its optimistic copy against it by `tempGuid`; but the chat is the answer, so a
  /// message that never lands is one fewer array element rather than a failed create.
  ///
  /// Thirty seconds, which is the reference's `maxWaitMs` for its equivalent wait.
  private func resolveCreated(_ created: NewChat) async throws -> CreateOutcome {
    let chatGUID = created.chat.rawValue
    let messageGUID = created.firstMessage?.rawValue
    // Throws on cancellation, for the reason `resolveChat` gives.
    let settled = try await poll(.every(.milliseconds(500)), within: .seconds(30)) {
      _ -> String? in
      guard let chat = try await chatReads.chat(guid: chatGUID) else { return nil }
      if let messageGUID, try await messageReads.message(guid: messageGUID) == nil { return nil }
      return chat.guid
    }
    // The message is allowed to be late; the chat is not. One more look at the chat alone
    // before reporting it missing.
    let found: String?
    if let settled {
      found = settled
    } else {
      found = try await chatReads.chat(guid: chatGUID)?.guid
    }
    guard let guid = found else {
      throw InterfaceError.messagesUnconfirmed(
        "Messages accepted the new chat, but it did not appear in the message database "
          + "within 30 seconds."
      )
    }
    guard let messageGUID else { return CreateOutcome(guid: guid, message: nil) }
    return CreateOutcome(guid: guid, message: try await sentMessage(guid: messageGUID))
  }

  /// The sent message as the nested `messages[0]`.
  ///
  /// Its handle and nothing else, matching what the reference's `ChatSerializer` asks for:
  /// it overrides `includeChats: false` on the message config and leaves the rest at
  /// `DEFAULT_MESSAGE_CONFIG`, so the blob columns are NOT parsed here. Measured against the
  /// recorded fixture, whose nested message carries `attributedBody: null` and
  /// `messageSummaryInfo: null` where the same message on `POST /message/text` has both
  /// decoded. Nil rather than throwing: the chat is the answer, and a message we could not
  /// read back is one fewer array element, not a failed create.
  private func sentMessage(guid: String) async throws -> MessageReader.MessageProjection? {
    guard let row = try await messageReads.message(guid: guid) else { return nil }
    var context = MessageSerializer.Context()
    if let handleID = row.handleID {
      context.handle = try await handleReads.handle(rowID: handleID)
    }
    return MessageReader.MessageProjection(row: row, relations: context)
  }

  /// Which of the three ways a chat can be created was taken. A count of participants
  /// rather than the addresses: the addresses are people.
  private func logCreating(via backend: String, participants: Int, service: String) {
    logger.debug(
      "Creating chat",
      metadata: [
        "backend": .string(backend),
        "participantCount": .stringConvertible(participants),
        "service": .string(service),
      ])
  }

  private func logCreated(_ guid: String, via backend: String) {
    logger.info(
      "Chat created",
      metadata: [
        "backend": .string(backend),
        "chat": .string(Redaction.chatGUID(guid)),
      ])
  }

  /// A one-to-one chat, opened by sending to the participant.
  private func createDirectChat(
    address: String, service: MessagingService, message: String
  ) async throws -> CreateOutcome {
    // Stamped BEFORE the send, for the reason `MessageSender` gives at its own
    // AppleScript call site: Messages back-dates rows, and a window opening after the
    // script returns misses them.
    let sentAt = SentMessages.hydrationWindowStart()
    let formatted = try await throughMessages {
      try await appleScript.send(address: address, service: service, text: message)
    }
    // The send reports the address it used, not a GUID, so the chat is looked up the same
    // way the group path does it, and the GUID returned is the one the database holds. An
    // inferred `<service>;-;<address>` matches no row on macOS 26 and later, where every chat
    // GUID prefix is the literal `any`, so a client that stored it would address a chat the
    // database does not have.
    //
    // The wait is the group path's thirty seconds, which is also the reference's for this
    // wait. The route answers with the chat itself, so a row that has not landed when the
    // wait ends is a 500 rather than a slightly wrong GUID, and the wait has to cover a slow
    // Mac. On success it costs nothing: `resolveChat` returns as soon as the row appears.
    //
    // The inferred spelling stays as the fallback because the two lookups miss in different
    // ways. `resolveChat` matches on the participant set and `chatReads.chat(guid:)` matches
    // by `ChatGUID.matchPlan()`, so the inferred spelling finds a row the participant query
    // did not, and a database that has not caught up answers what the reference does.
    let guid =
      try await resolveChat(addresses: [formatted], service: service, waitFor: .seconds(30))
      ?? "\(service.rawValue);-;\(formatted)"

    // The message the create sent, matched back by text the way every other AppleScript
    // send does. The reference attaches it too: its Big Sur+ path goes through
    // its `sendMessageSync` and then sets `chat.messages = [sentMessage]`.
    return CreateOutcome(
      guid: guid,
      message: try await sentMessages.awaitSentMessage(
        inChat: guid, text: message, sentAfter: sentAt)
    )
  }

  /// A group chat, through the user-installed Shortcut.
  ///
  /// **An SMS or RCS group is refused here.** The Shortcut's send action takes recipients
  /// and text and nothing else, so Messages picks the service, and a requested SMS or RCS
  /// service is an instruction (`MessagingService.allowsFallback`): sending it as iMessage
  /// is the one answer it must not get. Refused before the install check, because
  /// installing the Shortcut would not make it possible.
  private func createGroupChat(
    addresses: [String], service: MessagingService, message: String
  ) async throws -> CreateOutcome {
    guard service.allowsFallback else {
      throw InterfaceError.capabilityUnavailable(
        "Creating an \(service.rawValue) group chat needs the Private API. The group chat "
          + "Shortcut cannot choose a service, so Messages would pick one.",
        feature: "creating an \(service.rawValue) group chat"
      )
    }
    guard let shortcuts, await shortcuts.isInstalled() else {
      throw InterfaceError.capabilityUnavailable(
        "Creating a group chat needs either the Private API or the BlueBubbles group chat "
          + "Shortcut. Install the Shortcut from Settings › General › Features.",
        feature: "creating a group chat"
      )
    }
    let formatted = addresses.map { addressFormatter.iMessageFormat($0) }
    try await throughMessages {
      try await shortcuts.send(recipients: formatted, message: message)
    }

    guard let guid = try await resolveChat(addresses: formatted, waitFor: .seconds(30)) else {
      // The send succeeded and the chat is not in the database yet, or Messages routed it
      // somewhere the participant set does not describe. Reported honestly rather than
      // returning a GUID we guessed: a client that stores a wrong one sends every later
      // message into the void.
      throw InterfaceError.messagesUnconfirmed(
        "The group chat Shortcut ran, but the new chat could not be found in the message "
          + "database. It may still appear in Messages."
      )
    }
    // No message. The Shortcuts send action returns nothing at all — which is why the chat
    // itself has to be found by its participants above — so there is nothing to match a row
    // back to. The reference has no Shortcut path to be out of step with: it cannot create a
    // group without the helper at all.
    return CreateOutcome(guid: guid, message: nil)
  }

  /// Finds the chat whose participants are exactly `addresses`, waiting for it to appear.
  ///
  /// POLLING IS NOT OPTIONAL HERE. The Shortcuts send action returns nothing at all (no
  /// GUID, no identifier, no output of any kind) so the only way to name the chat that was
  /// just created is to find it by its participants. `chat.db` is written by Messages after
  /// the send returns, so the row is reliably absent for the first moment.
  ///
  /// - Parameter waitFor: How long to keep looking. Thirty seconds on both paths: the direct
  ///   path answers with the chat rather than with an inferred GUID (see
  ///   `createDirectChat`), so a late row has no fallback and a shorter wait answers
  ///   nothing. Nothing is paid on success: this returns as soon as the row appears.
  ///
  /// - Parameter service: the service the create asked for, when it is a one-to-one chat.
  ///   See `chosenChat(_:for:)`.
  private func resolveChat(
    addresses: [String], service: MessagingService? = nil, waitFor timeout: Duration
  ) async throws -> String? {
    let normalize: @Sendable (String) -> String = { [addressFormatter] in
      addressFormatter.iMessageFormat($0)
    }
    // A canceled request STOPS: `poll`'s wait throws on cancellation. Swallowing it would
    // spin the participant query as fast as it could until the deadline.
    return try await poll(.every(.milliseconds(500)), within: timeout) { _ in
      let rows = try await chatReads.chats(matchingParticipants: addresses, normalize: normalize)
      return Self.chosenChat(rows.map { ($0.guid, $0.serviceName) }, for: service)
    }
  }

  /// Which of the chats with the right participants a create for `service` produced.
  ///
  /// Before macOS 26 one address can have an iMessage chat and an SMS chat, and both match
  /// the participant set, so the first row is not the answer: an SMS create on an address
  /// with an iMessage history would report the iMessage chat, and the client would send the
  /// next message there. The row on the requested service wins. An SMS or RCS create takes
  /// no other row except an `any;` one, which is a database that keeps one row per address
  /// whatever the service; until its own row appears the poll keeps looking, and past the
  /// deadline the caller's inferred GUID names the service it asked for. An iMessage create
  /// takes the first row, as Messages falls back from iMessage on its own.
  static func chosenChat(
    _ rows: [(guid: String, serviceName: String?)], for service: MessagingService?
  ) -> String? {
    guard let service else { return rows.first?.guid }
    if let exact = rows.first(where: {
      $0.serviceName?.caseInsensitiveCompare(service.rawValue) == .orderedSame
    }) {
      return exact.guid
    }
    guard !service.allowsFallback else { return rows.first?.guid }
    return rows.first { ChatGUID($0.guid)?.hasAnyServicePrefix == true }?.guid
  }

  /// One chat's row, or a refusal naming the GUID.
  ///
  /// Distinct from `find(guid:query:)`, which builds a projection with its relations. The
  /// group-icon and background routes want the row itself and nothing loaded alongside it.
  package func row(guid: String) async throws -> ChatRow {
    guard let chat = try await chatReads.chat(guid: guid) else {
      throw InterfaceError.notFound(ReferenceMessages.chatNotFound)
    }
    return chat
  }

  /// The group photo on disk, for a chat that has one.
  ///
  /// No helper needed, which is why the route is scoped to `attachments:read` rather than
  /// requiring the Private API. Two distinct refusals: the chat does not exist, or it exists
  /// and has no photo this server can serve.
  ///
  /// **Apple stores the icon as an ORDINARY ATTACHMENT, and the chat row points at it.**
  /// `chat.properties` is a binary plist carrying `groupPhotoGuid`, which names a row in
  /// `attachment` whose `filename` is the file — in the usual sharded tree, under a
  /// `transfer_name` of `GroupPhotoImage`. That is what the reference reads, and it is the
  /// only mechanism observed to work.
  ///
  /// Not a probe of `~/Library/Messages/Attachments/GroupPhotoImage/<group_id>` for a file
  /// named after the chat's `group_id`. **That directory does not exist**, and a lookup there
  /// returns nothing for every chat on a macOS 26 host — measured against a real `chat.db`
  /// with 314 group chats, six of which do have a photo. It is a guess at a layout Messages
  /// has never used, and it fails silently as a 404, which is indistinguishable from "this
  /// group has no icon".
  package func groupIconPath(guid: String) async throws -> String {
    let chat = try await row(guid: guid)
    guard let photoGUID = Self.groupPhotoGUID(in: chat.properties),
      let attachment = try await attachmentReads.attachment(guid: photoGUID),
      let stored = attachment.filename
    else {
      throw InterfaceError.notFound(ReferenceMessages.chatIconNotFound)
    }

    // `~` in the column, as with every other attachment path; see `AttachmentInterface`.
    let path = (stored as NSString).expandingTildeInPath
    guard FileManager.default.fileExists(atPath: path) else {
      // Named in the database and absent from disk. Deliberately NOT the purged-attachment
      // path: that one offers a Private API download, and this route is reachable without a
      // helper by design, so offering it here would be a promise the route cannot keep.
      throw InterfaceError.notFound(ReferenceMessages.chatIconNotFound)
    }
    return path
  }

  /// `groupPhotoGuid` out of the chat's property-list blob.
  ///
  /// LAST non-empty entry wins, which is the reference's own loop: it iterates
  /// `chat.properties` and overwrites, so a later dictionary supersedes an earlier one
  /// rather than the first match sticking. Our decoder yields one dictionary today; matching
  /// the rule costs nothing and means a multi-entry blob is read the same way on both
  /// servers.
  static func groupPhotoGUID(in properties: Data?) -> String? {
    guard let entries = PropertyListWire.decode(properties)?.arrayValue else { return nil }
    var found: String?
    for entry in entries {
      guard case .object(let fields) = entry else { continue }
      if let value = fields["groupPhotoGuid"]?.stringValue, !value.isEmpty { found = value }
    }
    return found
  }
}
