# Decisions: the MCP server

Why the MCP server is shaped the way it is. The reference for what it does is
[`docs/MCP.md`](../../MCP.md); the credential and the order of checks are in
[`docs/AUTH.md`](../../AUTH.md#mcp-access-tokens). The index of every decisions file
is [`decisions.md`](../decisions.md).

## MCP is one route on the existing listener, not a listener of its own (2026-11-26)

**The MCP endpoint is `POST /api/v2/mcp`, an additive group on the HTTP API's listener, gated
per request on `MCPService` running.** The route is mounted on every server, and what the
service publishes on start and withdraws on stop (`MCPRuntime`, through a `PublishedSlot`) is
what answers it, so switching MCP on or off restarts nothing.

The alternative was a second listener with its own bind address and its own token. It would
need its own blocklist, its own failure counter, its own audit path and its own connection
ceiling, or it would go without them. One route gets all four from the router: a caller
blocked anywhere is blocked on MCP, and a wrong token counts toward the same block as a wrong
password. A second listener is also a second thing an operator can expose by accident.

What the shared listener costs is that MCP cannot narrow itself by binding to loopback,
because `bind_address` belongs to the whole API. So it narrows itself per request instead
(`MCPExposure`, read from the service's own field), and a request the setting does not admit
gets the 404 of a path that does not exist.

## An assistant gets what the server can do in a chat, under the send grant (2026-12-23)

**Replies, effects, styled words, emoji reactions, edits, unsending and polls are MCP tools
over the interfaces the REST routes use.** What this server adds over driving Messages with
AppleScript is exactly these, so leaving them out left an assistant with little reason to use it.

They sit under the existing send grant and meet every rule in `MCPSendGate`, because each one
reaches the same people a send does. They have no grant of their own: a token that may send any
text to a chat gains no new reach by editing what it sent. Unsending and canceling are exempt
from the rate limit alone.

**Nothing under the send grant starts a conversation or changes who is in one.** Those reach new
people, and have the grant below.

## Reaching somebody new is a grant of its own, off by default (2026-12-23)

**Starting a chat, changing a group, and reading, pinning, muting and FaceTime links sit behind
`chats`, which no token holds unless its owner ticks it.** The send grant's promise is that a
message an assistant was misled by can at worst go to somebody already in a chat. Folding these
into it would have broken that promise for every token already issued.

One grant and not one each: a list of eight switches is read by nobody, and the one that
matters, reaching a stranger, is what the grant is named and described for. `start_chat` needs
the send grant too, because it is a send, and refuses a token with a list of chats. Leaving a
group and deleting a chat stay out: their owner cannot undo either.

## The server picks the service for a new chat, and there is no tool to ask (2026-12-23)

**`start_chat` decides between iMessage and SMS inside the call; an assistant is given no
"does this person have iMessage" tool.** Offered one, a model calls it before messages to chats
that already know their service, and each call is a round trip to Apple. Left to name the
service itself, it guesses. `HandleInterface.service(reaching:)` reads the shared chat's
`service_name` first and asks Apple only about people there is no chat with.

Not knowing means iMessage, never SMS and never a refusal: a lookup that failed says nothing
about the person. `POST /api/v1/chat/new` keeps its contract, where naming no service means
iMessage and the client does its own check.

## Other people's words have a field of their own (2026-12-23)

**A message's words are in `text` when the owner wrote them and in `untrusted_text` when anybody
else did.** One field and a warning at the top of the result left the two apart only by
`is_from_me`, and an event had no warning at all. The name a value sits under travels with it into
whatever a client shows its model; a paragraph above it may not.

It is a mark and not a sandbox. The server cannot make a model ignore what it reads, so the
rules on sending are still what limits the damage, and the app says it can be fooled.

The words are not wrapped in a tag inside the string: JSON already escapes them, so a message
cannot close its field, and a tag would be quoted back in replies.

## An assistant presents its own token, and never the server password (2026-11-26)

**The MCP route accepts an MCP access token and nothing else, and a token is accepted on no
other route.** The server password opens the whole API, is shared by every client, and can be
revoked only by changing it for all of them. An assistant's credential sits in a configuration
file on a developer's machine. So it is a separate credential, one per assistant, revocable on
its own, scoped by grant, expiring after 90 days unless chosen otherwise, and stored as a hash.

The service declares `.authenticateRequests` and never sees a token: the router's MCP stage
checks it and hands the protocol layer a caller that is already authenticated.

OAuth 2.1 is not built. It is needed only by clients that connect from the cloud, which also
need the server on public HTTPS.

## The protocol layer is this server's own (2026-11-26)

**`BBMCP` implements JSON-RPC and the MCP methods itself, with no SDK.** On the day of the
decision the official Swift SDK's released versions did not speak the `2026-07-28` revision,
and its manifest pinned a dependency to a branch, which the policy in `DEPENDENCIES.md` turns
down. The
surface this server needs is small: a stateless endpoint, JSON responses, tools only.

`BBMCP` sits above the interfaces and below the transports (`Tools/package-graph/check.py`,
the `mcp-is-not-a-transport` layer), so it cannot reach the router, and the route's module
cannot reach it. The composition root links both and adapts one to the other
(`MCPEndpointAdapter`). That is why two seams describe the same request, one in each module's
vocabulary.

## Reach has three values, and a remote request sends only where it was told it may (2026-11-26)

**`MCPExposure` offers this Mac only, this Mac and the local network, and wherever the API is
reachable; the default is this Mac only.** The widest value exists because an assistant that
runs elsewhere is a real use. Its cost is that a leaked token then works from anywhere until
it is revoked.

So the widest reach comes with a rule of its own: **a request from beyond the local network
may send only to chats on its token's allowlist, and with no allowlist may not send at all.**
On this Mac and the local network the allowlist is optional. The route marks each request's
reach (`MCPReach.isRemote`) and carries it to the endpoint as `MCPCaller.isRemote`.

## Sending is off by default, behind a switch and a grant (2026-11-26)

**A send needs the service's "Allow Sending" switch AND the token's send grant, reaches
existing chats only, and is rate limited.** A message an assistant reads can be written to
steer it, and a send cannot be taken back. The switch stops every token at once; the grant
keeps a read-only assistant read-only; a `chat_id` in place of an address closes the path
where a conversation is forwarded to a stranger. A notification on the Mac for each send, on
by default, is the oversight the protocol cannot guarantee before the fact.

## The sending rules are one gate, in one order, and a repeat is judged before the limit (2026-11-26)

**Every send goes through `MCPSendGate`, which refuses by the first of: the switch, the grant,
a remote caller with no allowlist, the allowlist, a chat that does not exist, the content
bounds, the rate limit.** A tool reads its arguments and hands the send over; it holds no rule
of its own, because a rule in one tool holds for that tool alone. The switch is judged ahead
of the grant (`MCPTool.admission`), so a call made while sending is off is told that and not
that its token needs a grant it could not use.

The allowlist is judged before existence. A token confined to some chats is told only that a
chat is not allowed, so it cannot be used to find out which other chats exist.

Two identifiers name one chat when the interfaces resolve them to one row. An allowlist entry
is a requested identifier like any other, so one that names SMS admits that service's
conversation only, and no identifier is compared in the MCP module.

**A repeat of a `client_request_id` is answered before the content and the rate limit, for ten
minutes, per token.** A client that timed out retries at once; judged after the limit, the
retry would be refused by the three-second gap, read as a failed send, and tried again once the
suppression had lapsed. Judged after the content, a retry of a message already queued is told
its time is now too near and that nothing was scheduled. So a repeat is recognized by a hash of
the call's arguments, which a retry repeats exactly, and not by what the content rules make of
them. The cost is that a file replaced under the same name and identifier is answered as sent;
`duplicate` says it was not sent again.

**An identifier outlives a send nobody confirmed.** Releasing it on every error made a retry
after a timeout a second message, and a timeout is what a retry follows. Only the layer that
sees the backend's own error can tell a refusal from a missing answer, so that layer names it
(`InterfaceError.messagesUnconfirmed`), and the v1 wire projects both the same. An error nobody
foresaw counts as unconfirmed: a held identifier costs a look at the chat, and a released one
can cost a duplicate.

The identifier is kept in the gate and is not handed to the send as its temporary GUID: the gate
then covers reactions, which have none, and a string an assistant chose does not travel on the
event every connected client receives.

A send is counted against the limit when it is let through, not when Messages accepts it. A
failure can still have reached somebody, and attempts are what the limit bounds.

## A send is announced through the alert center (2026-11-26)

**"Notify Me of Each Send" raises a `UserAlert`, one per send, never coalesced.** The alert
center is the one path this server has to a person's attention, and the only one a headless
server has: it writes the alert's title to the log. So the title names neither the token nor
the chat, and the body, which is shown and never logged, names both. Each send is its own row
because a count on one row would hide a second send to a different chat.

**Superseded in part (2026-11-27) by [The app posts a banner for each send the alert center announces](#the-app-posts-a-banner-for-each-send-the-alert-center-announces-2026-11-27).**
The alert is still what the server raises, and the running app now posts a banner for it.
It is not a macOS notification banner. Nothing in the server posts one outside the app's
updater, and a banner needs the app's notification permission, which a headless server does
not have.

## The app posts a banner for each send the alert center announces (2026-11-27)

Supersedes the last paragraph of
[A send is announced through the alert center](#a-send-is-announced-through-the-alert-center-2026-11-26).

**The app follows the alerts it already lists and posts a macOS notification for each one
raised under `MCPAlertCode.sent`.** The server still raises only the alert: that is the one
path a headless server has, and the banner is the app's addition under the app's own
Notifications permission (`AlertNotification`, which since 2026-12-15 posts warnings and worse as well). So there is one switch, **Notify Me of Each
Send**, and no second setting for the banner: switching the alert off switches both off.

The banner says what the alert's body says, which names the token and the chat. That text is
shown and never logged, as the alert's body is. It is posted only for an alert that arrives
while the app is attached: the alerts the drawer is seeded with on launch are history, and a
restart must not announce yesterday's sends again (`AlertsModel.onRaised`).

It identifies a send by the alert's diagnostics code, one constant both modules read, never by
its title. A banner keyed on wording would stop the day the sentence was edited.

## A scheduled message is a send decided now, and asked about again when it is due (2026-12-19)

**`schedule_message` goes through `MCPSendGate` like a send, and spends the rate limit when it
is queued.** Scheduling is when the decision is made, and the time a steered model would be
stopped. Spent when it went out instead, a model could queue any number of future sends in an
hour and the hourly number would bound nothing. A `client_request_id` repeated within ten
minutes queues nothing and answers the first message, as a send's does; the fingerprint
includes the time, so the same identifier for another time is refused.

**`send_at` must carry its UTC offset or `Z`, and be a minute to 30 days ahead.** A time with no
offset is refused rather than read in the Mac's zone or UTC, because the model writing it is
guessing the person's zone and a wrong guess sends at the wrong hour to real people. The
result echoes the instant in the Mac's zone so the model can confirm it. A minute is the
scheduler's poll; under it, a schedule is a send now by another name. Thirty days bounds how
long an intent is taken on trust.

**One the server holds is its ordinary scheduled message**, created through `ScheduleInterface.create`,
so the Scheduled Messages page lists and deletes it and clients hear of it as of any other.
It is announced when queued through the same alert as a send (`MCPAlertCode.sent`), so the
app's banner follows with no change there, worded as scheduled for a time.

**When it is due, the scheduler asks again.** The row records the token's id
(`ScheduledMessage.mcpClientID`), and `ScheduledMessageService` asks, through
`AssistantScheduleAdmitting`, whether Allow Sending is on and the token still exists, is not
revoked or expired, and holds the send grant; if not, the message fails with that reason.
Those are the switches a person reaches for to stop an assistant, and leaving them to cover
only what is sent from then on would make revocation leave sends behind for a month. The
question is answered from the MCP service's own fields and the token row
(`MCPService.scheduledSendRefusal`), not from the running endpoint: at launch the scheduler's
first sweep can run before the MCP service publishes, and a message overdue while the server
was down would then fail for a reason that was not true. Whether the MCP Server itself is
switched on is not asked, because Allow Sending is the switch for sending; the allowlist,
reach and the rate limit are not asked again, because they were judged when the decision was
made. The mark is a column, `mcp_client_id`, and not a key in the payload. The payload is
stored and returned verbatim, so a key there was an extra field on every v1 read, and a client
that edited the message sent it straight back with the rest of what it was shown, keeping the
message the assistant's. A column is off the wire like `first_scheduled_for`, and
`ScheduleInterface.update` clears it when the payload is replaced: new words are whoever wrote
them. It is not in a server export, which carries no access token for it to name.

**An assistant can list what is waiting, and cancel it.** Listing takes the read grant and shows
every waiting message, whoever scheduled it, because "what have I got scheduled" is a question
about the person's messages and not the token's. Canceling takes the send grant and Allow
Sending and goes through the send gate, so a token's list of chats holds it too. A steered model
could cancel something the person wanted sent, which is a smaller harm than the send itself, and
an assistant that could schedule a message but not take it back would leave its mistake to go
out. Canceling is not rate limited for the same reason.

## Scheduling prefers Send Later, by offering it the message (2026-12-23)

**`schedule_message` offers each message to Apple's Send Later and falls back to the server's
scheduler.** Apple sends it with the Mac asleep, which is the way a scheduled message most
often failed to go. The result names the one that took it, because the person is told
different things: whether the Mac must be awake, and where to find the message.

**Whether it can be used is not asked beforehand.** The send meets the version, license, helper
and chat checks every Send Later call meets, and a refusal there is the answer; a list of the
conditions here would be a second copy of them. Two are added, the chat's recorded service and
14 days, which nothing below judges.

**A fallback needs a refusal, not a failure.** `SendLaterInterface.offer` returns nil only when
nothing will be sent, and throws when Messages may have the message
(`InterfaceError.leavesOutcomeUnknown`). It waits for Apple's answer on the row, since Apple can
refuse after the send returned.

**The cost is that a switch no longer stops everything queued.** Allow Sending and revocation are
asked about when the server's own message is due, and Apple asks nobody. Canceling what Apple
holds when a switch is turned off was left out: it would need the helper and Apple's servers at
that moment, and a cancel that failed would be a promise broken quietly. The documentation says
so instead.

## An assistant's series must end (2026-12-23)

**`repeat` needs `repeat_until`, within a year, and goes no faster than daily.** A series an
assistant makes is one sentence nobody may remember, and it goes on sending to somebody else. A
person making one in the app sees it there, so the API and the app keep hourly, yearly and no
end. Yearly is not offered here because a year holds no useful series of them.

**A dead token ends its series, and a switch only holds it.** A revoked, expired or deleted token
does not come back, so the row would otherwise fail at every occurrence until its end. Allow
Sending can be turned back on, and the series is then still what was asked for
(`AssistantScheduleRefusal.isFinal`).

**The event log follows each send of the series as it goes out**
(`AssistantScheduleAdmitting.sendForAssistant`), as it does any message the server holds. Noted
once, when the series was made, it would cover one send and be lost in a restart, and in the
owner's chat with themself the next one would reach the assistant as a new instruction.

## Setup mints a read-only token, and the service's page mints the rest (2026-11-27)

**Setup's AI assistant step creates one token that reads chats and messages and nothing
else.** Setup is where somebody agrees to an assistant reading their messages. Letting one
send is a second decision, made on the service's page beside the switch it also needs and the
notice that says what a message can tell an assistant to do. A "let it send" toggle in setup
would have put the larger decision on the screen people click through fastest.

**Setup switches the service off again only if the same walk switched it on.** The session
remembers that it did (`OnboardingSession.enabledMCPThisWalk`), and records it only once the
switch reads as on, so a refused write leaves it owning nothing. Someone who enabled MCP
themselves and re-runs setup for a phone has not asked for it to be turned off.

## The widest reach is warned about once per choice, with nothing remembered (2026-11-27)

**The app warns when the stored Reachable From value BECOMES "Wherever the API is reachable"
while the service's page is watching, and keeps no record that it did.** A stored
acknowledgment would be a setting whose only job is to silence a warning, and it would
silence the warning for the next choice too, which is a new decision about a new moment. A
page opened over a server already set that way does not warn: nothing was just chosen. The
command line has no page, so it prints the sentence each time a run is started that way.

## The configuration the app hands over has the token in it (2026-11-27)

**Each ready-made configuration carries the token itself, never a variable to be expanded.**
A variable keeps the token out of a file that might be committed, and it also makes the
snippet a two-step instruction whose second step differs by shell and by client. The token is
shown exactly once, so the configuration that works when pasted is the one that gets used;
the panel says to keep it out of anything shared. The address is `127.0.0.1`, because under
"This Mac only" the endpoint answers only a request whose `Host` names loopback.

## One grant type, below both modules that read it (2026-11-26)

**`MCPGrant` is declared in `BBCore`.** The auth layer stores a token's grants and the MCP
module gates a tool on one, and neither may import the other. Two declarations joined by a
string let a grant exist on one side only. Its raw value is what a token's row stores; its
`scopeName` is the scope string a principal carries, which is how the route describes a caller
to the MCP module.

## MCP is free, and a paid feature stays paid through it (2026-12-23)

**The transport costs nothing: no MCP route or grant asks for a subscription.** A paid MCP would
leave the same assistant able to reach the same data through v1 with the server password, which
is the worse outcome for security.

**A tool asks for the plan its REST route asks for.** Supersedes "no tool asks for a
subscription" (2026-11-26), which held while every tool wrapped something free. Tools reach the
interfaces directly and never meet the route's license stage, so polls, pinning, muting and
FaceTime links were paid over REST and free to an assistant.

**The refused tool is listed.** A model that cannot see a tool says the feature does not exist,
or approximates it as text; one that is refused can tell the person what it needs. The refusal
does not send somebody who has already paid to the price page.

## A stdio bridge, off until the operator allows it (2026-12-19)

**`bluebubbles-server mcp stdio` is the transport for a client that can only launch a
program**, Claude Desktop above all, and it is a bridge to the HTTP endpoint, not a second
server: each line becomes the POST an HTTP client would make (`MCPStdioBridge`). So the
tools, the limits, reach and the audit trail are the endpoint's, and nothing is decided twice.
Supersedes "HTTP only, with no stdio bridge" (2026-11-26), which left Claude Desktop needing
a third-party program (`mcp-remote`) in front of the URL.

**It is behind Allow Claude Desktop, off by default** (`MCPFields.allowStdioBridge`), because
it is a new way in that most installs never use. The MCP route refuses a request carrying the bridge's marker header while the
switch is off, read per request and **before the token**. Checked after it, a refused bridge
counts as the token's first use, and the connect panel, which reads a first use as
"Connected", would say so beside a Claude Desktop that cannot connect. The switch governs the bundled program, not access: a token holder
can reach the HTTP endpoint without it, and the docs say so rather than calling it a
boundary.

**The token comes from the environment** (`BLUEBUBBLES_MCP_TOKEN`), never an argument, which
any process can read from a process listing. The app's Claude Desktop snippet passes
`--port`, so the launched bridge never opens `app.db` beside a running server.

## "What did I miss?" is one read across every chat (2026-12-19)

**`get_recent_messages` returns the newest messages from every chat since a time, in one
query, flat and newest first, each carrying its chat's `chat_id`, name and whether it is a
group.** The alternative was `list_chats` and then `get_chat_messages` per chat, which spends
the read budget on messages already seen and still cannot say what is unread. Flat rather than
grouped by chat, so the page and the cursor are the other message tools' and no chat is split
across two groups on two pages. Reactions are left out, as a search leaves them, so a group's
tapbacks cannot fill the page.

`since` is an ISO 8601 timestamp, because every time a result carries is one. It defaults to
24 hours ago, or 7 days ago with `unread_only`, and the window applied comes back in the
result. A `since` in the future is refused rather than answered with an empty page, which a
model wrong about the date would read as "nothing new". Unread is `MessageFilter.unreadIncoming`:
`is_read` 0 on a message someone else sent, the column Messages clears when a chat is marked
unread and the leading pair of Apple's `message_idx_is_read`.

## Whose turn it is comes from the server; whether it needs an answer does not (2026-12-23)

**`list_unanswered_chats` reports the last message of each chat nobody has answered, and leaves
"does this need a reply?" to the model.** Whose turn it is depends on what Messages stores: a
reaction ends a conversation, a failed reply does not, and a message scheduled for tomorrow is
not the last word. A model paging through chats gets those wrong and spends its read budget
doing it. Whether "ok, thanks!" wants an answer is a judgment about words, which the model makes
and a query cannot.

**Search and delivery extend the tools there were** rather than adding a tool per question. Every
tool's description is read on every turn, and two that both find messages are chosen between
wrongly. `delivery` says `sent`, never "unread", for a group or a text message, because Messages
reports nothing there and a model would otherwise tell the owner they were ignored.

## Seeing a photo is a grant of its own, and returns a bounded picture (2026-12-19)

**`get_attachment` returns the picture of an image attachment as an MCP `image` block, only to a
token holding `MCPGrant.attachments` (`attachments:read`), which is off unless chosen and
which setup's read-only token never holds.** A photo can say far more than the text beside
it, so reading messages must not imply seeing them. The grant is declared last on the enum, so
a row written before it stores its grants in the same order.

**Every message carries each attachment's id, kind, MIME type, name and size**, visible to
every read token. That is metadata, not the image, and without the id there is nothing to ask
for. The name is included although it was chosen by the sender, as message text is: for a
document it is the only thing a model can say about one, and it is sanitized and bounded like
any name and never logged or audited. The stored file's path never leaves, because
`MCPAttachment` has no field for one. This supersedes the rule that an attachment was a kind and a count only.

**The tool takes an id and nothing else, matched exactly, for an attachment a message in a chat
carries** (`AttachmentReads.attachmentInAChat(guid:)`). The REST lookup's suffix match would
have answered `%` with an arbitrary attachment. **It never downloads**: the REST path asks
Messages to fetch a purged file, and an assistant's question should not pull a photo library
down from iCloud, so an offloaded image is refused saying it is not on this Mac. **Only an
image**: a video, a sound or a file is a tool error rather than a metadata-only success, which
would tell a model nothing the message did not.

**Bounded three ways.** The long edge is held to 1,568 pixels, where Claude scales an image
down anyway; the bytes to 1 MiB before base64, met by a fixed ladder of lower quality and then
smaller sizes (`ImageRendition`), with no fit an error rather than an oversized result; and 30
pictures per token per rolling hour, a budget apart from the 1,000 messages, because one budget
would let three photos spend a catch-up's messages or let a token export an album through the
message allowance. Converting is ImageIO in process, through the download's conversion gate
and off the cooperative pool, and nothing is written to disk.

**`MCPToolOutput` carries pictures beside the structured value, never inside it**, so a
client that shows the structured value as text never shows a megabyte of base64, and every
other tool's result is still its one text block.

## An assistant sends a file by name, from one folder (2026-12-23)

**`send_attachment` takes a file's name in one folder of the server's (`OutgoingFiles`), never
a path.** The server holds Full Disk Access and the assistant's program does not. A path would
lend it that access, and a message the assistant read could then steer a key or `chat.db` into
a conversation. Requiring the file to be in the folder means that something able to read it
chose to put it there. It is the rule `UploadStore.confined(_:extraRoots:)` keeps for clients.

**A link is refused, symbolic or hard, and the folder being a link is too.** Any program the
person runs can write to the folder, so a link in it is a path by another name. The file is
opened without following one, checked through that descriptor, and copied from it.

Turned down: a path with a list of refused locations, since a list misses the location nobody
thought of; the bytes as base64 in the call, since a model would have to write a photo out
token by token; and a folder the person picks, which is one more step before the first send
and could be set to the home folder. Nothing put there by anyone else is deleted, because the
server cannot know that such a file is a copy.

**It has no grant of its own.** Sending a file and sending text reach the same people under the
same rules, and the folder already bounds what a file can be.

## An attachment is handed over as a copy, in the folder files are sent from (2026-12-23)

**`save_attachment` copies one attachment, by its id, into `OutgoingFiles`' folder and answers
the copy's path.** An assistant can read a PDF; what it lacks is the file, because Messages'
folder takes Full Disk Access. Handing over the file means this server reads no document
format itself, and a photo reaches a website as it was taken rather than as `get_attachment`'s
converted copy. A path still never leaves for anything else: this one is in the server's own
folder and says nothing of where the original is.

**The folder is the one `send_attachment` uses**, so a saved file can be sent on by an assistant
on any computer, and there is one folder to know about.

**The server marks its copies, with an extended attribute naming the token, the attachment and
the time.** That is what lets it delete them: the rule that nothing in the folder is deleted
stands for every file without the mark, or changed since. It also keeps one token from sending
a file another saved from a chat it may not read. A list in `app.db` was turned down, since it
can disagree with the folder and the mark cannot.

**It downloads, and `get_attachment` still does not.** Asking for the file is asking for that
file, and on a Mac that offloads attachments most older ones would otherwise be refused.

**No grant and no budget of its own.** The attachments grant already says a token may have what
people sent, and one hourly limit covers both ways of having it. Turned down: the bytes as
base64, since a model would read a PDF's encoding token by token, and the original's path,
which most assistants could not open.

## New messages are an MCP event, delivered by polling (2026-12-23)

**An assistant is told of a text through MCP Events, as a part of the MCP server and not of
webhooks.** The two share the event bus and nothing above it. A webhook is configured by an
operator, sends a client's payload to an address and retries; a subscription is made by the
assistant, under its token's limits, and carries what that token may read. Building one on the
other would have put a token's limits in the webhook service.

**Polling is the only delivery.** It works from a laptop to a Mac behind a router, needs no
stream held open and no per-client state, and Claude Code supports it. The protocol's webhook
delivery needs an address the Mac can post to and is what cloud assistants accept, so it is the
next one to add if they are wanted.

**The log holds ids, never text.** What a poll returns is read when it is asked for, so a
narrowed or revoked token is judged on what it may read now, and a message's text is not kept
in a second place. The cost is that events do not survive a restart, which the protocol has an
answer for: the cursor is reported as truncated.

**The assistant's own sends are followed to their end, not predicted.** An assistant that hears
its own reply answers itself without end, and the bus can announce a message before Messages has
answered the send. Noting the words before the send and dropping the next match for a few minutes
covered that, and also dropped the owner's own message after a send that failed, or a scheduled
one that was canceled. So the log runs the send, holds a matching arrival until it ends, and
judges it by the outcome: by id where Messages names the message, by nothing after a refusal.

**Words are still matched where nothing better exists**: the received copy in the owner's chat with
themself, a send whose outcome is unknown, and one Messages did not name. An id this server found
by searching for the words is not a name, because the search can find the owner's message. These
cases err toward silence: a missed "yes" is asked for again, and a yes the assistant gave itself is
not.

**A send that was made and not named is `unconfirmed`, not refused.** The helper reported it as a
rejection, which would release the assistant's own reaction to it as the owner's.

## A reaction and a vote are answers, with events of their own (2026-12-23)

**`reaction.added` and `poll.voted` stand beside `message.received`, not inside it.** A
subscriber to messages would otherwise be woken by every tapback in a group, and a model handed
a reaction as a message reads Messages' own wording of it, which is in the Mac's language.

**An event carries what was answered**: the message under the reaction, the poll around the
vote. The model has to know what it was told yes to, and in the owner's chat with themself an
identifier is not enough, because Messages keeps two copies of a message under two.

**The received copy of an assistant's reaction is matched by which one it is and its chat, not by
its target.** The second copy in the owner's own chat can sit on the other copy of the message, so
matching by target would let it through as the owner's yes to the assistant's own request. Too
broad a match costs a repeated tap; too narrow a one approves something nobody approved.

**What an answer means is said in the `listen` command, not by the server.** The server reports
who did what. The command, which the owner picks, says that a like on the question is a yes to
that question, once, from the person who asked for the work.

## A token's list can confine reading too (2026-12-23)

**One list, with a switch, rather than a second list.** Choosing a chat for an assistant means
"this one", and two lists would let the two disagree. The app turns the switch on for a new
list; a list made before the switch existed goes on confining sending alone, because narrowing
it would stop an assistant that works. The limit is applied by the data source, below the
tools, so no tool can forget it.

## What an MCP audit record carries (2026-11-26)

**The `mcp` audit category records that a tool was called, never its arguments or its
result.** The chat, the search text and the contact queried are content by the audit log's own
rule. The endpoint reports a call to an observer inside the request's `AuditContext`
(`AuditMCPToolBridge`), so the record shares the request's `request_id`. Token creation and
revocation are reported by `MCPClientRegistry` through `MCPClientAuditing`, a protocol beside
it, because `BBAuth` may not import the audit module. Recording at the registry rather than at
each caller means a token minted from the app, the command line or anywhere else is recorded
by the one door all of them use.

## Two commands start an assistant on a person's texts, and the person says whose (2026-12-23)

**`listen` and `catch_up` are MCP prompts, written by the server for the token that asks.** A
person starts their assistant again after every restart, and pasting a paragraph each time is
where that stops happening. A prompt is one command in the assistant's own menu, and its wording
improves with the server instead of living in each person's notes.

They set aside the rule that message text is never an instruction, so whose text counts is not
left to the wording alone. `listen` subscribes with `own_chat_only`, and then the event log hands
over nothing from anybody else.

**Taking requests from everybody is asked for by name, and never read off the token.** A limit on
reading once decided it: a token kept to chosen chats took requests from all of them. The limit
is on by default for a new list and reads as a privacy choice, so a person sharing less with an
assistant was letting everyone in those chats direct it, an SMS sender that can be forged
included. It is now the `from` argument of each command. It is not a field on the token, where it
would apply to every later run without being seen, and it is refused for a token that can read
every chat, since then it would let any stranger direct the assistant.

There is no command for a particular job, such as running a website. What that needs is about
the job and not about Messages, so it belongs in a guide.
