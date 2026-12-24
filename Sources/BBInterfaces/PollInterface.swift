//  PollInterface
//  Polls: assembling one from its message thread, creating one, voting on one.
//
//  `docs/POLLS.md` is the reference. The read side is pure chat.db: the poll's root row, the
//  state updates that point at it (type 2, or type 3 aimed at the root: an update a newer one
//  replaced, which Messages rewrites to 3), and the type-4000 votes that point at
//  whichever state message was current when they were cast. A 4001 is a vote that a newer one
//  replaced: Messages rewrites a voter's previous 4000 to 4001 when the next one arrives, so
//  it resolves to its poll but is not tallied. A cleared vote is a 4000 with an empty list.
//  The writes go through the helper. macOS 26 only.

import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBLicenseModel
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation
import Logging

package struct PollInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any PrivateAPIConnection & PollControl

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let reader: MessageReader
  private let sentMessages: SentMessages
  /// The macOS this server is running on; see `MessageSender`.
  private let osMajorVersion: Int

  package init(
    subscription: SubscriptionGate,
    reader: MessageReader,
    privateAPI: Helper?,
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    events: EventBus? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.message")
  ) {
    self.subscription = subscription
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.reader = reader
    self.sentMessages = SentMessages(reader: reader, events: events, logger: logger)
    self.osMajorVersion = osMajorVersion
  }
  /// A poll assembled from its thread.
  package struct Poll: Sendable, Equatable {
    package struct Option: Sendable, Equatable {
      package let id: String
      package let text: String
      package let creatorHandle: String?
      package let canBeEdited: Bool
    }
    package struct Vote: Sendable, Equatable {
      package let guid: String
      package let handle: String?
      package let optionIDs: [String]
      package let dateMilliseconds: Int64?
    }
    /// The root (type 3) message.
    package let guid: String
    package let title: String
    package let creatorHandle: String?
    package let sessionID: String?
    package let options: [Option]
    /// One entry per participant, their newest vote only.
    package let votes: [Vote]
    /// What a new vote must be associated with: the newest update, or the root.
    package let latestStateGUID: String
  }

  /// The poll behind a message GUID: the root, an update, or a vote all resolve to it.
  package func poll(guid: String) async throws -> Poll {
    try await subscription.require(.polls)
    try Self.checkPollsSupported(
      majorVersion: osMajorVersion, reported: await door.reported(.polls))
    let row = try await root(of: try await reader.requireMessage(guid))
    guard row.balloonBundleID == PollsApp.balloonBundleID,
      let rootEnvelope = PollPayload.envelope(from: row.payloadData)
    else {
      throw InterfaceError.invalidRequest("\(guid) is not a poll")
    }

    let (updates, thread) = try await thread(of: row)
    let latestUpdate = updates.max { ($0.date?.rawValue ?? 0) < ($1.date?.rawValue ?? 0) }
    let stateRow = latestUpdate ?? row
    let envelope = PollPayload.envelope(from: stateRow.payloadData) ?? rootEnvelope
    let definition = try JSONDecoder().decode(PollPayload.Definition.self, from: envelope.json)

    return Poll(
      guid: row.guid,
      title: definition.item.title ?? "",
      creatorHandle: definition.item.creatorHandle,
      sessionID: envelope.sessionID ?? rootEnvelope.sessionID,
      options: definition.item.orderedPollOptions.map {
        Poll.Option(
          id: $0.optionIdentifier, text: $0.text, creatorHandle: $0.creatorHandle,
          canBeEdited: $0.canBeEdited ?? false)
      },
      votes: try await newestVotes(in: thread),
      latestStateGUID: stateRow.guid
    )
  }

  /// Whether `row` carries a poll or a new state of one. A vote carries neither.
  package static func isPoll(_ row: IMessageRow) -> Bool {
    row.balloonBundleID == PollsApp.balloonBundleID && !isVoteMessage(row)
  }

  /// Whether `row` is somebody's standing vote. Not one they have since replaced, which
  /// Messages retypes.
  package static func isVote(_ row: IMessageRow) -> Bool { row.associatedMessageType == 4000 }

  /// Whether this Mac has polls at all, whatever the helper's state.
  package func areSupported() async -> Bool {
    PrivateAPICapability.polls.isAvailable(
      onMajorVersion: osMajorVersion, reported: await door.reported(.polls))
  }

  /// Walks up to the root: a vote points at a state message, an update at the root.
  private func root(of message: IMessageRow) async throws -> IMessageRow {
    var row = message
    var hops = 0
    while Self.isStateUpdate(row) || Self.isVoteMessage(row), hops < 8 {
      guard let parent = Self.parentGUID(of: row),
        let above = try await reader.messageReads.message(guid: parent)
      else { break }
      row = above
      hops += 1
    }
    return row
  }

  /// What a poll message points at: the state a vote answers, or the root of an update.
  private static func parentGUID(of row: IMessageRow) -> String? {
    row.associatedMessageTarget?.guid ?? row.associatedMessageGUID
  }

  /// A state written after the root. Type 2 is the newest; a type 3 aimed at ANOTHER row is an
  /// older one, which Messages rewrites to 3 when a newer update replaces it, and the votes cast
  /// against it still point at it. A type 3 aimed at itself is the root, rewritten the same way
  /// on its first update.
  private static func isStateUpdate(_ row: IMessageRow) -> Bool {
    switch row.associatedMessageType {
    case 2: true
    case 3: parentGUID(of: row).map { $0 != row.guid } ?? false
    default: false
    }
  }

  /// A vote, or a 4001: a vote Messages retyped when a newer one replaced it. Both point at a
  /// poll state.
  private static func isVoteMessage(_ row: IMessageRow) -> Bool {
    isVote(row) || row.associatedMessageType == 4001
  }

  /// The thread: everything pointing at the root, then everything pointing at those
  /// updates: votes chain to the newest state, not the root.
  private func thread(
    of root: IMessageRow
  ) async throws -> (updates: [IMessageRow], thread: [IMessageRow]) {
    let firstLevel = try await reader.messageReads.messages(associatedWith: [root.guid])
    let updates = firstLevel.filter(Self.isStateUpdate)
    var thread = firstLevel
    if !updates.isEmpty {
      thread += try await reader.messageReads.messages(associatedWith: updates.map(\.guid))
    }
    return (updates, thread)
  }

  /// Each voter's newest vote, oldest first. A vote whose payload does not decode is
  /// skipped; one naming no participant is attributed through its handle row, and one of
  /// the server's own to the account's address.
  private func newestVotes(in thread: [IMessageRow]) async throws -> [Poll.Vote] {
    let own = try await reader.chatReads.ownAddress()
    var newest: [String: Poll.Vote] = [:]
    for vote in thread where Self.isVote(vote) {
      guard let voteEnvelope = PollPayload.envelope(from: vote.payloadData),
        let decoded = try? JSONDecoder().decode(PollPayload.Votes.self, from: voteEnvelope.json)
      else { continue }
      var handle: String? = vote.isFromMe ? own : decoded.item.votes.first?.participantHandle
      if handle == nil, let rowID = vote.handleID {
        handle = try await reader.handleReads.handle(rowID: rowID)?.id
      }
      let key = handle ?? vote.guid
      let entry = Poll.Vote(
        guid: vote.guid, handle: handle,
        optionIDs: decoded.item.votes.map(\.voteOptionIdentifier),
        dateMilliseconds: vote.date?.epochMilliseconds)
      if let existing = newest[key],
        (existing.dateMilliseconds ?? 0) > (entry.dateMilliseconds ?? 0)
      {
        continue
      }
      newest[key] = entry
    }
    return newest.values.sorted { ($0.dateMilliseconds ?? 0) < ($1.dateMilliseconds ?? 0) }
  }

  /// What `GET message/poll/:guid` answers with.
  package static func serialize(_ poll: Poll) -> PollResponse {
    PollResponse(
      guid: poll.guid, title: poll.title, creatorHandle: poll.creatorHandle,
      sessionId: poll.sessionID, latestStateGuid: poll.latestStateGUID,
      options: poll.options.map {
        PollOptionResponse(
          id: $0.id, text: $0.text, creatorHandle: $0.creatorHandle, canBeEdited: $0.canBeEdited)
      },
      votes: poll.votes.map {
        PollVoteResponse(
          guid: $0.guid, handle: $0.handle, optionIds: $0.optionIDs, date: $0.dateMilliseconds)
      })
  }

  /// A new poll: its title and at least two options.
  package struct CreateRequest: Sendable {
    package var chatGUID: String
    package var title: String
    package var options: [String]
    /// As on `MessageSender.SendTextRequest`.
    package var tempGUID: String?

    package init(chatGUID: String, title: String, options: [String], tempGUID: String? = nil) {
      self.chatGUID = chatGUID
      self.title = title
      self.options = options
      self.tempGUID = tempGUID
    }
  }

  /// A vote: the voter's COMPLETE selection, where an empty list retracts every vote.
  package struct VoteRequest: Sendable {
    package var chatGUID: String
    /// Any message of the poll's thread; the vote goes against its latest state.
    package var pollGUID: String
    package var optionIDs: [String]
    /// As on `MessageSender.SendTextRequest`.
    package var tempGUID: String?

    package init(chatGUID: String, pollGUID: String, optionIDs: [String], tempGUID: String? = nil) {
      self.chatGUID = chatGUID
      self.pollGUID = pollGUID
      self.optionIDs = optionIDs
      self.tempGUID = tempGUID
    }
  }

  /// A new choice on an existing poll.
  package struct AddOptionRequest: Sendable {
    package var chatGUID: String
    /// Any message of the poll's thread.
    package var pollGUID: String
    package var text: String
    /// As on `MessageSender.SendTextRequest`.
    package var tempGUID: String?

    package init(chatGUID: String, pollGUID: String, text: String, tempGUID: String? = nil) {
      self.chatGUID = chatGUID
      self.pollGUID = pollGUID
      self.text = text
      self.tempGUID = tempGUID
    }
  }

  package func createPoll(_ request: CreateRequest) async throws -> MessageSender.SendOutcome {
    try await subscription.require(.polls)
    let started = ContinuousClock.now
    let chatGUID = request.chatGUID
    let title = request.title
    let options = request.options
    let tempGUID = request.tempGUID
    try Self.checkPollsSupported(
      majorVersion: osMajorVersion, reported: await door.reported(.polls))
    try requireHelper(for: "polls")
    let trimmed = options.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard trimmed.count >= 2, trimmed.allSatisfy({ !$0.isEmpty }) else {
      throw InterfaceError.invalidRequest("a poll needs at least two non-empty options")
    }
    let sent = try await withMessages(for: "polls") { api in
      try await api.createPoll(
        PollCreateRequest(chat: ChatIdentifier(chatGUID), title: title, options: trimmed))
    }
    let outcome = MessageSender.SendOutcome(
      backend: .privateAPI, messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue))
    return await sentMessages.finished(outcome, since: started, tempGUID: tempGUID)
  }

  /// Casts the local user's complete selection. `pollGUID` may be any message of the
  /// thread; the vote goes against the poll's latest state.
  package func votePoll(_ request: VoteRequest) async throws -> MessageSender.SendOutcome {
    try await subscription.require(.polls)
    let started = ContinuousClock.now
    let chatGUID = request.chatGUID
    let pollGUID = request.pollGUID
    let optionIDs = request.optionIDs
    let tempGUID = request.tempGUID
    try requireHelper(for: "polls")
    let poll = try await poll(guid: pollGUID)
    let known = Set(poll.options.map(\.id))
    for id in optionIDs where !known.contains(id) {
      throw InterfaceError.invalidRequest("option \(id) is not on this poll")
    }
    guard let sessionID = poll.sessionID else {
      throw InterfaceError.invalidRequest(
        "this poll carries no session id, so it cannot be voted on")
    }
    let sent = try await withMessages(for: "polls") { api in
      try await api.votePoll(
        PollVoteRequest(
          chat: ChatIdentifier(chatGUID), stateGUID: MessageGUID(poll.latestStateGUID),
          sessionID: sessionID, optionIDs: optionIDs))
    }
    let outcome = MessageSender.SendOutcome(
      backend: .privateAPI, messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue))
    return await sentMessages.finished(outcome, since: started, tempGUID: tempGUID)
  }

  /// Adds a choice: the poll re-sent in its new state, in its own session, which lands as a
  /// type-2 update the thread walk already follows. Anyone may add a choice to anyone's
  /// poll, so the new option is credited to this account while the rest keep theirs.
  package func addPollOption(_ request: AddOptionRequest) async throws
    -> MessageSender.SendOutcome
  {
    try await subscription.require(.polls)
    let started = ContinuousClock.now
    let chatGUID = request.chatGUID
    let pollGUID = request.pollGUID
    let text = request.text
    let tempGUID = request.tempGUID
    try requireHelper(for: "polls")
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { throw InterfaceError.invalidRequest("`text` is required") }
    let poll = try await poll(guid: pollGUID)
    guard let sessionID = poll.sessionID else {
      throw InterfaceError.invalidRequest(
        "this poll carries no session id, so it cannot be updated")
    }
    var options = poll.options.map {
      PollOptionSpec(
        id: $0.id, text: $0.text, creatorHandle: $0.creatorHandle, canBeEdited: $0.canBeEdited)
    }
    options.append(PollOptionSpec(id: UUID().uuidString, text: trimmed))
    let sent = try await withMessages(for: "polls") { api in
      try await api.updatePoll(
        PollUpdateRequest(
          chat: ChatIdentifier(chatGUID), rootGUID: MessageGUID(poll.guid),
          sessionID: sessionID, title: poll.title, creatorHandle: poll.creatorHandle,
          options: options))
    }
    let outcome = MessageSender.SendOutcome(
      backend: .privateAPI, messageGUID: sent.guid.rawValue,
      message: try await sentMessages.awaitSentMessage(guid: sent.guid.rawValue))
    return await sentMessages.finished(outcome, since: started, tempGUID: tempGUID)
  }

  /// Polls arrived with macOS 26; the Polls extension does not exist below it. What the
  /// helper reported wins over the version when it has reported; see `MessagesDoor.reported(_:)`.
  static func checkPollsSupported(majorVersion: Int, reported: Bool? = nil) throws {
    guard PrivateAPICapability.polls.isAvailable(onMajorVersion: majorVersion, reported: reported)
    else {
      throw InterfaceError.invalidRequest("Polls are only supported on macOS 26 and newer")
    }
  }
}
