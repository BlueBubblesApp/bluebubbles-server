//  InterfaceDataSource+Events
//  What an event is judged by when it arrives, and what it says when it is polled for.

import BBCore
import BBIMessageModel
import BBInterfaces
import Foundation

extension InterfaceDataSource {

  package func messages(withIDs ids: [String]) async throws -> [MCPRecentMessage] {
    let interfaces = try await required()
    return try await withChats(
      try await rows(ids, [.notAssociated], interfaces: interfaces), interfaces: interfaces)
  }

  package func arrival(_ messageID: String) async throws -> MCPArrival? {
    let interfaces = try await required()
    guard let found = try await rows([messageID], interfaces: interfaces).first,
      let chat = found.relations.chats.first, let (kind, text) = Self.arrivalKind(of: found.row)
    else { return nil }
    let row = found.row
    // An item type other than 0 is a change to the group: a name, a photo, who is in it.
    guard row.itemType == 0, !ScheduledMessageChange.isScheduled(row) else { return nil }
    let hasAttachments = !found.relations.attachments.isEmpty
    guard hasAttachments || text?.isEmpty == false else { return nil }
    return MCPArrival(
      kind: kind, messageID: row.guid, chatRow: chat.rowID, isFromMe: row.isFromMe,
      isWithSelf: try await interfaces.chat.chatRowIDsWithSelf().contains(chat.rowID)
        && Self.isOwnersCopy(found),
      text: text, hasAttachments: hasAttachments, sentAt: row.date?.date ?? Date())
  }

  /// What a row is an arrival of, and the text the log knows it by. Nil for a row that is an
  /// event of no kind, such as a reaction taken back or a poll's new state.
  private static func arrivalKind(of row: IMessageRow) -> (MCPEventKind, String?)? {
    if let reaction = AddedReaction(row) {
      return (.reactionAdded, reaction.emoji ?? reaction.name)
    }
    if PollInterface.isVote(row) { return (.pollVoted, MCPPollTools.arrivalText) }
    guard (row.associatedMessageGUID ?? "").isEmpty else { return nil }
    // A poll by what it is: Messages writes its text as a placeholder or as a caption.
    return (
      .messageReceived,
      PollInterface.isPoll(row) ? MCPPollTools.arrivalText : row.universalText()
    )
  }

  package func reactions(withIDs ids: [String]) async throws -> [MCPReactionEvent] {
    let interfaces = try await required()
    let found = try await rows(ids, interfaces: interfaces)
    var reactions: [String: (reaction: AddedReaction, target: String)] = [:]
    for row in found.map(\.row) {
      if let reaction = AddedReaction(row), let target = row.associatedMessageTarget?.guid {
        reactions[row.guid] = (reaction, target)
      }
    }
    // Any row, since a poll that has been added to is itself an associated message.
    let targets = Dictionary(
      try await withChats(
        try await rows(Array(Set(reactions.values.map(\.target))), interfaces: interfaces),
        interfaces: interfaces
      ).map { ($0.message.id, $0.message) }, uniquingKeysWith: { first, _ in first })
    return try await withChats(found, interfaces: interfaces).compactMap { event in
      guard let (reaction, target) = reactions[event.message.id] else { return nil }
      return MCPReactionEvent(
        event: event, name: reaction.name,
        emoji: reaction.emoji ?? MCPReaction(rawValue: reaction.name)?.symbol,
        target: targets[target])
    }
  }

  package func votes(withIDs ids: [String]) async throws -> [MCPVoteEvent] {
    let interfaces = try await required()
    // Judged again: Messages retypes a vote when the same person votes again.
    let found = try await rows(ids, interfaces: interfaces).filter { PollInterface.isVote($0.row) }
    var votes: [MCPVoteEvent] = []
    for event in try await withChats(found, interfaces: interfaces) {
      let poll: PollInterface.Poll
      do {
        poll = try await interfaces.polls.poll(guid: event.message.id)
      } catch is InterfaceError {
        // A vote whose poll is gone or does not read as one. Rethrown, it would hold the
        // subscription at this vote for good.
        continue
      }
      // In the chat with oneself every vote is the owner's, and only the newest of a voter's
      // is kept, which may be the other copy of this one.
      let own = event.message.isInOwnChat ? poll.votes.last : nil
      let voteID = event.message.id
      guard let vote = poll.votes.first(where: { vote in vote.guid == voteID }) ?? own else {
        continue
      }
      votes.append(
        MCPVoteEvent(event: event, poll: try await project(poll), optionIDs: vote.optionIDs))
    }
    return votes
  }

  /// The rows with these identifiers, with their chats, less any this token may not read.
  private func rows(
    _ ids: [String], _ filters: [MessageFilter] = [], interfaces: ServerInterfaces
  ) async throws -> [MessageReader.MessageProjection] {
    guard !ids.isEmpty else { return [] }
    var query = Self.query(before: nil, limit: ids.count, offset: 0)
    query.withChats = true
    query.filters = [.guidIn(ids)] + filters + chatFilters
    return try await interfaces.message.query(query)
  }
}
