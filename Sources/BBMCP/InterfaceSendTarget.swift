//  InterfaceSendTarget
//  The sending tools' target, over the send interface every other caller uses.
//
//  A send here is one call to `MessageSender`, `MessageEditor` or `PollInterface`. All reach
//  Messages through the interface's own door, so a refusal from Messages is the same
//  failure it is on a REST route, and this module names neither the helper nor AppleScript.
//
//  **The requested identifier is what is sent to, untouched.** A `chat_id` whose prefix names
//  SMS or RCS is an instruction about the service, and the interface honors it; rewriting
//  the identifier to the row's own spelling before the send would discard it. The row is
//  looked up only to answer "does this chat exist" and "is this the chat the allowlist
//  names", and both lookups are the interface's, by the chat match plan.
//
//  A text send asks for no link scan unless the call did, so a URL in an assistant's text goes
//  out as text and Messages fetches no preview for it. A scheduled one is sent by the scheduler from its
//  stored payload, which asks for none either.
//
//  **A schedule is offered to Send Later first**, which decides for itself whether it can take
//  the message (`SendLaterInterface.offer`). Otherwise it is `ScheduleInterface.create`, the
//  door the v1 route and the app's Scheduled Messages page use, so an assistant's message is the
//  same row they list, announce and delete. The row records the token's id
//  (`ScheduledMessage.mcpClientID`), which is how the scheduler knows to ask again, when it
//  is due, whether that token may still send.

import BBCore
import BBIMessageModel
import BBInterfaces
import Foundation

extension InterfaceDataSource: MCPSendTarget {

  package func chat(_ chatID: String) async throws -> MCPChatReference {
    let interfaces = try await required()
    guard
      let projection = try await interfaces.chat.find(
        guid: chatID, query: ChatInterface.Query(withParticipants: true))
    else { throw MCPDataError.unknownChat }
    let addresses = projection.participants.map(\.id)
    let names = try await names(for: addresses)
    return MCPChatReference(
      row: projection.row.rowID,
      name: Self.chatName(
        displayName: projection.row.displayName,
        participants: addresses.map { names[$0] ?? $0 }),
      isGroup: projection.row.isGroup, participants: addresses)
  }

  package func message(
    _ messageID: String, in chat: MCPChatReference
  ) async throws -> MCPTargetMessage? {
    let interfaces = try await required()
    guard
      let message = try await interfaces.message.find(
        guid: messageID, query: MessageReader.Query(withChats: true, withHandle: false)),
      message.relations.chats.contains(where: { $0.rowID == chat.row })
    else { return nil }
    let row = message.row
    return MCPTargetMessage(
      isFromMe: row.isFromMe, isUnsent: Self.isUnsent(row, text: row.universalText()),
      sentAt: row.date?.date)
  }

  package func privateAPIConnected() async -> Bool {
    await status().privateAPIConnected
  }

  package func pollsAvailable() async -> Bool {
    guard let interfaces = await interfacesNow() else { return false }
    return await interfaces.polls.areSupported()
  }

  package func sendText(
    _ message: MCPOutgoingText, toChat chatID: String
  ) async throws -> MCPSentMessage {
    let interfaces = try await required()
    let outcome = try await interfaces.sender.sendText(
      MessageSender.SendTextRequest(
        chatGUID: chatID, text: message.text, effectID: message.effect?.styleID,
        replyToGUID: message.replyTo, scanForLinks: message.showsLinkPreview,
        formatting: try PhraseFormatting.ranges(for: message.formatting, in: message.text)))
    return Self.sent(outcome)
  }

  package func outgoingFolder() async -> String? { outgoing?.displayPath }

  package func outgoingFile(named name: String) async throws -> OutgoingFiles.File {
    guard let outgoing else { throw OutgoingFiles.Refusal.missing }
    return try outgoing.file(named: name)
  }

  package func sendFile(named name: String, toChat chatID: String) async throws -> MCPSentMessage {
    guard let outgoing else { throw OutgoingFiles.Refusal.missing }
    let interfaces = try await required()
    let outcome = try await outgoing.withCopy(of: name) { path in
      try await interfaces.sender.sendAttachment(
        MessageSender.SendAttachmentRequest(chatGUID: chatID, filePath: path))
    }
    return Self.sent(outcome)
  }

  package func react(
    _ reaction: MCPReactionRequest, toMessage messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    let interfaces = try await required()
    let outcome = try await interfaces.sender.react(
      chatGUID: chatID, targetGUID: messageID, reaction: reaction.name, emoji: reaction.emoji)
    return Self.sent(outcome)
  }

  package func edit(
    _ messageID: String, to text: String, formatting: [PhraseFormatting]
  ) async throws -> MCPSentMessage {
    try Self.confirmed(
      try await required().editor.edit(
        guid: messageID, partIndex: 0, newText: text,
        formatting: try PhraseFormatting.ranges(for: formatting, in: text),
        // What a device too old to show an edit is sent as a new message.
        backwardCompatibilityText: "Edited to \u{201C}\(text)\u{201D}"))
  }

  package func unsend(_ messageID: String) async throws -> MCPSentMessage {
    try Self.confirmed(try await required().editor.unsend(guid: messageID, partIndex: 0))
  }

  package func createPoll(
    title: String, options: [String], inChat chatID: String
  ) async throws -> MCPSentMessage {
    Self.sent(
      try await required().polls.createPoll(
        PollInterface.CreateRequest(chatGUID: chatID, title: title, options: options)))
  }

  package func vote(
    for optionIDs: [String], inPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    Self.sent(
      try await required().polls.votePoll(
        PollInterface.VoteRequest(chatGUID: chatID, pollGUID: messageID, optionIDs: optionIDs)))
  }

  package func addOption(
    _ text: String, toPoll messageID: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    Self.sent(
      try await required().polls.addPollOption(
        PollInterface.AddOptionRequest(chatGUID: chatID, pollGUID: messageID, text: text)))
  }

  package func isScheduled(_ id: String, in chat: MCPChatReference) async throws -> Bool {
    let held = try await Int64(id) == nil ? heldBySendLater() ?? [] : heldByServer()
    return held.contains { $0.message.id == id && $0.row == chat.row }
  }

  package func cancelScheduled(
    _ id: String, inChat chatID: String
  ) async throws -> MCPSentMessage {
    // The server numbers its own, and Send Later's are known by their message's GUID.
    guard let row = Int64(id) else {
      try await required().sendLater.cancelScheduledMessage(chatGUID: chatID, messageGUID: id)
      return MCPSentMessage(id: id, sentAt: nil)
    }
    guard let scheduling else {
      throw MCPToolFailure("There is no scheduled message with that id.")
    }
    try await scheduling.delete(id: row)
    return MCPSentMessage(id: id, sentAt: nil)
  }

  package func schedule(
    _ text: String, toChat chatID: String, at date: Date,
    repeating repeats: ScheduleInterface.Repeats?, forClient clientID: String
  ) async throws -> MCPSentMessage {
    if repeats == nil, let interfaces = await interfacesNow(),
      let guid = try await interfaces.sendLater.offer(
        text, toChat: chatID,
        service: try await interfaces.chat.find(guid: chatID)?.row.serviceName, at: date,
        through: interfaces.sender)
    {
      return MCPSentMessage(
        id: guid, sentAt: nil, scheduledFor: date, scheduler: .sendLater, isNamedByMessages: true)
    }
    guard let scheduling else {
      throw MCPToolFailure("This server cannot schedule messages right now; nothing was queued.")
    }
    let record = try await scheduling.create(
      ScheduleInterface.NewMessage(
        // The method the app's sheet names too: the payload must name one, and the
        // scheduler sends through whichever backend the send path chooses.
        payload: ScheduleInterface.Payload(chatGUID: chatID, message: text, method: .appleScript),
        scheduledFor: date, schedule: repeats.map { ScheduleInterface.Recurrence($0) },
        mcpClientID: clientID))
    return MCPSentMessage(
      id: record.id.map { String($0) }, sentAt: nil, scheduledFor: record.scheduledFor,
      scheduler: .server, repeats: repeats)
  }

  package func startChat(_ chat: MCPNewChat) async throws -> MCPSentMessage {
    let interfaces = try await required()
    var service = chat.service
    if service == nil {
      service = try await interfaces.handle.service(reaching: chat.addresses).rawValue
    }
    let created = try await interfaces.chat.create(
      addresses: chat.addresses, service: service ?? MessagingService.iMessage.rawValue,
      message: chat.text)
    let first = created.firstMessage?.row
    let error = first?.error ?? 0
    return MCPSentMessage(
      id: first?.guid, sentAt: first?.date?.date, errorCode: error == 0 ? nil : error,
      chatID: created.guid)
  }

  package func change(_ change: MCPChatChange, inChat chatID: String) async throws {
    let chat = try await required().chat
    switch change {
    case .read(true): try await chat.markRead(guid: chatID)
    case .read(false): try await chat.markUnread(guid: chatID)
    case .pinned(let isPinned): try await chat.setPinned(guid: chatID, pinned: isPinned)
    case .muted(let until):
      _ = try await chat.setMute(guid: chatID, until: until, syncToPairedDevice: true)
    case .unmuted: _ = try await chat.unmute(guid: chatID, syncToPairedDevice: true)
    case .renamed(let name):
      _ = try await chat.update(guid: chatID, displayName: name)
      try await confirm(in: chatID) { $0.row.displayName == name }
    case .added(let address):
      try await chat.addParticipant(address, to: chatID)
      try await confirm(in: chatID) { Self.isIn($0, address) }
    case .removed(let address):
      try await chat.removeParticipant(address, from: chatID)
      try await confirm(in: chatID) { !Self.isIn($0, address) }
    }
  }

  /// Waits until the message database shows a change to a group. Messages accepts one it then
  /// does not make, such as adding somebody who cannot be reached, and says nothing.
  private func confirm(
    in chatID: String, _ isDone: @Sendable (ChatInterface.ChatProjection) -> Bool
  ) async throws {
    let chat = try await required().chat
    let settled = try await BBCore.poll(.every(.milliseconds(500)), within: .seconds(15)) {
      _ -> Bool? in
      let found = try await chat.find(
        guid: chatID, query: ChatInterface.Query(withParticipants: true))
      return found.map(isDone) == true ? true : nil
    }
    guard settled == true else {
      throw MCPToolFailure(
        "Messages did not confirm the change to the group within 15 seconds, so it may not have "
          + "happened. Look at the chat with list_chats before trying again.")
    }
  }

  private static func isIn(_ chat: ChatInterface.ChatProjection, _ address: String) -> Bool {
    chat.participants.contains { $0.id.lowercased() == address.lowercased() }
  }

  package func faceTimeLinksAvailable() async -> Bool {
    await faceTime?().canMakeLinks() ?? false
  }

  package func makeFaceTimeLink() async throws -> String {
    guard let faceTime else { throw MCPToolFailure("This server cannot make FaceTime links.") }
    return try await faceTime().mintLink().url
  }

  /// A change to a message, once Messages has recorded it. The interface answers without a
  /// row when it never did, which must not read as done.
  private static func confirmed(_ outcome: MessageSender.SendOutcome) throws -> MCPSentMessage {
    guard outcome.message != nil else {
      throw MCPToolFailure(
        "Messages did not confirm the change, so it probably did not happen. Read the message "
          + "again to check. Messages refuses this for an SMS message.")
    }
    return sent(outcome)
  }

  /// The send as Messages recorded it, its error code included: Messages writes the row of a
  /// message it could not deliver as it writes any other, and only the code says so.
  package static func sent(_ outcome: MessageSender.SendOutcome) -> MCPSentMessage {
    let error = outcome.message?.row.error ?? 0
    return MCPSentMessage(
      id: outcome.messageGUID ?? outcome.message?.row.guid,
      sentAt: outcome.message?.row.date?.date,
      errorCode: error == 0 ? nil : error,
      isNamedByMessages: outcome.messageGUID != nil && outcome.message != nil)
  }

  /// What a person would call a chat: its own name, else the people in it.
  static func chatName(displayName: String?, participants: [String]) -> String {
    if let displayName, !displayName.isEmpty { return displayName }
    guard !participants.isEmpty else { return "a chat" }
    let shown = participants.prefix(3).joined(separator: ", ")
    return participants.count > 3 ? "\(shown) and \(participants.count - 3) more" : shown
  }
}
