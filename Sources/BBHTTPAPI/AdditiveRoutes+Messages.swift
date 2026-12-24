//  AdditiveRoutes+Messages
//  Messages in iCloud, Send Later, iMessage apps, polls and stickers on a bubble.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// Messages in iCloud: read its state, or ask for a sync now.
  ///
  /// The request is what Messages > Settings > iMessage > Sync Now does, made through the
  /// helper rather than by driving that window, so it works on a Mac with nobody at it,
  /// which is the Mac it is for: one whose `chat.db` stopped catching up after a restart or
  /// a long sleep. The reference has no such route, so it is additive.
  ///
  /// `messages:write` for the request, not `server:admin`: it changes no setting, and a
  /// client that can send a message can already make Messages talk to iCloud.
  package static let cloudSync = RouteGroup(
    "iCloud Sync", prefix: "icloud", apiVersion: RouteTable.latestVersion,
    routes: [
      .init(
        .get, "sync", .icloudSyncState, scope: .messagesRead, requires: .privateAPI,
        response: .icloudSyncState, message: "Successfully fetched iCloud sync state!"),
      .init(
        .post, "sync", .icloudStartSync, scope: .messagesWrite, requires: .privateAPI,
        input: IcloudStartSyncInput.input,
        response: .icloudStartSync, message: "Successfully requested an iCloud sync!"),
    ])

  /// Apple's own "Send Later", which the Node server never had: its `/message/schedule`
  /// routes are this SERVER's timer, which holds the message and sends it when the Mac is
  /// awake and the server is running. This is the other thing: the message goes to Apple
  /// scheduled, and iMessage delivers it whether or not this Mac is on.
  ///
  /// Under `message/` with the literal ahead of any `:guid`, per the ordering rule.
  ///
  /// **Every route behind `.sendLater`**, the read included: a Mac below Sequoia can neither
  /// schedule a message nor read one (the columns are not in its `chat.db`), and cancel, edit
  /// and send-now act on a message that cannot exist there. The reference has no Send Later
  /// routes at all (its route table has only the server-timer `schedule` routes), so the
  /// gate is decided by what this server can do, not by a shipped response.
  package static let sendLater = RouteGroup(
    "Send Later", prefix: "message", requires: .chatDatabase, requiring: [.sendLater],
    apiVersion: RouteTable.latestVersion,
    feature: .sendLater,
    routes: [
      .init(
        .post, "send-later", .messageSendLater, scope: .messagesWrite, requires: .privateAPI,
        input: MessageSendLaterInput.input, response: .messageSendLater,
        message: "Message scheduled!"),
      // Pending ones, from chat.db; no helper needed to read them.
      .init(
        .get, "send-later", .messagePendingScheduled, input: MessagePendingScheduledInput.input,
        response: .messagePendingScheduled, message: "Successfully fetched scheduled messages!"),
      // The longer path first, so `:guid` cannot swallow `send-now`.
      .init(
        .post, "send-later/:guid/send-now", .messageSendScheduledNow, scope: .messagesWrite,
        requires: .privateAPI, input: MessageSendScheduledNowInput.input,
        response: .messageSendScheduledNow, message: "Message sent!"),
      .init(
        .put, "send-later/:guid", .messageReschedule, scope: .messagesWrite,
        requires: .privateAPI, input: MessageRescheduleInput.input,
        response: .messageReschedule, message: "Scheduled message updated!"),
      .init(
        .delete, "send-later/:guid", .messageCancelScheduled, scope: .messagesWrite,
        requires: .privateAPI, input: MessageCancelScheduledInput.input,
        response: .messageCancelScheduled, message: "Scheduled message canceled!"),
    ])

  /// iMessage-app balloons: read any app's payload, send one back. Game Pigeon is the
  /// motivating case (`docs/GAME_PIGEON.md`), but nothing here is specific to it beyond the
  /// one convenience route that does its scramble.
  ///
  /// The server does not model games. `app/:guid` hands back the payload; `game-pigeon`
  /// takes fields and sends them. What a field means is the client's business.
  package static let appMessages = RouteGroup(
    "App Messages", prefix: "message", requires: .chatDatabase,
    apiVersion: RouteTable.latestVersion,
    feature: .appMessages,
    routes: [
      .init(
        .get, "app/:guid", .messageAppPayload, response: .messageAppPayload,
        message: "Successfully fetched app message!"),
      .init(
        .post, "app", .messageSendApp, scope: .messagesWrite, requires: .privateAPI,
        input: MessageSendAppInput.input,
        response: .messageSendApp, message: "App message sent!"),
      .init(
        .post, "game-pigeon", .messageSendGamePigeon, scope: .messagesWrite,
        requires: .privateAPI, input: MessageSendGamePigeonInput.input,
        response: .messageSendGamePigeon, message: "Game Pigeon message sent!"),
    ])

  /// Polls: `docs/POLLS.md`.  /// Polls: `docs/POLLS.md`. macOS 26 only, and the interface says so.
  ///
  /// `poll` before `poll/:guid` before `poll/:guid/vote`: literals ahead of parameters,
  /// and the longer path registered after the shorter so neither swallows the other.
  package static let polls = RouteGroup(
    "Polls", prefix: "message", requires: .chatDatabase, apiVersion: RouteTable.latestVersion,
    feature: .polls,
    routes: [
      .init(
        .post, "poll", .messageCreatePoll, scope: .messagesWrite, requires: .privateAPI,
        input: MessageCreatePollInput.input,
        response: .messageCreatePoll, message: "Poll sent!"),
      .init(
        .get, "poll/:guid", .messagePoll, response: .messagePoll,
        message: "Successfully fetched poll!"),
      .init(
        .post, "poll/:guid/vote", .messageVotePoll, scope: .messagesWrite,
        requires: .privateAPI, input: MessageVotePollInput.input,
        response: .messageVotePoll, message: "Vote sent!"),
      .init(
        .post, "poll/:guid/option", .messageAddPollOption, scope: .messagesWrite,
        requires: .privateAPI, input: MessageAddPollOptionInput.input,
        response: .messageAddPollOption, message: "Poll choice added!"),
    ])

  /// Placing a sticker on a message. The Node server never sent one: its helper had no
  /// action for it and its route table has no path, so this is additive by definition.
  ///
  /// Under `message/` beside `react`, because that is what it is: a reaction whose payload
  /// is a file. The body is the reaction route's (`chatGuid`, `selectedMessageGuid`,
  /// `partIndex`) plus the image, taken the way the attachment routes take it: multipart
  /// bytes under `attachment`, or a JSON `filePath` an earlier `attachment/upload` staged.
  /// An optional placement (`xScalar`, `yScalar`, `scale`, `rotation`,
  /// `parentPreviewWidth`) is in the coordinate space `StickerPlacement` documents. Answers
  /// with the sticker's own message row, as `react` answers with the tapback's.
  package static let stickers = RouteGroup(
    "Stickers", prefix: "message", apiVersion: RouteTable.latestVersion,
    feature: .stickers,
    routes: [
      .init(
        .post, "sticker", .messageSendSticker, scope: .messagesWrite,
        requires: [.privateAPI, .chatDatabase],
        body: .file, input: MessageSendStickerInput.input,
        response: .messageSendSticker, message: "Sticker sent!")
    ])
}
