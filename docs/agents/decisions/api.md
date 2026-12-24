# Decisions: routes, sockets and events on the wire

Per-route and per-event choices where the obvious implementation would have changed what a
client sees. The general rules are [`api.md`](../api.md) and
[`EVENTS.md`](../../EVENTS.md); the contract they serve is
[`compatibility.md`](compatibility.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## An update's push and an update's socket are not the same payload

The reference splits `updated-message` into two emits with two configs: the socket gets `loadChatParticipants: false, includeChats: true`, and the FCM emit
gets both false, under the comment "Since this is a message update, we do not need to include
the participants or chats". We sent one shape to both, so every edit, unsend, reaction and read
receipt pushed a chat object and its whole roster — the thing `FCMSender` then sheds against
Google's 4 KB cap.

**The socket half must keep its chats, and the audit's proposed fix would have removed them.**
Its wording was to drop chats from "the updated-message and send-error events", transport
unspecified. The Flutter client's updated-message branch reads
`payload.data['chats'].first` with no null guard — `attachments` on the next line uses
`?? const []`, so the asymmetry is the app author's decision, not an oversight — and an
updated-message with no chat throws inside the handler. Applying that fix to the socket would
have broken every Android and desktop client on edits, unsends and read receipts. Verified in
the app source, not inferred.

**And `send-error` is a third shape, not a second.** The reference serializes it once for both
transports with `{ loadChatParticipants: false }` alone, so `includeChats` inherits `true` from
`DEFAULT_MESSAGE_CONFIG`; its comment says only "we don't need to include the participants". A
client that has just failed to send still needs to know which conversation failed. Three
events, three shapes, and collapsing any pair reintroduces one of the two divergences.

A side effect worth having: the event name is now decided BEFORE hydration, so the participants
are loaded only when the notification config wants them. On an update — the majority of traffic
on a busy chat — that query no longer runs.

## An unknown chatGuid answers, rather than querying

`POST /message/query` with a `chatGuid` that names no chat: the reference short-circuits with
a 200, `data: []`, `No chat found with GUID: <guid>`, and NO metadata key. Running the query returns the same empty array under the generic success
sentence with a full metadata block, so a client cannot tell "no messages match" from "no such
chat" — the only question this case answers. The status and `data: []` are the contract; the
sentence is the reference's, and may be worded more specifically (see
[Messages are ours to word](compatibility.md#messages-are-ours-to-word)).

**The lookup is the dangerous part, not the short-circuit.** It goes through
`ChatInterface.find`, which resolves via `ChatGUID.matchPlan()`. A short-circuit that
compared the client's string to the stored one would report every chat missing on a macOS 26
host, where every stored prefix is the literal `any` — turning a wire-shape fix into a total
outage of the route. There is a test for exactly that mutation.

## Mark-read is announced by change detection, never by the route

The reference emits `chat-read-status-changed` twice for one mark-read that changes something:
once from its chat interface's mark-read and again from its poller when
`last_read_message_timestamp` moves. We emit it once, from
change detection, and the route emits nothing. **Do not add an emit to `ChatInterface.markRead`:
a duplicate event is the thing this decision refuses.**

Measured on macOS 27 with the helper injected: a mark-read on a chat with an unread message
moved the column to the moment of the read, and detection announced exactly one
`{ chatGuid, read: true }`. The cost is the one case where nothing moves. A mark-read on a chat
Messages already holds as read returns 200, changes nothing in `chat.db` and announces nothing,
where the reference announces `read: true` regardless. A client relying on the route's emit to
clear another client's badge for a chat that is already read on the Mac sees no event.

Mark-unread is the opposite case and emits from the route: going unread flips the last incoming
message's `is_read` and leaves the chat's column where it was, so detection never sees it, and
`ChatInterface.markUnread` is the only place `read: false` can come from.

## An app session is threaded by the server, from `sessionId`

Messages threads an iMessage app's turns through the association columns: every turn after
the first carries `associated_message_type` 2 and the first turn's GUID, and when it arrives
Messages on every device rewrites the turn it supersedes to type 3, the first pointing at
itself and a later one keeping its pointer to the first. Measured across every Game Pigeon
game and every poll with more than one turn in a real `chat.db`, and on three turns this
server sent live on 27.0.1: the pointer is always to the FIRST turn, never the previous one. A turn sent without it is a balloon of
its own, one bubble per move on the recipient's phone, and the reply comes back unlinked too,
which is what a client building a Game Pigeon player saw.

The client proposed sending `associatedMessageGuid` and `associatedMessageType` itself.
`POST /api/v2/message/app` and `POST …/game-pigeon` instead derive the link from `sessionId`,
which a reply already has to carry: `AppBalloonReads.appSessionOrigin` decodes the chat's
newest balloons of that app for the session and names the first turn, the helper sets the two
properties on the `IMMessage`, and the type is the server's constant. Three reasons. Nothing
in a row names a session but the archive, so a client that supplied the GUID would have to
decode every balloon in the chat to find it, which is the server's job. A wrong GUID is a move
that lands as a new game, answered 200. And the type is not an option: 2 is what Messages
writes, and a contract field a client can set to anything else is a way to send a malformed
association. A first turn, or a session nobody in the chat has seen, goes out unlinked, which
is what a first turn is.

`liveLayoutInfo` is the other half of what a phone writes and this server did not: the
318-byte archive that makes the balloon live. It is a request flag, `liveLayout`, rather than
the default, because the route sends for any app and only an extension that ships a live
layout should be told it has one. The watcher's fingerprint gained `associated_message_type`
in the same change, so the type-3 rewrite of a first turn reaches clients as an
`updated-message`; nothing else in that row moves, so without the column the rewrite was
invisible. `docs/GAME_PIGEON.md` § 4 is the client-facing account.

## The socket answers one inbound event: the client's heartbeat

The socket is server→client only, and that still holds for every command. The exception is
`get-fcm-client` sent with an ack id, which is answered with a fixed pong:
`{"status":200,"message":"pong","data":null,"encrypted":false}`.

The Flutter client (2.1.2 and later) uses that event as its liveness probe. It emits it every
30 seconds and waits 5 seconds for the ack. It asks once more, and after a second miss it
rebuilds the socket. Dropping it, as this server did, cost every connected client a reconnect
every 40 seconds, and most reconnects a catch-up `/message/query` after it. Engine.IO's PING cannot stand in for the ack:
the client is asking whether the server answers a Socket.IO request, not whether the transport
is open.

**The answer is a pong, not the FCM configuration.** The reference acks this event with
`{status, message, data, encrypted}` carrying the FCM client config, and the client registers
its callback with optional arguments it never reads. So `data` is null: the shape is kept for
any reader that indexes into it, and the configuration stays behind the administrator-scoped
`GET /api/v1/fcm/client`, rather than being handed to every socket session. It is answered only
for a session past authentication, and only when the client asked for an ack.

This is not the start of an inbound command surface. A second event is answered only for the
same reason: a shipped client tears its connection down without it. `EngineIOServer.heartbeatEvent`
is the one place, `SocketTransportTests` pins the answer and the silence around it, and
`docs/EVENTS.md` § Inbound commands is the client-facing account.

## `after` and `before` can bracket on delivery and read dates

`POST /message/query` and `GET /chat/:guid/message` bracket `after`/`before` on `date`, and
that is all the reference does: a client coming back online finds the messages sent since
its last sync and nothing about older messages whose state moved while it was away. Delivery
and read receipts write `date_delivered` and `date_read` and nothing else, so they are
recoverable from the columns if a route lets a client ask. `dateField` on both routes does:
`created` (absent, the default and the reference's behavior), `delivered`, `read`,
`updated` (either, the window `GET /message/count/updated` counts, so a client can count and
then page the same set), `edited` or `retracted`, the last two because an edit and an unsend
write `date_edited` and `date_retracted` the same way. A row whose chosen column is zero is
never inside the window, as the count route already held. Ours, additive, and a value outside
the six is a 400 rather than the default, because a sync answered with the wrong set cannot
tell. An incremental sync that wants these has to ask: the one shipped clients run brackets
on `date` and is unchanged.

Changes that write no timestamp (a send error, `didNotifyRecipient`, `wasDeliveredQuietly`, a
balloon payload updated in place, an app-session turn rewritten to type 3) remain unreachable
after the fact. A server-side change journal with a cursor route would cover them; it was
designed and set aside on 2026-11-06 because no client needs it yet, and a Game Pigeon client
recovers the one it cares about (the type 3 rewrite) from the later turn it already fetches.
`DateFieldWindowTests` and `DateFieldParsingTests`.

## A v2 route's declared shape is its documentation, and a recording is held to it

Every v2 route declares its answer as a type (`ResponseDeclaration`), the handler answers
through that type, and the document's schema is generated from it. Where a fixture of the
same route exists, the DECLARATION is published and the fixture is the check
(`ResponseBodyTests.recordingsAgree`): every recorded key must be a declared field at the same
type, and every always-sent field must be in the recording. The other way round, a recording
winning, documents one answer as the contract: an optional field present in that recording
reads as required, and a field the server added since reads as absent. A recording that
predates a change in the answer is listed in `staleRecordings` with how the change is covered
instead, and leaves the list when it is re-recorded.

What a v2 route answers with that has no fields of its own is declared in the same
vocabulary rather than left as a bare `JSONValue`: `.empty`, and `.entity`/`.entityList` for the
v1 message and chat rows the shared serializer builds, documented with the schema recorded for
the v1 route that sends the same row. Converting a route changed no byte: each projection's
tree is pinned against the one the hand-built literal produced (`V2RouteResponsePinTests`).

## The capability report names features, never selectors (2026-11-28)

**`GET /api/v2/server/capabilities` reports each catalog capability by its stable id, with
every unmet requirement as a reason, and keeps the selectors that decide it off the wire.** A
selector changes with every macOS, so a client branching on one breaks on the next release,
and there is nothing a client can do with `IMChat markAsKnownAndSaveInContacts:completion:`
that it cannot do with `not_resolved_by_helper`. The helper's missing-selector list stays in
the log and on the app's Private API card, which are for a person debugging this Mac.

Three choices beside it. Every reason is listed, not only the first, because a client that is
told only "needs the Private API" sets it up and then meets a 402. The route is
`messages:read` rather than `server:admin` like the subscription route, because every
messaging client has to decide what to offer, and the one license fact it carries is the
reason a 402 on that capability's routes already gives. And it rides on no socket event: none
announces the Private API connecting or leaving, and adding one is a new frozen event name and
a projection per sink, which is more than a snapshot a client re-reads on reconnect is worth.

## A repeated send waits for the first, and is answered by it (2026-12-12)

**The same request under a `tempGuid` is never sent twice: while the first runs it waits for
it and ends as it ends, and for ten minutes after the first answered it is given that
answer.** The in-flight claim alone refused a repeat while the first ran, which showed the
person a failed message for one that was sending, and their retry of it (under a new id)
sent it twice; and it released the id when the send finished, so a client whose connection
dropped before the response arrived, or a proxy that retried, sent the message again.

The key is the id AND the request (its path and the fields the route read), because an
idempotency key keyed by the id alone answers a client that reuses an id for a different
message with the old one, and the new message is never sent. Matching the request makes a
reused id send as it always did. Only an answer is remembered: a send that threw, including
the 500 a text send gives for a row Messages failed, is one the client should be able to
retry; a request waiting on it is given that error, because that is how the send truly ended.
A DIFFERENT request under a running id is refused, as before: it is not a retry, and there is
nothing for it to wait for.

A wait is bounded by the longest a send can run. The router cuts a send route at its
response timeout and the cut send still releases its claim, so a claim older than that
belongs to nothing running. A request waiting on one is refused at that deadline with the
reference's sentence rather than left hanging, and the next request under the id sends.

Nothing on the wire changes: a remembered answer is the 200 and the message the first request
got. The reference has the same gap on HTTP (its routes never read their temp GUID cache).
`SendCache` holds the mechanism; `SendCacheTests` and `SendRouteClaimTests` hold it on every
route that takes a `tempGuid`.

## A canceled Send Later message is an `updated-message` with `dateDeleted`

**A Send Later message is announced from the start and followed through the two message events
clients already handle, and its cancellation is one more `updated-message`** (2026-12-22). The
schedule fields say pending; their absence says sent; `dateDeleted` says the row is gone.

`dateDeleted` rather than a value of `scheduleState`, because it is not Apple's state and would
have to be invented, and because a client's message model has that field already. It is on the
event alone: chat.db has no such column, so no route can serve it.

Two alternatives were turned down. Holding a pending message back until it is sent keeps a
future-dated bubble out of a client that ignores the schedule fields, but it also hides the
message from one that reads them, and the pending rows would have to be kept out of every
listing as well. A Send Later event of its own repeats what the row already says and needs a new
name in every client and sink.

What it costs: a client that reads neither field shows a pending message as an ordinary one
dated ahead, and keeps it after a cancel. The pending copies are in memory, so a cancel while the
server is down is not announced, and a client catches up from the pending list
([`SEND_LATER.md`](../../SEND_LATER.md#what-the-events-say)).
