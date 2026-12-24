//  InterfaceDataSource
//  The read tools' data, taken from the interfaces every other caller uses.
//
//  Each method is an interface call and a projection of what came back; the read across every
//  chat makes a second, for the people in the chats on its page, batched. Nothing here names
//  a chat.db reader or writes a query: the interfaces already decide what "in this chat"
//  means (a requested chat identifier is resolved by `ChatGUID.matchPlan()` inside them, and
//  is never compared here), already read message text through `universalText()` rather than
//  the column macOS 26 leaves empty, and already widen a text search with the index when
//  there is one. A second read path beside them would have to relearn each of those, so this
//  module cannot import a reader (`mcp-reads-through-the-interfaces` in the package-graph
//  check) and `MCPLayeringPolicyTests` fails the build on SQL written here.
//
//  Attachments are asked for without metadata or conversion, so listing a page never probes
//  a file: what a message says of one (its GUID, type, name and size) is read off the row.
//  The picture itself is `AttachmentInterface.localImage(guid:maximumEdge:byteLimit:)`, the
//  one read that opens a file, and it never asks Messages to download one.
//
//  The same value is the sending tools' target (`MCPSendTarget`, in the file beside this
//  one), so a read and a send resolve a chat identifier through one set of interfaces.
//
//  A contact name beside an address is a courtesy, not the content: with the Contacts
//  integration off the address is returned alone, and that one refusal is the only failure
//  swallowed here. `find_contact`, whose content IS the contacts, reports it.
//
//  Contacts come from the server's one `ContactInterface`, not from the message interfaces:
//  they live in `app.db` and the address book, so `find_contact` answers on a server that
//  has no Full Disk Access, where every message tool says it cannot read the database.

import BBContacts
import BBCore
import BBIMessageModel
import BBInterfaces
import BBLicenseModel
import Foundation

package struct InterfaceDataSource: MCPDataSource {

  private let interfaces: @Sendable () async -> ServerInterfaces?
  private let contacts: ContactInterface
  private let serverStatus: @Sendable () async -> MCPServerStatus
  /// Where `schedule_message` queues a message. Nil for a source that schedules nothing.
  let scheduling: ScheduleInterface?
  /// Where `send_attachment` takes a file from. Nil for a source that sends none.
  let outgoing: OutgoingFiles?
  /// Makes a FaceTime link. Asked per call, because FaceTime's helper comes and goes. Nil for
  /// a source that makes none.
  let faceTime: (@Sendable () async -> FaceTimeInterface)?
  /// The chats this source shows. See `MCPDataSource.limited(to:)`.
  private(set) var readable = MCPChatAllowlist.unrestricted

  /// - Parameters:
  ///   - interfaces: the server's interfaces, or nil while the message database cannot be
  ///     read. Asked on every call, so a database that becomes readable is used at once.
  ///   - contacts: the server's one contact interface, which needs no message database.
  ///   - status: what `get_server_status` reports, from whoever knows the search index and
  ///     the helper.
  ///   - scheduling: the server's scheduled messages, which live in `app.db` and so need no
  ///     message database.
  ///   - outgoing: the folder a file is sent from.
  ///   - faceTime: what makes a FaceTime link.
  package init(
    interfaces: @escaping @Sendable () async -> ServerInterfaces?,
    contacts: ContactInterface,
    status: @escaping @Sendable () async -> MCPServerStatus,
    scheduling: ScheduleInterface? = nil,
    outgoing: OutgoingFiles? = nil,
    faceTime: (@Sendable () async -> FaceTimeInterface)? = nil
  ) {
    self.faceTime = faceTime
    self.interfaces = interfaces
    self.contacts = contacts
    self.serverStatus = status
    self.scheduling = scheduling
    self.outgoing = outgoing
  }

  package func status() async -> MCPServerStatus { await serverStatus() }

  package func limited(to chats: MCPChatAllowlist) -> any MCPDataSource {
    var source = self
    source.readable = chats
    return source
  }

  package func readableChatRows() async throws -> Set<Int64>? {
    guard case .chats(let guids) = readable else { return nil }
    // An entry that names no chat any longer admits nothing.
    return Set(try await required().chat.rowIDs(ofChats: guids).values)
  }

  package func ownChatIDs() async throws -> [String] {
    let interfaces = try await required()
    let own = try await interfaces.chat.summaries().filter(\.isWithSelf).map(\.guid)
    guard let readable = try await readableChatRows() else { return own }
    let rows = try await interfaces.chat.rowIDs(ofChats: own)
    return own.filter { rows[$0].map(readable.contains) ?? false }
  }

  package func chatRow(_ chatID: String) async throws -> Int64 {
    let interfaces = try await required()
    let row = try await interfaces.chat.find(guid: chatID)?.row.rowID
    if let readable = try await readableChatRows() {
      // The same answer whether or not the chat exists: a token kept to its chats is not
      // told about the others.
      guard let row, readable.contains(row) else { throw MCPDataError.chatNotReadable }
    }
    guard let row else { throw MCPDataError.unknownChat }
    return row
  }

  /// Limits a query across chats to the ones that may be read.
  var chatFilters: [MessageFilter] {
    if case .chats(let guids) = readable { return [.inChats(guids)] }
    return []
  }

  package func chats(limit: Int, offset: Int) async throws -> [MCPChat] {
    let interfaces = try await required()
    let projections: [ChatInterface.ChatProjection]
    if case .chats(let guids) = readable {
      projections = try await chosenChats(
        guids, interfaces: interfaces, limit: limit, offset: offset)
    } else {
      projections = try await interfaces.chat.query(
        ChatInterface.Query(
          limit: limit, offset: offset, archived: .excluded, withParticipants: true,
          withLastMessage: true, order: .byLastMessage))
    }
    let names = try await names(for: projections.flatMap { $0.participants.map(\.id) })
    return projections.map { projection in
      MCPChat(
        id: projection.row.guid,
        displayName: projection.row.displayName.flatMap { $0.isEmpty ? nil : $0 },
        participants: projection.participants.map {
          MCPParticipant(address: $0.id, name: names[$0.id])
        },
        isGroup: projection.row.isGroup,
        service: projection.row.serviceName,
        lastMessageAt: projection.lastMessage?.row.date?.date,
        lastMessageText: projection.lastMessage?.row.universalText())
    }
  }

  /// A page of a token's own chats, most recently active first. A chosen chat is shown though
  /// it is archived: the person named it.
  private func chosenChats(
    _ guids: [String], interfaces: ServerInterfaces, limit: Int, offset: Int
  ) async throws -> [ChatInterface.ChatProjection] {
    let found = try await interfaces.chat.find(
      guids: guids, query: ChatInterface.Query(withParticipants: true, withLastMessage: true))
    let ordered = found.sorted {
      let dates = [$0, $1].map { $0.lastMessage?.row.date?.date ?? .distantPast }
      return dates[0] == dates[1] ? $0.row.rowID < $1.row.rowID : dates[0] > dates[1]
    }
    return Array(ordered.dropFirst(offset).prefix(limit))
  }

  package func messages(
    inChat chatID: String, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    let interfaces = try await required()
    let row = try await chatRow(chatID)
    let projections: [MessageReader.MessageProjection]
    do {
      projections = try await interfaces.chat.messages(
        chatGUID: chatID, query: Self.query(before: before, limit: limit, offset: offset))
    } catch InterfaceError.notFound {
      throw MCPDataError.unknownChat
    }
    return try await project(projections, chat: (chatID, row), interfaces: interfaces)
  }

  package func recentMessages(
    since: Date, unreadOnly: Bool, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPRecentMessage] {
    let interfaces = try await required()
    var query = Self.query(before: before, limit: limit, offset: offset)
    query.after = since
    // Loaded so each message can say which chat it is in. Asking for them also leaves out a
    // message that is in no chat, which no conversation could show a model.
    query.withChats = true
    // Reactions left out, as a search leaves them: a page is at most fifty rows, and in a
    // group the tapbacks on one message would crowd out the messages a person missed.
    query.filters = [.notAssociated] + (unreadOnly ? [.unreadIncoming] : []) + chatFilters
    return try await withChats(try await interfaces.message.query(query), interfaces: interfaces)
  }

  /// Messages read across chats, each with the chat it is in.
  func withChats(
    _ projections: [MessageReader.MessageProjection], interfaces: ServerInterfaces
  ) async throws -> [MCPRecentMessage] {
    // The chats' people in one query for the whole page, keyed by the rows the page was
    // loaded with, so naming twenty conversations is not twenty reads.
    let chatRows = projections.compactMap { $0.relations.chats.first }
    let people = try await interfaces.chat.participants(forChatRowIDs: chatRows.map(\.rowID))
    let names = try await names(
      for: people.values.flatMap { $0.map(\.id) }
        + projections.compactMap { $0.relations.handle?.id })
    let own = try await interfaces.chat.chatRowIDsWithSelf()
    return projections.compactMap { projection in
      guard let row = projection.relations.chats.first else { return nil }
      let chat = MCPChat(
        id: row.guid,
        displayName: row.displayName.flatMap { $0.isEmpty ? nil : $0 },
        participants: (people[row.rowID] ?? []).map {
          MCPParticipant(address: $0.id, name: names[$0.id])
        },
        isGroup: row.isGroup,
        service: row.serviceName)
      return MCPRecentMessage(
        message: Self.message(
          projection, chatID: row.guid, isInOwnChat: own.contains(row.rowID), names: names),
        chat: chat)
    }
  }

  package func contacts(matching query: String, limit: Int) async throws -> [MCPContact] {
    let page: ContactIndex.ContactPage
    do {
      page = try await contacts.reader.search(query: query, limit: limit)
    } catch InterfaceError.serviceDisabled {
      throw MCPDataError.contactsDisabled
    }
    return page.contacts.compactMap { record in
      guard Self.hasAName(record) else { return nil }
      return MCPContact(
        name: ContactInterface.displayName(for: record),
        addresses: record.phoneNumbers + record.emailAddresses)
    }
  }

  package func attachmentImage(id: String, bounds: MCPImageBounds) async throws
    -> MCPAttachmentImage
  {
    let interfaces = try await required()
    try await requireReadable(attachment: id, interfaces: interfaces)
    let found: AttachmentInterface.LocalImage
    do {
      found = try await interfaces.attachment.localImage(
        guid: id, maximumEdge: bounds.maximumEdge, byteLimit: bounds.byteLimit)
    } catch InterfaceError.notFound {
      throw MCPDataError.unknownAttachment
    }
    let attachment = Self.attachment(found.row)
    switch found.outcome {
    case .image(let picture):
      return MCPAttachmentImage(
        attachment: attachment, data: picture.data, mimeType: picture.mimeType,
        width: picture.width, height: picture.height)
    case .notAnImage: throw MCPDataError.attachmentNotAnImage(attachment.kind)
    case .notOnThisMac: throw MCPDataError.attachmentNotOnThisMac
    case .undecodable: throw MCPDataError.attachmentUnreadable
    case .tooLarge: throw MCPDataError.attachmentTooLarge
    }
  }

  /// Refuses an attachment in no chat this token may read, as if there were none.
  private func requireReadable(attachment id: String, interfaces: ServerInterfaces) async throws {
    guard let readable = try await readableChatRows() else { return }
    let chats = try await interfaces.attachment.chatRowIDs(carrying: id)
    guard !readable.isDisjoint(with: chats) else { throw MCPDataError.unknownAttachment }
  }

  package func saveAttachment(id: String, for client: String) async throws -> MCPSavedAttachment {
    guard let outgoing else {
      throw MCPToolFailure("This server has no folder to put a file in.")
    }
    let interfaces = try await required()
    try await requireReadable(attachment: id, interfaces: interfaces)
    guard let original = try await interfaces.attachment.original(guid: id) else {
      throw MCPDataError.unknownAttachment
    }
    let attachment = Self.attachment(original.row)
    let now = Date()
    do {
      let file = try outgoing.save(
        original.path,
        named: attachment.name ?? URL(fileURLWithPath: original.path).lastPathComponent,
        attachment: attachment.id, for: client, now: now)
      return MCPSavedAttachment(
        attachment: attachment, fileName: file.name, path: outgoing.displayPath + "/" + file.name,
        byteCount: file.byteCount, deletedAfter: now.addingTimeInterval(OutgoingFiles.savedLifetime)
      )
    } catch let refusal as OutgoingFiles.Refusal {
      // The refusal's own words are about sending.
      let reason =
        switch refusal {
        case .tooLarge: "That attachment is over 100 MB, which is the most this server hands over."
        case .empty: "That attachment's file is empty."
        case .missing: "That attachment's file is no longer on this Mac."
        case .badName, .notAFile: "That attachment is not stored as one plain file."
        }
      throw MCPToolFailure(reason)
    }
  }

  package func poll(_ messageID: String, inChat chatID: String) async throws -> MCPPoll {
    let row = try await chatRow(chatID)
    guard try await isMessage(messageID, in: MCPChatReference(row: row, name: "")) else {
      throw MCPToolFailure("There is no message with that message_id in this chat.")
    }
    return try await project(try await required().polls.poll(guid: messageID))
  }

  func project(_ poll: PollInterface.Poll) async throws -> MCPPoll {
    let names = try await names(for: poll.votes.compactMap(\.handle))
    return MCPPoll(
      id: poll.guid, title: poll.title,
      options: poll.options.map { option in
        MCPPoll.Option(
          id: option.id, text: option.text,
          voters: poll.votes.filter { $0.optionIDs.contains(option.id) }.compactMap(\.handle)
            .map { MCPParticipant(address: $0, name: names[$0]) })
      })
  }

  package func scheduledMessages() async throws -> MCPScheduledMessages {
    let readable = try await readableChatRows()
    let held = try await heldBySendLater()
    let all = try await heldByServer() + (held ?? [])
    return MCPScheduledMessages(
      all.filter { readable?.contains($0.row ?? 0) ?? true }
        .map(\.message).sorted { $0.dueAt < $1.dueAt },
      includesSendLater: held != nil)
  }

  /// A message waiting to be sent, with the row of the chat it names, nil when that is no
  /// chat here.
  typealias Waiting = (message: MCPScheduledMessage, row: Int64?)

  /// What Apple's Send Later is holding, or nil where this server cannot use it.
  func heldBySendLater() async throws -> [Waiting]? {
    let interfaces = try await required()
    let pending: [MessageReader.MessageProjection]
    do {
      pending = try await interfaces.sendLater.pendingScheduledMessages(
        query: MessageReader.Query(withChats: true, withHandle: false))
    } catch is SubscriptionRequired {
      return nil
    } catch InterfaceError.invalidRequest {
      return nil
    }
    return pending.compactMap { found in
      guard let chat = found.relations.chats.first, let due = found.row.date?.date else {
        return nil
      }
      return (
        MCPScheduledMessage(
          id: found.row.guid, chatID: chat.guid, text: found.row.universalText() ?? "",
          dueAt: due, scheduler: .sendLater),
        chat.rowID
      )
    }
  }

  /// What the server's own scheduler is holding.
  func heldByServer() async throws -> [Waiting] {
    guard let scheduling else { return [] }
    let interfaces = try await required()
    let pending = try await scheduling.list(status: .pending).compactMap { record in
      record.id.flatMap { id in
        ScheduleInterface.content(of: record).map { content in
          MCPScheduledMessage(
            id: String(id), chatID: content.chatGUID, text: content.message,
            dueAt: record.scheduledFor,
            // One that cannot be read is failed when it is due, and is listed until then.
            repeats: try? ScheduleInterface.repeats(of: record))
        }
      }
    }
    let rows = try await interfaces.chat.rowIDs(ofChats: pending.map(\.chatID))
    return pending.map { ($0, rows[$0.chatID]) }
  }

  // MARK: - Projection

  func interfacesNow() async -> ServerInterfaces? { await interfaces() }

  func required() async throws -> ServerInterfaces {
    guard let interfaces = await interfaces() else { throw MCPDataError.messagesUnavailable }
    return interfaces
  }

  static func query(before: Date?, limit: Int, offset: Int) -> MessageReader.Query {
    MessageReader.Query(
      limit: limit, offset: offset, ascending: false, before: before, withAttachments: true,
      withHandle: true, withAttachmentMetadata: false, convertAttachments: false)
  }

  func project(
    _ projections: [MessageReader.MessageProjection], chat: (id: String, row: Int64)?,
    interfaces: ServerInterfaces
  ) async throws -> [MCPMessage] {
    let names = try await names(for: projections.compactMap { $0.relations.handle?.id })
    let own = try await interfaces.chat.chatRowIDsWithSelf()
    return projections.map { projection in
      let first = projection.relations.chats.first
      return Self.message(
        projection, chatID: chat?.id ?? first?.guid,
        isInOwnChat: (chat?.row ?? first?.rowID).map(own.contains) ?? false, names: names)
    }
  }

  private static func message(
    _ projection: MessageReader.MessageProjection, chatID: String?, isInOwnChat: Bool,
    names: [String: String]
  ) -> MCPMessage {
    let row = projection.row
    let text = row.universalText()
    let isUnsent = Self.isUnsent(row, text: text)
    let sender = row.isFromMe ? nil : projection.relations.handle
    return MCPMessage(
      id: row.guid,
      chatID: chatID,
      isFromMe: row.isFromMe,
      isInOwnChat: isInOwnChat && isOwnersCopy(projection),
      sender: sender.map { MCPParticipant(address: $0.id, name: names[$0.id]) },
      sentAt: row.date?.date,
      text: PollInterface.isPoll(row) ? nil : text,
      attachments: projection.relations.attachments.map(attachment),
      reactionTo: row.associatedMessageTarget?.guid,
      // `thread_originator_guid`, the message the reply's thread hangs from. Empty on a
      // message that is not a reply, which is no reply.
      replyTo: row.threadOriginatorGUID.flatMap { $0.isEmpty ? nil : $0 },
      isEdited: !isUnsent && row.dateEdited?.date != nil,
      isUnsent: isUnsent,
      isPoll: PollInterface.isPoll(row),
      errorCode: row.error == 0 ? nil : row.error,
      delivery: row.isFromMe ? delivery(of: row) : nil,
      deliveredAt: row.isFromMe ? row.dateDelivered?.date : nil,
      readAt: row.isFromMe ? row.dateRead?.date : nil)
  }

  /// `is_delivered` beside the date, because Messages sets the flag on many messages it
  /// records no delivery time for.
  private static func delivery(of row: IMessageRow) -> MCPMessage.Delivery {
    if row.error != 0 { return .notDelivered }
    if ScheduledMessageChange.isScheduled(row) {
      return ScheduledMessageChange.isPending(row) ? .scheduled : .sending
    }
    if row.dateRead?.date != nil { return .read }
    if row.isDelivered || row.dateDelivered?.date != nil { return .delivered }
    return row.isSent ? .sent : .sending
  }

  /// Whether a message in the owner's chat with themself is theirs. A copy received there is
  /// believed over iMessage alone: anybody can send an SMS that claims to be from any number,
  /// the owner's included, and it would then be taken as the owner's instruction.
  static func isOwnersCopy(_ message: MessageReader.MessageProjection) -> Bool {
    message.row.isFromMe
      || message.relations.handle?.service.caseInsensitiveCompare("iMessage") == .orderedSame
  }

  /// Messages records an unsend as an edit that leaves no text, and does not write
  /// `date_retracted`.
  static func isUnsent(_ row: IMessageRow, text: String?) -> Bool {
    row.dateRetracted?.date != nil || (row.dateEdited?.date != nil && (text ?? "").isEmpty)
  }

  /// What a message says about one of its attachments, from the row alone.
  private static func attachment(_ row: AttachmentRow) -> MCPAttachment {
    let mimeType = AttachmentInterface.mimeType(of: row)
    return MCPAttachment(
      id: row.guid, kind: MCPAttachmentKind(mimeType: mimeType), mimeType: mimeType,
      name: row.transferName.flatMap { $0.isEmpty ? nil : $0 },
      sizeBytes: row.totalBytes > 0 ? row.totalBytes : nil)
  }

  /// Address-book names for addresses, keyed by the address as given. Empty while the
  /// Contacts integration is off: the address alone is then the right answer, and it is the
  /// one refusal this type does not pass on (see the header).
  func names(for addresses: [String]) async throws -> [String: String] {
    let unique = Array(Set(addresses))
    guard !unique.isEmpty else { return [:] }
    do {
      return try await contacts.reader.displayNames(for: unique)
    } catch InterfaceError.serviceDisabled {
      return [:]
    }
  }

  /// Whether `find_contact` returns this record at all: it has some name, display, given,
  /// family or nickname. One with none has nothing to tell a person by and is left out.
  ///
  /// Wider than the name it is returned with, on purpose. `ContactInterface.displayName(for:)`
  /// gives a family-name-only record no name, and that rule is the wire's, so it is what
  /// this returns as the name too (null), agreeing with the same person as a chat
  /// participant. Leaving the record out instead would make a search for "Smith" miss the
  /// one contact filed under it.
  private static func hasAName(_ record: ContactRecord) -> Bool {
    [record.displayName, record.firstName, record.lastName, record.nickname]
      .contains { $0?.isEmpty == false }
  }
}
