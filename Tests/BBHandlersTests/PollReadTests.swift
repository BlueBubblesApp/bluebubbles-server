//  PollReadTests
//  `PollInterface.poll(guid:)`: a poll assembled from its thread in chat.db.
//
//  The thread seeded here has every shape the read handles: a root, two updates (the newer
//  one is the state), votes pointing at an update, the server's own vote, a participant who
//  voted twice, a vote that names no participant and is resolved through its handle row, and
//  a vote whose payload does not decode. Asked through the root, an update or a vote, the
//  answer is the same poll.
//
//  A second thread has the shapes Messages leaves once a poll has changed more than once: the
//  root rewritten to type 3 aimed at itself, an update REPLACED by a newer one and so
//  rewritten to type 3 aimed at the root (the votes cast against it still point at it), a
//  4001 (a vote Messages retyped when the same voter's next 4000 replaced it), the newest
//  update as type 2, and a cleared vote: a 4000 with an empty list, newer than a 4000 that
//  Messages has not retyped yet.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBIMessage
import BBInterfaces
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Reading a poll from its thread", .removingChatDBCopies)
struct PollReadTests {

  private static let root = "11111111-0000-0000-0000-0000000P0LL"
  private static let olderUpdate = "22222222-0000-0000-0000-00000000UPD1"
  private static let update = "22222222-0000-0000-0000-00000000UPD2"
  private static let ownVote = "33333333-0000-0000-0000-000000000V01"
  private static let firstVote = "33333333-0000-0000-0000-000000000V02"
  private static let secondVote = "33333333-0000-0000-0000-000000000V03"
  private static let anonymousVote = "33333333-0000-0000-0000-000000000V04"
  private static let brokenVote = "33333333-0000-0000-0000-000000000V05"
  private static let plain = "44444444-0000-0000-0000-0000000PLAIN"
  private static let rewrittenRoot = "55555555-0000-0000-0000-0000000P0LL"
  private static let rootVote = "55555555-0000-0000-0000-000000000V01"
  private static let replacedUpdate = "55555555-0000-0000-0000-00000000UPD1"
  private static let newestUpdate = "55555555-0000-0000-0000-00000000UPD2"
  private static let supersededVote = "55555555-0000-0000-0000-000000004001"
  private static let clearedVote = "55555555-0000-0000-0000-000000000V03"
  private static let replacingVote = "55555555-0000-0000-0000-000000000V02"
  private static let session = "6F1D2C3B-4A59-4687-9A0B-1C2D3E4F5061"
  private static let own = "someone@example.com"
  private static let voter = "+12025550143"
  private static let resolved = "+12025550144"
  private static let second: Int64 = 1_000_000_000

  private func interface() async throws -> MessageInterfaces {
    let path = try CommittedChatDB.copy()
    let queue = try DatabaseQueue(path: path.path)
    try await queue.write { db in
      try db.execute(sql: "UPDATE chat SET last_addressed_handle = ?", arguments: [Self.own])
      try db.execute(
        sql: "INSERT INTO handle (id, service) VALUES (?, 'iMessage')",
        arguments: [Self.resolved])
      let handleID = db.lastInsertedRowID
      func insert(
        _ guid: String, at seconds: Int64, fromMe: Bool = false, handle: Int64 = 0,
        type: Int = 0, target: String? = nil, payload: Data?
      ) throws {
        try db.execute(
          sql: """
            INSERT INTO message (guid, text, handle_id, service, date, is_from_me,
              balloon_bundle_id, payload_data, associated_message_guid,
              associated_message_type)
            VALUES (?, '', ?, 'iMessage', ?, ?, ?, ?, ?, ?)
            """,
          arguments: [
            guid, handle, seconds * Self.second, fromMe, PollsApp.balloonBundleID, payload,
            target, type,
          ])
      }
      try db.execute(
        sql: """
          INSERT INTO message (guid, text, handle_id, service, date, is_from_me)
          VALUES (?, 'BB test', 0, 'iMessage', 0, 1)
          """,
        arguments: [Self.plain])
      try insert(Self.root, at: 10, fromMe: true, payload: Self.definition(title: "Dinner?"))
      try insert(
        Self.olderUpdate, at: 20, type: 2, target: Self.root,
        payload: Self.definition(title: "Lunch?"))
      try insert(
        Self.update, at: 30, type: 2, target: Self.root,
        payload: Self.definition(title: "Supper?", extra: true))
      try insert(
        Self.ownVote, at: 40, fromMe: true, type: 4000, target: Self.update,
        payload: Self.vote(nil, ["A"]))
      try insert(
        Self.firstVote, at: 50, type: 4000, target: Self.update,
        payload: Self.vote(Self.voter, ["A"]))
      try insert(
        Self.secondVote, at: 60, type: 4000, target: Self.update,
        payload: Self.vote(Self.voter, ["B", "C"]))
      try insert(
        Self.anonymousVote, at: 45, handle: handleID, type: 4000, target: Self.update,
        payload: Self.vote(nil, ["C"]))
      try insert(
        Self.brokenVote, at: 70, type: 4000, target: Self.update, payload: Data("junk".utf8))

      try insert(
        Self.rewrittenRoot, at: 100, fromMe: true, type: 3, target: Self.rewrittenRoot,
        payload: Self.definition(title: ""))
      try insert(
        Self.rootVote, at: 110, handle: handleID, type: 4000, target: Self.rewrittenRoot,
        payload: Self.vote(Self.resolved, ["B"]))
      try insert(
        Self.replacedUpdate, at: 120, fromMe: true, type: 3, target: Self.rewrittenRoot,
        payload: Self.definition(title: "", extra: true))
      try insert(
        Self.supersededVote, at: 130, type: 4001, target: Self.replacedUpdate,
        payload: Self.vote(Self.voter, ["A", "C"]))
      try insert(
        Self.replacingVote, at: 131, type: 4000, target: Self.replacedUpdate,
        payload: Self.vote(Self.voter, ["C"]))
      try insert(
        Self.newestUpdate, at: 135, fromMe: true, type: 2, target: Self.rewrittenRoot,
        payload: Self.definition(title: "", extra: true))
      try insert(
        Self.clearedVote, at: 140, handle: handleID, type: 4000, target: Self.newestUpdate,
        payload: Self.vote(Self.resolved, []))
    }

    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    return MessageInterfaces(
      subscription: .unenforced, chatDatabase: ChatDatabase(database: database, profile: profile),
      serializer: MessageSerializer(),
      privateAPI: FailingPrivateAPI(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
      osMajorVersion: 26
    )
  }

  private static func archive(_ json: String) throws -> Data {
    let dictionary: NSDictionary = [
      "URL": NSURL(string: "data:," + Data(json.utf8).base64EncodedString())!,
      "an": PollsApp.appName,
      "sessionIdentifier": UUID(uuidString: session)! as NSUUID,
    ]
    return try NSKeyedArchiver.archivedData(
      withRootObject: dictionary, requiringSecureCoding: true)
  }

  private static func definition(title: String, extra: Bool = false) throws -> Data {
    let third =
      extra
      ? #",{"optionIdentifier":"C","text":"Sushi","creatorHandle":"+12025550143"}"# : ""
    return try archive(
      #"{"version":1,"item":{"title":""# + title
        + #"","creatorHandle":"someone@example.com","orderedPollOptions":["#
        + #"{"optionIdentifier":"A","text":"Pizza","canBeEdited":true},"#
        + #"{"optionIdentifier":"B","text":"Tacos"}"# + third + "]}}")
  }

  private static func vote(_ handle: String?, _ options: [String]) throws -> Data {
    let votes = options.map { option in
      let who = handle.map { #""participantHandle":""# + $0 + #"","# } ?? ""
      return "{" + who + #""voteOptionIdentifier":""# + option + #""}"#
    }
    return try archive(
      #"{"version":1,"item":{"votes":["# + votes.joined(separator: ",") + "]}}")
  }

  @Test(
    "The root, an update or a vote all resolve to the same poll, read from its newest state",
    arguments: [root, olderUpdate, update, ownVote, secondVote, anonymousVote])
  func assembled(asking guid: String) async throws {
    let poll = try await interface().polls.poll(guid: guid)

    #expect(poll.guid == Self.root)
    #expect(poll.latestStateGUID == Self.update)
    #expect(poll.title == "Supper?")
    #expect(poll.creatorHandle == Self.own)
    #expect(poll.sessionID == Self.session)
    #expect(poll.options.map(\.id) == ["A", "B", "C"])
    #expect(poll.options.map(\.text) == ["Pizza", "Tacos", "Sushi"])
    #expect(poll.options.map(\.canBeEdited) == [true, false, false])
    #expect(poll.options.map(\.creatorHandle) == [nil, nil, Self.voter])

    // One per voter, the newest, oldest first; the undecodable vote is skipped.
    #expect(poll.votes.map(\.guid) == [Self.ownVote, Self.anonymousVote, Self.secondVote])
    #expect(poll.votes.map(\.handle) == [Self.own, Self.resolved, Self.voter])
    #expect(poll.votes.map(\.optionIDs) == [["A"], ["C"], ["B", "C"]])
    let epoch2001: Int64 = 978_307_200_000
    #expect(poll.votes.map(\.dateMilliseconds) == [40, 45, 60].map { epoch2001 + $0 * 1000 })
  }

  @Test(
    "Votes on a replaced update count, a 4001 does not, and a cleared vote is empty",
    arguments: [
      rewrittenRoot, rootVote, replacedUpdate, supersededVote, replacingVote, newestUpdate,
      clearedVote,
    ])
  func replacedStates(asking guid: String) async throws {
    let poll = try await interface().polls.poll(guid: guid)

    #expect(poll.guid == Self.rewrittenRoot)
    #expect(poll.latestStateGUID == Self.newestUpdate)
    #expect(poll.options.map(\.id) == ["A", "B", "C"])
    // `replacingVote` is found only through the type-3 update it points at. The 4001 is the
    // vote that 4000 replaced, so it is not tallied. The voter who
    // cast `rootVote` later cleared it: their newest 4000 is empty, names nobody, and is
    // attributed through its handle row, and it is what counts.
    #expect(poll.votes.map(\.guid) == [Self.replacingVote, Self.clearedVote])
    #expect(poll.votes.map(\.optionIDs) == [["C"], []])
  }

  @Test("A message that is not a poll is refused")
  func notAPoll() async throws {
    let message = try await interface()
    await #expect(throws: InterfaceError.invalidRequest("\(Self.plain) is not a poll")) {
      _ = try await message.polls.poll(guid: Self.plain)
    }
  }
}
