//  InterfaceDataSource+Search
//  Finding messages: by words, sender, contents and date, around one message, and by who has
//  not been answered. The same rules as the file this extends: an interface call and a
//  projection, and no SQL.

import BBCore
import BBIMessageModel
import BBInterfaces
import Foundation

extension InterfaceDataSource {

  package func search(
    _ search: MCPMessageSearch, before: Date?, limit: Int, offset: Int
  ) async throws -> [MCPMessage] {
    let interfaces = try await required()
    if let chatID = search.chatID { _ = try await chatRow(chatID) }
    var query = Self.query(before: before, limit: limit, offset: offset)
    query.chatGUID = search.chatID
    query.after = search.since
    // The chat is loaded so each result can say where it is; a search across every chat is
    // of no use to a model that cannot then ask for the conversation around a hit.
    query.withChats = true
    query.filters = [.notAssociated] + (search.chatID == nil ? chatFilters : [])
    // A literal, never a pattern: the model means the characters it sent, and `.textLike`
    // would read a `%` or `_` in them as a wildcard (`50%` finding "500").
    if let text = search.text { query.filters.append(.textContains(text)) }
    if let isFromMe = search.isFromMe { query.filters.append(.isFromMe(isFromMe)) }
    if let kind = search.contains { query.filters.append(.carries(kind)) }
    if !search.from.isEmpty {
      query.filters.append(.sentBy(HandleInterface.spellings(of: search.from)))
    }
    let projections = try await interfaces.message.query(query)
    return try await project(projections, chat: nil, interfaces: interfaces)
  }

  package func sentAt(_ messageID: String, inChat chatID: String) async throws -> Date? {
    let interfaces = try await required()
    let row = try await chatRow(chatID)
    var query = Self.query(before: nil, limit: 1, offset: 0)
    query.withChats = true
    query.filters = [.guidIn([messageID])]
    guard let found = try await interfaces.message.query(query).first,
      found.relations.chats.contains(where: { $0.rowID == row })
    else { return nil }
    return found.row.date?.date
  }

  package func messages(
    inChat chatID: String, after: Date, limit: Int
  ) async throws -> [MCPMessage] {
    let interfaces = try await required()
    let row = try await chatRow(chatID)
    var query = Self.query(before: nil, limit: limit, offset: 0)
    query.after = after
    query.ascending = true
    let projections = try await interfaces.chat.messages(chatGUID: chatID, query: query)
    return try await project(projections, chat: (chatID, row), interfaces: interfaces)
  }

  package func unanswered(
    _ query: MCPUnansweredQuery, limit: Int, offset: Int
  ) async throws -> [MCPRecentMessage] {
    var chats: [String]?
    if case .chats(let guids) = readable { chats = Array(guids) }
    let ids = try await required().chat.unanswered(
      UnansweredQuery(
        waitingOn: query.waitingOnOwner ? .me : .them, since: query.since, before: query.before,
        includeGroups: query.includeGroups, chats: chats, limit: limit, offset: offset))
    guard !ids.isEmpty else { return [] }
    let found = Dictionary(
      try await messages(withIDs: ids).map { ($0.message.id, $0) },
      uniquingKeysWith: { first, _ in first })
    return ids.compactMap { found[$0] }
  }
}
