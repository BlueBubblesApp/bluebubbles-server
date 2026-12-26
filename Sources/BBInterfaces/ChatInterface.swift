//  ChatInterface
//  Chat operations, independent of how they were asked for.
//
//  See `MessageReader` for why this layer exists.

import BBAppleScript
import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBLicenseModel
import BBPrivateAPI
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import BBShortcuts
import Foundation
import Logging

package struct ChatInterface: MessagesBackedInterface {

  /// The chat.db readers this interface asks, one per question.
  let chatReads: ChatReads
  let messageReads: MessageReads
  let handleReads: HandleReads
  let attachmentReads: AttachmentReads
  let countReads: CountReads
  let serializer: MessageSerializer
  /// The roles this interface calls, and no more.
  ///
  /// `MessageMutation` is in the list for `deleteMessage` alone: clearing one message out
  /// of a conversation is a chat operation to a caller and a message operation to Messages.
  package typealias Helper = any PrivateAPIConnection & ChatAdministration & ChatMuting
    & ChatFiltering & ChatPresence & MessageMutation

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  /// Where a group photo is copied so sandboxed Messages.app can read it; see `AttachmentStaging`.
  let staging: AttachmentStaging
  /// The one-to-one creation path. Not optional: it needs no install and no permission
  /// beyond the Automation grant sending already requires, so there is no configuration in
  /// which it is absent.
  let appleScript: AppleScriptMessageSender
  /// The group creation path, when the user has set it up. Nil when the feature is not
  /// available at all: an app build without it, or a test that does not exercise it.
  let shortcuts: GroupChatShortcutManager?
  /// Shared with the sender, so "the same address" means the same thing on both sides of a
  /// create-then-look-up round trip. Two formatters with different default regions would
  /// resolve `+1…` and a local number differently and the lookup would silently miss.
  let addressFormatter: AddressFormatter
  let logger: Logger
  /// Which macOS this is, for the capability gates in `+Administration`.
  ///
  /// A stored property rather than a call to `ProcessInfo` at the point of use, for the same
  /// reason `MessageSender` has one: a gate that reads the real OS is a gate no test on
  /// this machine can exercise for any release but this one, and a version gate that has
  /// only ever run on the release it permits is not a gate anybody has checked.
  let osMajorVersion: Int
  /// The message read path, for a chat's messages and for matching a create's message back.
  ///
  /// Held, not built per call: a `MessageReader` carries the attachment-metadata cache,
  /// and one built per call starts that cache empty every time, so every chat-scoped read
  /// re-probed every attachment off disk. The composition root passes the bundle's own, so
  /// the chat routes and the message routes share one cache.
  let messageReader: MessageReader
  /// The wait for the message a create sent, read through `messageReader`.
  let sentMessages: SentMessages
  /// Where `markUnread` announces itself. Nil in a test that does not look; the composition
  /// root always passes the server's bus, and `EventDeliveryWiringTests` drives that.
  let events: EventBus?

  package init(
    subscription: SubscriptionGate,
    chatDatabase: ChatDatabase,
    serializer: MessageSerializer,
    messages: MessageReader? = nil,
    privateAPI: Helper? = nil,
    staging: AttachmentStaging = .messages,
    appleScript: AppleScriptMessageSender,
    shortcuts: GroupChatShortcutManager? = nil,
    addressFormatter: AddressFormatter = .shared,
    logger: Logger = Logger(label: "bluebubbles.interface.chat"),
    osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    events: EventBus? = nil
  ) {
    self.subscription = subscription
    self.chatReads = chatDatabase.chatReads
    self.messageReads = chatDatabase.messageReads
    self.handleReads = chatDatabase.handleReads
    self.attachmentReads = chatDatabase.attachmentReads
    self.countReads = chatDatabase.countReads
    self.serializer = serializer
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.staging = staging
    self.appleScript = appleScript
    self.shortcuts = shortcuts
    self.addressFormatter = addressFormatter
    self.logger = logger
    self.osMajorVersion = osMajorVersion
    self.events = events
    let reader = messages ?? MessageReader(chatDatabase: chatDatabase, serializer: serializer)
    self.messageReader = reader
    self.sentMessages = SentMessages(reader: reader, events: events, logger: logger)
  }

  // MARK: - The query, and what a picker needs

  package struct Query: Sendable {
    /// Filter to one chat, matched by `ChatGUID.matchPlan()`.
    ///
    /// The reference reads `body.guid` and applies it; this server parsed the body and had
    /// nowhere to put it, so a client filtering by GUID was handed up to a thousand chats
    /// with a 200, participants hydrated for each, and a `total` counting the whole
    /// database. The client cannot tell: the shape is right and the status is right.
    package var guid: String?
    package var limit: Int
    package var offset: Int
    package var archived: ArchivedChats
    package var withParticipants: Bool
    package var withLastMessage: Bool
    package var order: ChatOrder

    package init(
      guid: String? = nil,
      limit: Int = 1000,
      offset: Int = 0,
      archived: ArchivedChats = .included,
      withParticipants: Bool = true,
      withLastMessage: Bool = false,
      order: ChatOrder = .byRowID
    ) {
      self.guid = guid.flatMap { $0.isEmpty ? nil : $0 }
      // Clamped, like every paged route here; see `Page`. The reference's chat validator rule
      // is `limit: numeric|min:1|max:1000`, and unclamped, `{"limit": -1}` returned every
      // chat in the database and then hydrated participants for each one.
      let page = Page(limit: limit, offset: offset)
      self.limit = page.limit
      self.offset = page.offset
      self.archived = archived
      self.withParticipants = withParticipants
      self.withLastMessage = withLastMessage
      self.order = order
    }

    /// The window this query serves, for the listing's metadata.
    package var page: Page { Page(limit: limit, offset: offset) }

    /// The body of `POST chat/query`, read through `ChatQueryInput`.
    package static func parse(_ body: JSONValue) throws -> Query {
      let values = RequestValues(body)
      let relations = RequestedRelations(try values.read(ChatQueryInput.with)).names

      // BOTH spellings, because the reference accepts both:
      // `arrayHasOne(withQuery, ["lastmessage", "last-message"])`.
      // Matched exactly rather than by `contains`, which read `last-message` as neither.
      let wantsLastMessage = relations.contains { $0 == "lastmessage" || $0 == "last-message" }

      // `sort` is FORCED when the last message was asked for and no sort was given, which
      // is what the reference does in two places, its router and its chat interface. Without
      // it a conversation list came back in ROWID order there and last-message order here:
      // the same request, a different order. An EMPTY sort is no sort: the reference tests
      // `isEmpty`, and the validator lets `""` through as falsy.
      let sort = try values.read(ChatQueryInput.sort).map { $0.lowercased() }.flatMap {
        $0.isEmpty ? nil : $0
      }

      return Query(
        guid: try values.read(ChatQueryInput.guid),
        // `Number.parseInt`, defaulting to 1000.
        limit: try values.read(ChatQueryInput.limit) ?? 1000,
        offset: try values.read(ChatQueryInput.offset) ?? 0,
        // `false` only when explicitly asked; the default includes archived chats.
        archived: ArchivedChats(
          including: try values.read(ChatQueryInput.includeArchived) ?? true),
        // UNCONDITIONAL, and `with` is not consulted: the reference reads `with` for the
        // last message alone and answers every chat with its participants.
        //
        // Gated on `with`, participants default to true only while `with` is EMPTY and
        // invert the moment a client asks for anything. The full sync asks for
        // `["lastMessage"]`, so it would get `participants: []` on every chat — and the
        // client's full sync reads an empty participant list as "this chat is not real" and
        // SOFT-DELETES it. A fresh sync would remove every conversation it had just been
        // handed.
        //
        // `GET /chat/:guid` genuinely does gate participants on `with`; that asymmetry is
        // the reference's and is pinned by `ChatQueryParticipantsTests`.
        withParticipants: true,
        withLastMessage: wantsLastMessage,
        order: sort == "lastmessage" || (wantsLastMessage && sort == nil)
          ? .byLastMessage : .byRowID
      )
    }
  }

  /// Just enough of a chat to offer it in a picker.
  ///
  /// Three fields against a whole `ChatRow`, and no last-message load. `query` already
  /// returns `ChatProjection` values and serializes nothing unless asked, so this exists for
  /// the narrowness alone.
  ///
  /// A caller that wants more should use `query` directly rather than growing this type;
  /// growing it is how this layer ends up with a second, parallel set of chat types.
  package struct ChatSummary: Sendable, Identifiable {
    package let guid: String
    package let displayName: String?
    /// The addresses the chat is with.
    package let participants: [String]
    /// Whether this is the account's chat with itself.
    package let isWithSelf: Bool
    package var id: String { guid }

    package init(
      guid: String, displayName: String?, participants: [String], isWithSelf: Bool = false
    ) {
      self.guid = guid
      self.displayName = displayName
      self.participants = participants
      self.isWithSelf = isWithSelf
    }
  }
}
