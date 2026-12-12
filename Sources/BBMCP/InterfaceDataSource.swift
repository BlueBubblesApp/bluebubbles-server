//  InterfaceDataSource
//  The read tools' data, taken from the interfaces every other caller uses.
//
//  Each method is one interface call and a projection of what came back. Nothing here names
//  a chat.db reader or writes a query: the interfaces already decide what "in this chat"
//  means (a requested chat identifier is resolved by `ChatGUID.matchPlan()` inside them, and
//  is never compared here), already read message text through `universalText()` rather than
//  the column macOS 26 leaves empty, and already widen a text search with the index when
//  there is one. A second read path beside them would have to relearn each of those, so this
//  module cannot import a reader (`mcp-reads-through-the-interfaces` in the package-graph
//  check) and `MCPLayeringPolicyTests` fails the build on SQL written here.
//
//  Attachments are asked for without metadata or conversion, so listing a page never probes
//  a file, and only the MIME type is read off the row.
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
import Foundation

package struct InterfaceDataSource: MCPDataSource {

  private let interfaces: @Sendable () async -> ServerInterfaces?
  private let contacts: ContactInterface
  private let serverStatus: @Sendable () async -> MCPServerStatus

  /// - Parameters:
  ///   - interfaces: the server's interfaces, or nil while the message database cannot be
  ///     read. Asked on every call, so a database that becomes readable is used at once.
  ///   - contacts: the server's one contact interface, which needs no message database.
  ///   - status: what `get_server_status` reports, from whoever knows the search index and
  ///     the helper.
  package init(
    interfaces: @escaping @Sendable () async -> ServerInterfaces?,
    contacts: ContactInterface,
    status: @escaping @Sendable () async -> MCPServerStatus
  ) {
    self.interfaces = interfaces
    self.contacts = contacts
    self.serverStatus = status
  }

  package init(
    host: any InterfaceProviding & ContactInterfaceProviding,
    status: @escaping @Sendable () async -> MCPServerStatus
  ) {
    self.init(
      interfaces: { await host.interfaces() }, contacts: host.contactInterface, status: status)
  }

  package func status() async -> MCPServerStatus { await serverStatus() }

  package func chats(limit: Int, offset: Int) async throws -> [MCPChat] {
    let interfaces = try await required()
    let projections = try await interfaces.chat.query(
      ChatInterface.Query(
        limit: limit, offset: offset, includeArchived: false, withParticipants: true,
        withLastMessage: true, sortByLastMessage: true))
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

  package func messages(
    inChat chatID: String, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    let interfaces = try await required()
    let projections: [MessageReader.MessageProjection]
    do {
      projections = try await interfaces.chat.messages(
        chatGUID: chatID, query: Self.query(before: before, limit: limit, offset: offset))
    } catch InterfaceError.notFound {
      throw MCPDataError.unknownChat
    }
    return try await project(projections, chatID: chatID)
  }

  package func search(
    text: String, inChat chatID: String?, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    let interfaces = try await required()
    if let chatID {
      do {
        _ = try await interfaces.chat.row(guid: chatID)
      } catch InterfaceError.notFound {
        throw MCPDataError.unknownChat
      }
    }
    var query = Self.query(before: before, limit: limit, offset: offset)
    query.chatGUID = chatID
    // The chat is loaded so each result can say where it is; a search across every chat is
    // of no use to a model that cannot then ask for the conversation around a hit.
    query.withChats = true
    // A literal, never a pattern: the model means the characters it sent, and `.textLike`
    // would read a `%` or `_` in them as a wildcard (`50%` finding "500").
    query.filters = [.textContains(text), .notAssociated]
    let projections = try await interfaces.message.query(query)
    return try await project(projections, chatID: nil)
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

  // MARK: - Projection

  func required() async throws -> ServerInterfaces {
    guard let interfaces = await interfaces() else { throw MCPDataError.messagesUnavailable }
    return interfaces
  }

  private static func query(before: Date?, limit: Int, offset: Int) -> MessageReader.Query {
    MessageReader.Query(
      limit: limit, offset: offset, ascending: false, before: before, withAttachments: true,
      withHandle: true, withAttachmentMetadata: false, convertAttachments: false)
  }

  private func project(
    _ projections: [MessageReader.MessageProjection], chatID: String?
  ) async throws -> [MCPMessage] {
    let names = try await names(for: projections.compactMap { $0.relations.handle?.id })
    return projections.map { projection in
      let row = projection.row
      let sender = row.isFromMe ? nil : projection.relations.handle
      return MCPMessage(
        id: row.guid,
        chatID: chatID ?? projection.relations.chats.first?.guid,
        isFromMe: row.isFromMe,
        sender: sender.map { MCPParticipant(address: $0.id, name: names[$0.id]) },
        sentAt: row.date?.date,
        text: row.universalText(),
        attachments: projection.relations.attachments.map {
          MCPAttachmentKind(mimeType: $0.mimeType)
        },
        reactionTo: row.associatedMessageTarget?.guid,
        isEdited: row.dateEdited?.date != nil,
        isUnsent: row.dateRetracted?.date != nil)
    }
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
