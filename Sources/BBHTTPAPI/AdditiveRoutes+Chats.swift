//  AdditiveRoutes+Chats
//  Pinning, the typing read and the per-chat controls.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// Pinning a conversation. The helper has always been able to do this and the v1 surface
  /// server never exposed it, so it is additive by definition: a default table that
  /// carried it would no longer match.
  package static let chatPinning = RouteGroup(
    "Chat Pinning", prefix: "chat", requires: .chatDatabase, apiVersion: RouteTable.latestVersion,
    feature: .chatPinning,
    routes: [
      // LITERAL BEFORE PARAMETER. `pin` has to register ahead of `:guid/pin` or the
      // catch-all swallows it and a GET arrives with `guid = "pin"`. This is the ordering
      // rule the whole table depends on, and it bites hardest where a literal and a
      // parameter share a prefix.
      //
      // Reads the pinned list in DISPLAY ORDER, which is what makes it usable for syncing
      // pins between devices: pins render in this sequence, so a client that treats the
      // response as a set reshuffles the user's arrangement every time it syncs.
      .init(
        .get, "pin", .chatPinned, requires: .privateAPI, input: ChatPinnedInput.input,
        response: .chatPinned),
      .init(
        .post, ":guid/pin", .chatPin, scope: .chatsWrite, requires: .privateAPI,
        input: ChatPinInput.input, response: .chatPin),
      .init(
        .delete, ":guid/pin", .chatUnpin, scope: .chatsWrite, requires: .privateAPI,
        input: ChatUnpinInput.input, response: .chatUnpin),
    ])

  /// Reading whether the other side of a conversation is typing. The helper has always been
  /// able to answer, and the reference only ever let a client SET its own indicator
  /// (`POST`/`DELETE` on v1's `:guid/typing`), so the read is additive by definition.
  ///
  /// **Its own group because it is free.** It belongs to the typing-indicators capability,
  /// which the catalog declares free, and a group's tier is a floor a route cannot lower:
  /// beside the mute read in `chatControls` it would answer 402 to a client the capability
  /// report had just told it could read typing.
  package static let chatTyping = RouteGroup(
    "Chat Typing", prefix: "chat", requires: .chatDatabase, apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .get, ":guid/typing", .chatTypingStatus, requires: .privateAPI,
        response: .chatTypingStatus)
    ])

  /// Declining to share this account's contact card with a chat: Not Now on Messages' Share
  /// Name and Photo banner. v1 can only share (`POST :guid/share/contact`), so a client that
  /// asked `share/contact/status` had no way to answer no; the decline is additive.
  ///
  /// **Free, in its own group,** because sharing is: v1's half has always been served for
  /// nothing, and charging for the refusal would price the half of a choice that is not a
  /// feature.
  package static let chatContactSharing = RouteGroup(
    "Chat Contact Sharing", prefix: "chat", requires: .chatDatabase,
    apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .post, ":guid/share/contact/decline", .chatDeclineContactSharing, scope: .chatsWrite,
        requires: .privateAPI, input: ChatDeclineContactSharingInput.input,
        response: .chatDeclineContactSharing)
    ])

  /// Conversation controls the Node server never exposed: wallpaper, mute, filtering,
  /// clearing history. The measured surface behind them is `docs/PRIVATE_API_SURFACE.md`
  /// §1 (wallpaper), §2 (mute) and §3 (spam and filtering).
  ///
  /// Additive by definition: none of these paths exist in the reference table, so a
  /// default-configured server must not carry them.
  ///
  /// **The reads are not all Private-API reads.** `GET :guid/background` serves bytes
  /// Messages already cached on disk, exactly like `chat.groupIcon` in the v1 group, so it
  /// carries `attachments:read` and no `.privateAPI` requirement. Requiring the helper for
  /// it would make a conversation's wallpaper unreadable on a server that has the database
  /// and not SIP disabled, which is the common configuration.
  package static let chatControls = RouteGroup(
    "Chat Controls", prefix: "chat", requires: .chatDatabase, apiVersion: RouteTable.latestVersion,
    feature: .chatControls,
    routes: [
      // MORE SPECIFIC FIRST. `:guid/background/info` and `:guid/background` differ in
      // segment count so the router separates them either way: declaring the longer
      // one first keeps the group readable under the table's own rule rather than
      // relying on that.
      .init(
        .get, ":guid/background/info", .chatBackgroundInfo, scope: .attachmentsRead,
        response: .chatBackgroundInfo),
      // A download, not a change to the conversation, so `attachments:read` like the
      // rest of the background group, and the helper because only imagent can fetch it.
      .init(
        .post, ":guid/background/fetch", .chatFetchBackground,
        scope: .attachmentsRead, requires: .privateAPI, input: ChatFetchBackgroundInput.input,
        response: .chatFetchBackground),
      .init(
        .get, ":guid/background", .chatBackground, scope: .attachmentsRead,
        input: ChatBackgroundInput.input, response: .chatBackground),

      // Mute. The read carries the default scope, matching `chat.pinned`; the writes
      // carry `chats:write` like every other chat write.
      .init(.get, ":guid/mute", .chatMuteState, requires: .privateAPI, response: .chatMuteState),
      .init(
        .post, ":guid/mute", .chatMute, scope: .chatsWrite, requires: .privateAPI,
        input: ChatMuteInput.input, response: .chatMute),
      .init(
        .delete, ":guid/mute", .chatUnmute, scope: .chatsWrite, requires: .privateAPI,
        input: ChatUnmuteInput.input, response: .chatUnmute),

      // Filtering. `known`, `spam` and `junk` are three doors into the same state, and
      // `filter` is the read plus the way back out, including recovery from Junk.
      .init(
        .get, ":guid/filter", .chatFilterState, requires: .privateAPI, response: .chatFilterState),
      // What Messages' own transcript would present. A read, so the default scope, like
      // `:guid/filter` beside it.
      .init(
        .get, ":guid/presentation", .chatPresentationState, requires: .privateAPI,
        response: .chatPresentationState),
      .init(
        .post, ":guid/filter", .chatSetFilter,
        scope: .chatsWrite, requires: .privateAPI, input: ChatSetFilterInput.input,
        response: .chatSetFilter),
      .init(
        .post, ":guid/known", .chatMarkKnown,
        scope: .chatsWrite, requires: .privateAPI, input: ChatMarkKnownInput.input,
        response: .chatMarkKnown),
      .init(
        .post, ":guid/spam", .chatMarkSpam,
        scope: .chatsWrite, requires: .privateAPI, input: ChatMarkSpamInput.input,
        response: .chatMarkSpam),
      .init(
        .post, ":guid/junk", .chatReportJunk,
        scope: .chatsWrite, requires: .privateAPI, input: ChatReportJunkInput.input,
        response: .chatReportJunk),

      // Empties a conversation, keeping the conversation. Note where this ISN'T: the
      // v1 chat group has `DELETE :guid/:messageGuid`, which would match this path and
      // try to delete a message whose GUID is the literal string "messages".
      .init(
        .delete, ":guid/messages", .chatClearHistory,
        scope: .chatsWrite, requires: .privateAPI, input: ChatClearHistoryInput.input,
        response: .chatClearHistory),
    ]
  )
}
