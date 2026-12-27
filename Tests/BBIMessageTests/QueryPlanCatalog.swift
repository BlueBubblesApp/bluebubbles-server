//  QueryPlanCatalog
//  Every chat.db read, as the code calls it, for `QueryPlanTests` to plan.
//
//  One entry per reader method at least, keyed by its type, name and first argument label as
//  `QueryPlanTests.everyReaderMethodIsPlanned` reads them out of the source, and more where a
//  method renders differently by its arguments: `MessageReads.messages(_:)` is a dozen
//  statements depending on the query, and each shape that plans differently is its own entry.
//
//  A `Walk` is a read of every entry of a table that grows with the user's history, admitted for a
//  reason that has to hold on a history of hundreds of thousands of messages on a spinning disk.
//  The acceptable ones stop early (the newest page read down an index and cut off at the limit),
//  are answered once and cached, or are what the question means (a count of every message). An
//  entry with no walks must seek.

import BBIMessageModel
import Foundation

@testable import BBIMessage

/// One read and what its plan may do.
struct PlannedRead: Sendable, CustomStringConvertible {
  /// The reader method as `QueryPlanTests.readerMethods` names it: the reader's type, its
  /// name, and its first argument label, such as "ChatReads.chats(forHandleRowID:)".
  let method: String
  /// What distinguishes this entry from the method's others; empty for the only one.
  let shape: String
  /// The tables it may read end to end, each with the reason that is acceptable.
  let walks: [Walk]
  /// False for a read that runs no SELECT (the commit counter is a PRAGMA).
  let queries: Bool
  /// True for a Send Later read, which only a schema with its columns can answer: the
  /// interface refuses on Sonoma before asking (`SendLaterInterface`).
  let needsSendLater: Bool
  /// True for a read that windows on `date_edited` or `date_retracted`, which only a schema
  /// with edit and unsend has (Ventura and later, so every release the server runs on). The
  /// pre-Ventura schemas in `Profile.all` skip it.
  let needsEdits: Bool
  let read: @Sendable (ChatDatabase) async throws -> Void

  init(
    _ method: String, _ shape: String = "", walks: [Walk] = [], queries: Bool = true,
    needsSendLater: Bool = false, needsEdits: Bool = false,
    read: @escaping @Sendable (ChatDatabase) async throws -> Void
  ) {
    self.method = method
    self.shape = shape
    self.walks = walks
    self.queries = queries
    self.needsSendLater = needsSendLater
    self.needsEdits = needsEdits
    self.read = read
  }

  var description: String { shape.isEmpty ? method : "\(method) [\(shape)]" }
}

/// A table read end to end, and why that is acceptable for this read.
struct Walk: Sendable {
  let table: String
  let because: String

  /// The newest (or oldest) page, read down `message_idx_date` and stopped at the limit.
  ///
  /// Cheap when the condition is common, which is the case these are admitted for. A rare
  /// one walks the whole index before it fills the page, and that is the cost of a
  /// condition no index Apple ships can answer.
  static func datePage(_ condition: String) -> Walk {
    Walk(
      table: "message",
      because: "the page is read down message_idx_date and stops at the limit; \(condition)")
  }
}

enum QueryPlanCatalog {

  // Identities the committed fixtures seed (`Tools/chatdb-fixtures/generate.py`).
  static let group = "iMessage;+;chat000000000000000001"
  static let direct = "iMessage;-;+12025550143"
  static let address = "+12025550143"
  static let messageGUID = "11111111-0000-0000-0000-000000000001"
  static let attachmentGUID = "22222222-0000-0000-0000-000000000001"

  static let end = Date(timeIntervalSince1970: 1_800_000_000)
  static let start = end.addingTimeInterval(-30 * 86_400)

  static let all: [PlannedRead] =
    messageReads + chatReads + handleReads + attachmentReads + countReads + activityReads
    + appBalloonReads + changeFeed + searchFeed

  /// A `messages(_:)` entry.
  private static func listing(
    _ shape: String, walks: [Walk] = [], needsEdits: Bool = false, _ query: MessageQuery
  ) -> PlannedRead {
    PlannedRead("MessageReads.messages(_:)", shape, walks: walks, needsEdits: needsEdits) {
      _ = try await $0.messageReads.messages(query)
    }
  }

  static let messageReads: [PlannedRead] = [
    listing(
      "newest page", walks: [.datePage("with no condition, the first page is the answer")],
      MessageQuery()),
    listing("a date window, oldest first", MessageQuery(after: start, ascending: true)),
    listing("a date window", MessageQuery(after: start, before: end)),
    listing("one chat", MessageQuery(chatGUID: group)),
    listing("one chat, a window", MessageQuery(chatGUID: group, after: start, ascending: true)),
    listing("one chat, a later page", MessageQuery(chatGUID: direct, limit: 25, offset: 50)),
    listing(
      "messages in a chat",
      walks: [.datePage("nearly every message is in a chat")],
      MessageQuery(requiresChat: true)),
    listing(
      "sent by me", walks: [.datePage("about half of all messages are")],
      MessageQuery(onlyFromMe: true)),
    listing(
      "delivered in a window",
      walks: [.datePage("receipt dates have no index, and a receipt follows its send")],
      MessageQuery(after: start, dateField: .delivered)),
    listing(
      "updated in a window",
      walks: [.datePage("receipt dates have no index, and a receipt follows its send")],
      MessageQuery(after: start, dateField: .updated)),
    listing(
      "edited in a window, one chat", needsEdits: true,
      MessageQuery(chatGUID: group, after: start, dateField: .edited)
    ),
    listing("a ROWID floor", MessageQuery(minRowID: 100)),
    listing("where ROWID >", MessageQuery(filters: [.rowIDGreaterThan(5)])),
    listing(
      "where text LIKE",
      walks: [
        .datePage("no index answers a substring; the search index is the fix (docs/SEARCH.md)")
      ],
      MessageQuery(filters: [.textLike("%example%")])),
    listing("where guid IN", MessageQuery(filters: [.guidIn([messageGUID])])),
    listing(
      "where not associated", walks: [.datePage("most messages are not reactions")],
      MessageQuery(filters: [.notAssociated])),
    listing("where chat.guid =", MessageQuery(filters: [.chatGUID(group)])),
    listing(
      "where chat.guid = (two)",
      walks: [.datePage("two chat filters stay filters, ANDed as written; no client sends it")],
      MessageQuery(filters: [.chatGUID(group), .chatGUID(direct)])),
    listing("where handle.id =", MessageQuery(filters: [.handleAddress(address)])),
    listing(
      "where is_from_me =", walks: [.datePage("about half of all messages are")],
      MessageQuery(filters: [.isFromMe(true)])),
    // What `get_recent_messages` runs: every chat, a window from `since`, reactions left out.
    listing(
      "recent, every chat",
      MessageQuery(after: start, requiresChat: true, filters: [.notAssociated])),
    listing(
      "recent and unread, every chat",
      MessageQuery(after: start, requiresChat: true, filters: [.notAssociated, .unreadIncoming])),
    listing(
      "recent, a token's chats",
      MessageQuery(
        after: start, requiresChat: true,
        filters: [.notAssociated, .inChats(["iMessage;-;someone@example.com"])])),
    // What `search_messages` runs for a token limited to some chats.
    listing(
      "where text LIKE, a token's chats",
      walks: [
        .datePage("a token's chats that hold most of the history fill it, and fewer are merged")
      ],
      MessageQuery(
        requiresChat: true,
        filters: [.notAssociated, .inChats([group, direct]), .textContains("example")])),
    // What `search_messages` runs without words: by who sent it, and by what it carries.
    listing("sent by", MessageQuery(requiresChat: true, filters: [.sentBy([address])])),
    listing(
      "carrying a link", walks: [.datePage("links are common enough to fill a small page")],
      MessageQuery(requiresChat: true, filters: [.carries(.link)])),
    listing(
      "carrying an image", MessageQuery(requiresChat: true, filters: [.carries(.image)])),
    listing(
      "carrying a file", MessageQuery(requiresChat: true, filters: [.carries(.file)])),
    PlannedRead("MessageReads.lastMessages(forChatRowIDs:)") {
      _ = try await $0.messageReads.lastMessages(forChatRowIDs: [1, 2, 3])
    },
    PlannedRead("MessageReads.messages(rowIDs:)") {
      _ = try await $0.messageReads.messages(rowIDs: [1, 2])
    },
    PlannedRead(
      "MessageReads.pendingScheduledMessages(chatGUID:)", "every chat",
      needsSendLater: true
    ) { _ = try await $0.messageReads.pendingScheduledMessages() },
    PlannedRead(
      "MessageReads.pendingScheduledMessages(chatGUID:)", "one chat",
      needsSendLater: true
    ) { _ = try await $0.messageReads.pendingScheduledMessages(chatGUID: group) },
    PlannedRead("MessageReads.messages(associatedWith:)") {
      _ = try await $0.messageReads.messages(associatedWith: [messageGUID])
    },
    PlannedRead("MessageReads.message(guid:)") {
      _ = try await $0.messageReads.message(guid: messageGUID)
    },
  ]

  static let chatReads: [PlannedRead] = [
    PlannedRead("ChatReads.chats(guid:)", "by ROWID") { _ = try await $0.chatReads.chats() },
    PlannedRead("ChatReads.chats(guid:)", "by last message") {
      _ = try await $0.chatReads.chats(order: .byLastMessage)
    },
    PlannedRead("ChatReads.chats(guid:)", "by last message, unarchived") {
      _ = try await $0.chatReads.chats(archived: .excluded, order: .byLastMessage)
    },
    PlannedRead("ChatReads.chats(guid:)", "one chat") {
      _ = try await $0.chatReads.chats(guid: group)
    },
    PlannedRead("ChatReads.participants(chatGUID:)") {
      _ = try await $0.chatReads.participants(chatGUID: group)
    },
    PlannedRead("ChatReads.participants(forChatRowIDs:)") {
      _ = try await $0.chatReads.participants(forChatRowIDs: [1, 2])
    },
    PlannedRead("ChatReads.ownAddress()") { _ = try await $0.chatReads.ownAddress() },
    PlannedRead("ChatReads.chatRowIDsWithSelf()") {
      _ = try await $0.chatReads.chatRowIDsWithSelf()
    },
    PlannedRead("ChatReads.unanswered(_:)", "every chat") {
      _ = try await $0.chatReads.unanswered(
        UnansweredQuery(waitingOn: .me, since: start, before: Date(), excluding: [1], limit: 10))
    },
    PlannedRead("ChatReads.unanswered(_:)", "a token's chats, groups too") {
      _ = try await $0.chatReads.unanswered(
        UnansweredQuery(
          waitingOn: .them, since: start, before: Date(), includeGroups: true,
          chats: [group, direct], limit: 10))
    },
    PlannedRead("ChatReads.chats(matchingParticipants:)") {
      _ = try await $0.chatReads.chats(matchingParticipants: [address], normalize: { $0 })
    },
    PlannedRead("ChatReads.chats(forHandleRowID:)") {
      _ = try await $0.chatReads.chats(forHandleRowID: 1)
    },
    PlannedRead("ChatReads.chats(forHandleRowIDs:)") {
      _ = try await $0.chatReads.chats(forHandleRowIDs: [1, 2])
    },
    PlannedRead("ChatReads.chats(forMessageGUID:)") {
      _ = try await $0.chatReads.chats(forMessageGUID: messageGUID)
    },
    PlannedRead("ChatReads.chat(guid:)") { _ = try await $0.chatReads.chat(guid: group) },
    PlannedRead("ChatReads.rowIDs(ofChats:)") {
      _ = try await $0.chatReads.rowIDs(ofChats: [group, direct])
    },
    PlannedRead("ChatReads.iMessageAccount()") { _ = try await $0.chatReads.iMessageAccount() },
    PlannedRead("ChatReads.chats(rowIDs:)") {
      _ = try await $0.chatReads.chats(rowIDs: [1, 2])
    },
    PlannedRead("ChatReads.chats(forMessageGUIDs:)") {
      _ = try await $0.chatReads.chats(forMessageGUIDs: [messageGUID])
    },
  ]

  static let handleReads: [PlannedRead] = [
    PlannedRead("HandleReads.handles(limit:)") { _ = try await $0.handleReads.handles() },
    PlannedRead("HandleReads.handle(address:)") {
      _ = try await $0.handleReads.handle(address: address)
    },
    PlannedRead("HandleReads.handle(rowID:)") { _ = try await $0.handleReads.handle(rowID: 1) },
    PlannedRead("HandleReads.handles(rowIDs:)") {
      _ = try await $0.handleReads.handles(rowIDs: [1, 2])
    },
  ]

  static let attachmentReads: [PlannedRead] = [
    PlannedRead("AttachmentReads.attachments(forMessageGUID:)") {
      _ = try await $0.attachmentReads.attachments(forMessageGUID: messageGUID)
    },
    PlannedRead("AttachmentReads.attachment(guid:)") {
      _ = try await $0.attachmentReads.attachment(guid: attachmentGUID)
    },
    PlannedRead("AttachmentReads.attachments(forMessageGUIDs:)") {
      _ = try await $0.attachmentReads.attachments(forMessageGUIDs: [messageGUID])
    },
    PlannedRead("AttachmentReads.attachmentInAChat(guid:)") {
      _ = try await $0.attachmentReads.attachmentInAChat(guid: attachmentGUID)
    },
    PlannedRead("AttachmentReads.chatRowIDs(carryingAttachment:)") {
      _ = try await $0.attachmentReads.chatRowIDs(carryingAttachment: attachmentGUID)
    },
  ]

  /// Counts of everything are walks by definition. Each is the narrowest index SQLite can
  /// find, and `messageCount` and `updatedMessageCount` are cached against the commit
  /// counter, so a quiet Mac pays once.
  private static let countsEveryMessage = Walk(
    table: "message",
    because: "counting every message reads every entry of the narrowest index; cached by commit")

  static let countReads: [PlannedRead] = [
    PlannedRead("CountReads.messageCount(_:)", "every message", walks: [countsEveryMessage]) {
      _ = try await $0.countReads.messageCount()
    },
    PlannedRead("CountReads.messageCount(_:)", "one chat") {
      _ = try await $0.countReads.messageCount(MessageQuery(chatGUID: group))
    },
    PlannedRead("CountReads.messageCount(_:)", "one chat, a window") {
      _ = try await $0.countReads.messageCount(MessageQuery(chatGUID: group, after: start))
    },
    PlannedRead("CountReads.messageCount(_:)", "a window") {
      _ = try await $0.countReads.messageCount(MessageQuery(after: start))
    },
    PlannedRead("CountReads.messageCount(_:)", "sent by me") {
      _ = try await $0.countReads.messageCount(MessageQuery(onlyFromMe: true))
    },
    PlannedRead("CountReads.messageCount(_:)", "a ROWID range") {
      _ = try await $0.countReads.messageCount(MessageQuery(minRowID: 1, maxRowID: 100))
    },
    PlannedRead(
      "CountReads.updatedMessageCount(_:)",
      walks: [
        Walk(
          table: "message",
          because: "receipt dates have no index and a receipt has no lower bound on its send "
            + "date, so every row is read; the reference's count is the same, and it is cached "
            + "by commit")
      ]
    ) { _ = try await $0.countReads.updatedMessageCount(MessageQuery(after: start)) },
    PlannedRead("CountReads.chatCountsByService(archived:)") {
      _ = try await $0.countReads.chatCountsByService()
    },
    PlannedRead("CountReads.chatCount(archived:)") { _ = try await $0.countReads.chatCount() },
    PlannedRead("CountReads.handleCount()") { _ = try await $0.countReads.handleCount() },
    PlannedRead(
      "CountReads.mediaCounts(chatGUID:)", "every attachment",
      walks: [
        Walk(
          table: "attachment",
          because: "the statistic is a count of every attachment by type, which no index holds")
      ]
    ) { _ = try await $0.countReads.mediaCounts() },
    PlannedRead("CountReads.mediaCounts(chatGUID:)", "one chat") {
      _ = try await $0.countReads.mediaCounts(chatGUID: group)
    },
    PlannedRead(
      "CountReads.mediaCountsByChat()",
      walks: [
        Walk(
          table: "message_attachment_join",
          because: "the statistic is every attachment counted by chat and type")
      ]
    ) { _ = try await $0.countReads.mediaCountsByChat() },
    PlannedRead(
      "CountReads.attachmentCount()",
      walks: [
        Walk(table: "attachment", because: "counting every attachment reads the narrowest index")
      ]
    ) { _ = try await $0.countReads.attachmentCount() },
  ]

  static let activityReads: [PlannedRead] = [
    PlannedRead("ActivityReads.messageActivity(days:)") {
      _ = try await $0.activityReads.messageActivity(
        days: [.init(start: start, end: end, utcOffset: 0)])
    },
    PlannedRead("ActivityReads.busiestChats(from:)") {
      _ = try await $0.activityReads.busiestChats(from: start, to: end, limit: 10)
    },
    PlannedRead("ActivityReads.newChats(from:)") {
      _ = try await $0.activityReads.newChats(from: start, to: end, limit: 10)
    },
  ]

  static let appBalloonReads: [PlannedRead] = [
    PlannedRead(
      "AppBalloonReads.balloonIcon(bundleID:)",
      walks: [
        Walk(
          table: "message",
          because: "no index on balloon_bundle_id; read newest first and stopped at five, and "
            + "an answer, a miss included, is cached for an hour")
      ]
    ) { _ = try await $0.appBalloonReads.balloonIcon(bundleID: "com.example.app") },
    PlannedRead("AppBalloonReads.appSessionOrigin(chatGUID:)") {
      _ = try await $0.appBalloonReads.appSessionOrigin(
        chatGUID: group, bundleID: "com.example.app", sessionID: UUID())
    },
  ]

  static let changeFeed: [PlannedRead] = [
    PlannedRead("ChangeFeed.changeToken()", "change feed", queries: false) {
      _ = try await $0.changeFeed.changeToken()
    },
    PlannedRead("ChangeFeed.maximumMessageRowID()", "change feed") {
      _ = try await $0.changeFeed.maximumMessageRowID()
    },
    PlannedRead("ChangeFeed.messageFingerprints(after:)") {
      _ = try await $0.changeFeed.messageFingerprints(after: start)
    },
    PlannedRead("ChangeFeed.messageFingerprints(afterRowID:)") {
      _ = try await $0.changeFeed.messageFingerprints(afterRowID: 1)
    },
    PlannedRead("ChangeFeed.chatReadMarks(readAfter:)") {
      _ = try await $0.changeFeed.chatReadMarks(readAfter: start)
    },
    PlannedRead("ChangeFeed.messageRowIDsWithChat(among:)") {
      _ = try await $0.changeFeed.messageRowIDsWithChat(among: [1, 2])
    },
    PlannedRead("ChangeFeed.existingMessages(among:)") {
      _ = try await $0.changeFeed.existingMessages(among: [messageGUID])
    },
    PlannedRead("ChangeFeed.chatRowIDs(forMessages:)") {
      _ = try await $0.changeFeed.chatRowIDs(forMessages: [1, 2])
    },
    PlannedRead("ChangeFeed.messages(rowIDs:)", "change feed") {
      _ = try await $0.changeFeed.messages(rowIDs: [1, 2])
    },
  ]

  static let searchFeed: [PlannedRead] = [
    PlannedRead("SearchFeed.changeToken()", "search feed", queries: false) {
      _ = try await $0.searchFeed.changeToken()
    },
    PlannedRead("SearchFeed.maximumMessageRowID()", "search feed") {
      _ = try await $0.searchFeed.maximumMessageRowID()
    },
    PlannedRead("SearchFeed.searchableText(afterRowID:)") {
      _ = try await $0.searchFeed.searchableText(afterRowID: 0)
    },
    PlannedRead("SearchFeed.searchableText(rowIDs:)") {
      _ = try await $0.searchFeed.searchableText(rowIDs: [1, 2])
    },
    PlannedRead("SearchFeed.messageRowIDs(from:)") {
      _ = try await $0.searchFeed.messageRowIDs(from: 1, through: 100)
    },
    PlannedRead("SearchFeed.messageGUID(rowID:)") {
      _ = try await $0.searchFeed.messageGUID(rowID: 1)
    },
    PlannedRead(
      "SearchFeed.oldestMessageIdentity()",
      walks: [
        Walk(
          table: "message",
          because: "ORDER BY ROWID LIMIT 1 reads the first row of the table's own b-tree")
      ]
    ) { _ = try await $0.searchFeed.oldestMessageIdentity() },
  ]
}

extension PlannedRead {
  /// Whether this database's schema can answer the read.
  func applies(to repository: ChatDatabase) -> Bool {
    (!needsSendLater || repository.messageReads.supportsScheduledMessages)
      && (!needsEdits || repository.profile.supportsEditedMessages)
  }
}
