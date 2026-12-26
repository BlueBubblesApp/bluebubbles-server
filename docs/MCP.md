# The MCP server

This server speaks the [Model Context Protocol](https://modelcontextprotocol.io) on one route
of its own API, so an AI assistant can list chats, read and search messages, look up contacts
and, when you allow it, see the photos and files people sent, and send. It can also be told when a
message, a reaction or a poll vote arrives, and when a message could not be delivered. This page
is the reference for that surface: the tools and the events, what each is allowed to return, who may reach the endpoint, how a client connects, and what is
recorded.

The credential and the order of checks a request meets are in
[`AUTH.md`](AUTH.md#mcp-access-tokens). Why it is one route on the existing listener is in
[the MCP decision](agents/decisions/mcp.md).

## What it is

| | |
|---|---|
| Endpoint | `POST /api/v2/mcp` on the server's own listener. `GET` and `DELETE` answer 405 |
| Transport | Streamable HTTP, stateless, JSON responses only. No session id, no event stream: [events](#events) are polled for. A client that can only launch a program reaches it through `bluebubbles-server mcp stdio`, when the operator allows it |
| Protocol revisions | `MCPProtocolVersion.supported`: `2026-07-28`, and `2025-11-25` and `2025-06-18` for a client that opens with `initialize` |
| Credential | An MCP access token, sent as `Authorization: Bearer <token>`. The server password is refused here, and a token is refused on every other route |
| Service | `app.bluebubbles.integration.mcp` (`BuiltInManifests.mcp`), on the app's **Agent & MCP** page, and under **All Integrations** as **MCP Server**. Off until you switch it on |
| Cost | Free, but for the tools whose feature is paid everywhere: polls, pinning, muting and FaceTime links. See [Tools that need a subscription](#tools-that-need-a-subscription) |

The route is mounted on every server. Whether anything answers it is the service: `MCPService`
publishes the endpoint when it starts and withdraws it when it stops, and the route's gate
asks for it on each request. With the service off, a request that passes every other check
gets a 403 saying the MCP server is switched off. Switching the service on or off restarts
nothing else.

The protocol layer is `BBMCP`, which reads through the same interfaces every REST route uses
and never opens the message database itself: it cannot import a reader, because
`mcp-reads-through-the-interfaces` in `Tools/package-graph/check.py` refuses the edge, and
`MCPLayeringPolicyTests` refuses SQL in its source. It offers tools,
[events](#events) and [commands](#commands): no resources.

## Tools

Every tool the server registers (`MCPToolRegistry.standard`), generated from the registry by
`swift run bb-docs emit`: the grant's scope string, the input from the tool's `inputSchema`, and
what it returns from its `reference`.

<!-- BEGIN GENERATED: mcp-tools (swift run bb-docs emit) -->

| Tool | Grant | Input | Returns, and its limits |
|---|---|---|---|
| `get_server_status` | `messages:read` | none | The server version, the macOS version, the Mac's current time and time zone (a person's "tomorrow at 9" is the Mac's, and a model does not know where that is), whether search covers recent messages, whether the Private API is connected, whether a subscription is in effect and which tools need one, what this token may do, the folder it may send files from, and what is left of its read budget, its image budget and its send budget. Nothing about how to reach the server |
| `list_chats` | `messages:read` | `cursor` (optional), `limit` (1 to 25, default 10) | Chats, most recently active first, archived ones left out. Each has its `chat_id`, name, participants, service, and a preview of the last message cut at 200 characters |
| `get_chat_messages` | `messages:read` | `chat_id` (1 to 512 characters), `around` (1 to 256 characters, optional), `before` (optional), `limit` (1 to 50, default 20) | One chat's messages, newest first, or half before and half after the message `around` names. Counts toward the read budget. An unknown chat is a tool error, and so is an `around` that is not in it |
| `search_messages` | `messages:read` | `chat_id` (1 to 512 characters, optional), `contains` (`link`, `image`, `video`, `audio` or `file`, optional), `cursor` (optional), `from` (optional), `is_from_me` (optional), `limit` (1 to 25, default 10), `query` (3 to 200 characters, optional), `since` (1 to 64 characters, optional), `until` (1 to 64 characters, optional) | Messages matching every condition given, newest first, reactions left out: the words in `query`, a sender's addresses in `from`, `is_from_me`, a link or a kind of attachment in `contains`, and the times between `since` and `until`. One of the first four is required. The query is literal: a `%` or `_` in it is that character, not a wildcard. Counts toward the read budget. Says in the result when the search index is off or still building, because a search for words then misses most messages sent on macOS 26 and later ([`SEARCH.md`](SEARCH.md)) |
| `get_recent_messages` | `messages:read` | `cursor` (optional), `limit` (1 to 50, default 20), `since` (1 to 64 characters, optional), `unread_only` (default false) | Messages from every chat sent at or after `since`, an ISO 8601 timestamp (24 hours ago unless given, 7 days with `unread_only`), newest first, reactions left out, each with its chat's `chat_id`, name and whether it is a group. `unread_only` keeps the messages other people sent that Messages holds as unread. One query across every chat, never one per chat. Counts toward the read budget. A `since` that is not a timestamp, or is in the future, is a tool error |
| `list_unanswered_chats` | `messages:read` | `waiting_on` (`owner` or `other_person`), `cursor` (optional), `include_groups` (default false), `limit` (1 to 25, default 10), `since` (1 to 64 characters, optional) | The last message of each chat nobody has answered since, sent at or after `since` (14 days ago unless given), newest first. `waiting_on` says whose turn it is. A reaction or a poll vote from the other side is an answer, and a message of the owner's that failed is not. Archived chats, chats with oneself, short codes and businesses are left out, and groups unless `include_groups`. Each counts as one message toward the read budget |
| `get_attachment` | `attachments:read` | `attachment_id` (1 to 256 characters) | The picture itself, as an image content block, for an image attachment whose `attachment_id` a message read returned, with its name, type and size. Converted to JPEG, or PNG when it has transparency, at most 1,568 pixels on its long edge and 1 MiB. Never downloads: an image offloaded to iCloud is a tool error, and so are a video, a sound, another file, and an id no message in a chat carries. Counts toward the image budget |
| `save_attachment` | `attachments:read` | `attachment_id` (1 to 256 characters) | Copies an attachment of any type, as it was sent and at most 100 MB, into the folder `get_server_status` reports as `attachment_folder`, and answers its path and name. Fetches a file offloaded to iCloud when the Private API is connected. The copy is deleted after a day. Counts toward the image budget |
| `get_poll` | `messages:read` | `chat_id`, `message_id` | A poll's question, choices and who voted for each. macOS 26 and later. Counts as one message toward the read budget. Needs a BlueBubbles Pro subscription |
| `list_scheduled_messages` | `messages:read` | none | The messages waiting to be sent later, whoever scheduled them, soonest first, at most 50. Those Send Later holds are among them where this server can use Send Later, which `includes_send_later` says |
| `find_contact` | `contacts:read` | `query` (2 to 100 characters) | At most 10 contacts: a name and its addresses. The name is the one every other surface gives the contact (`ContactInterface.displayName(for:)`), so it is null for a contact filed under a family name alone, which is still found. Answers without Full Disk Access, where every message tool is a tool error: contacts are not in chat.db. A tool error while the Contacts integration is off |
| `send_message` | `messages:write` | `chat_id`, `text` (1 to 2,000 characters), `client_request_id` (1 to 128 characters, optional), `effect` (`slam`, `loud`, `gentle`, `invisible_ink`, `echo`, `spotlight`, `balloons`, `confetti`, `love`, `lasers`, `fireworks` or `celebration`, optional), `formatting` (optional), `link_preview` (default false), `reply_to_message_id` (optional) | Sends text to an existing chat. With the Private API it can also be a reply, carry an effect, style or animate words, and show a link preview. Answers the new message's `message_id` and `sent_at`. Listed only while **Allow Sending** is on |
| `send_attachment` | `messages:write` | `chat_id`, `file_name` (1 to 255 characters), `client_request_id` (1 to 128 characters, optional) | Sends one file of any kind, at most 100 MB, to an existing chat. The file has to be in the folder `get_server_status` reports as `attachment_folder`; a path, a link and a folder are refused. Answers the new message's `message_id` and `sent_at`. Listed only while **Allow Sending** is on |
| `schedule_message` | `messages:write` | `chat_id`, `text` (1 to 2,000 characters), `send_at`, `client_request_id` (1 to 128 characters, optional), `repeat` (`daily`, `weekly` or `monthly`, optional), `repeat_every` (1 to 30, default 1), `repeat_until` (optional) | Queues text for an existing chat, to be sent at `send_at`. Apple's Send Later holds it when it can, and the server's own scheduler otherwise; `scheduled_with` says which ([how it chooses](MCP.md#sending-a-file-and-scheduling)). `send_at` must carry a UTC offset or `Z`, and be a minute to 30 days ahead. `repeat` (`daily`, `weekly` or `monthly`) with `repeat_until` makes a series, which the server always holds. Meets every sending rule, and spends the send limit, when it is scheduled. One the server holds is sent only if **Allow Sending** is still on and its token still holds the send grant. Answers `scheduled_message_id` and `scheduled_for`. Listed only while **Allow Sending** is on |
| `cancel_scheduled_message` | `messages:write` | `chat_id`, `scheduled_message_id` | Cancels a message that is waiting to be sent later. Not held to the rate limit |
| `react_to_message` | `messages:write` | `chat_id`, `message_id`, `client_request_id` (1 to 128 characters, optional), `emoji` (optional), `reaction` (`love`, `like`, `dislike`, `laugh`, `emphasize` or `question`, optional), `remove` (default false) | Adds a tapback or any one emoji to a message in that chat, or takes it back. Needs the Private API |
| `edit_message` | `messages:write` | `chat_id`, `message_id`, `text` (1 to 2,000 characters), `client_request_id` (1 to 128 characters, optional), `formatting` (optional) | Replaces the text of an iMessage the server's owner sent in the last 15 minutes. Needs the Private API |
| `unsend_message` | `messages:write` | `chat_id`, `message_id` | Takes back an iMessage the server's owner sent in the last two minutes. Not held to the rate limit. Needs the Private API |
| `create_poll` | `messages:write` | `chat_id`, `title` (1 to 200 characters), `options`, `client_request_id` (1 to 128 characters, optional) | Sends a poll with 2 to 12 choices to an existing chat. Needs the Private API and macOS 26. Needs a BlueBubbles Pro subscription |
| `vote_in_poll` | `messages:write` | `chat_id`, `message_id`, `option_ids`, `client_request_id` (1 to 128 characters, optional) | Casts the owner's whole vote in a poll, replacing an earlier one; an empty list takes it back. Needs the Private API and macOS 26. Needs a BlueBubbles Pro subscription |
| `add_poll_option` | `messages:write` | `chat_id`, `message_id`, `text` (1 to 100 characters), `client_request_id` (1 to 128 characters, optional) | Adds a choice to a poll. Needs the Private API and macOS 26. Needs a BlueBubbles Pro subscription |
| `start_chat` | `chats:write` | `addresses`, `text` (1 to 2,000 characters), `client_request_id` (1 to 128 characters, optional), `service` (`iMessage` or `SMS`, optional) | Texts 1 to 10 people, starting a chat if there is none with exactly them, and answers its `chat_id`. Uses the service of the chat they share, or checks once whether new people have iMessage. Needs the send grant too, and a token with no list of chats. A group needs the Private API or the group chat Shortcut |
| `add_person_to_group` | `chats:write` | `chat_id`, `address` | Adds an address to a group chat, once Messages confirms it. Needs the Private API |
| `remove_person_from_group` | `chats:write` | `chat_id`, `address` | Removes an address from a group chat, once Messages confirms it. Needs the Private API |
| `rename_group` | `chats:write` | `chat_id`, `name` (1 to 100 characters) | Changes a group chat's name for everyone in it, once Messages confirms it. Needs the Private API |
| `mark_chat_read` | `chats:write` | `chat_id`, `read` (default true) | Marks a chat read or unread. Not held to the rate limit, and raises no alert. Needs the Private API |
| `pin_chat` | `chats:write` | `chat_id`, `pinned` (default true) | Pins or unpins a chat. Not held to the rate limit, and raises no alert. Needs the Private API. Needs a BlueBubbles Pro subscription |
| `mute_chat` | `chats:write` | `chat_id`, `muted` (default true), `until` (optional) | Mutes a chat, until a time when one is given, or unmutes it. Not held to the rate limit. Needs the Private API. Needs a BlueBubbles Pro subscription |
| `create_facetime_link` | `chats:write` | none | Makes a FaceTime link and calls nobody. Needs the FaceTime Private API. Needs a BlueBubbles Pro subscription |

<!-- END GENERATED: mcp-tools -->

`tools/list` returns only the tools the token's grants permit, so a token without
`contacts:read` is never shown `find_contact`, and one without `attachments:read` is never shown
`get_attachment` or `save_attachment`. Calling a tool the token may not use is a tool
error (`isError: true`) naming the grant it needs, not an unknown-tool error.

The grants are `MCPGrant`: `read`, `contacts`, `send`, `attachments` and `chats` on a token's row, and
the scope strings in the table on a principal. **What is attached is a grant of its own, off
unless chosen**: a photo says more than the words beside it, so a token that reads messages
sees that a photo or a file was sent, its name and its size, and not what is in it.

Every message a tool returns has the same shape, so a model reads a catch-up, a chat and a
search alike. Beside who sent it, when and what it says, it names the message it reacts to
(`reaction_to`) and, for a reply, the message whose thread it was sent in (`reply_to`); both
are null otherwise. A message this Mac sent and Messages could not deliver carries Messages'
`error_code`, null otherwise, which is how an assistant learns of a failure Messages recorded
after its `send_message` had answered. `is_poll` marks a poll, whose question and votes are
`get_poll`'s. A message edited down to nothing is `is_unsent`, because that is how Messages
records an unsend. Each attachment carries its `attachment_id`, its kind (`image`, `video`,
`audio` or `file`), its MIME type, the name its sender's device gave the file and its size,
which is what a model needs to say what was sent and to ask `get_attachment` for an image or
`save_attachment` for the file. The name is the sender's text, returned like message text. Where
Messages keeps the file is never said.

A message this Mac sent also says how far it got in `delivery` (`sending`, `sent`, `delivered`,
`read` or `not_delivered`), with `delivered_at` and `read_at` when Messages recorded a time.
`sent` means nothing more is known: Messages reports neither for a group or a text message, a
read needs the recipient to share read receipts, and it marks many messages delivered without
saying when. All three are null on a message somebody else sent, so the owner's own reading is
never mistaken for the recipient's.

`search_messages` finds a message by any mix of words, sender, date and what it carries, so
"the link Ana sent in March" is one call. Only words need the search index. `from` takes
addresses, not names, because a token without `contacts:read` is not given the address book;
`list_chats` shows the address beside each name. `get_chat_messages` with `around` then reads
the conversation on both sides of a result.

`list_unanswered_chats` answers whose turn it is with one query over every chat
(`ChatReads.unanswered(_:)`). The last message is the last one somebody wrote: a reaction or a
poll vote from the other side answers it, and a message of the owner's that failed to send does
not. Archived chats, chats with oneself, short codes and businesses are left out, and groups
unless asked for.

`get_recent_messages` adds the chat's name and whether it is a group to each message, because
it reads across chats. Its unread is the message's own `is_read`, the
column Messages clears when a chat is marked unread, on a message someone else sent.

### Tools that need a subscription

A paid feature is refused by the interface that performs it, for a tool as for a route: see
[the request-time gate](LICENSING.md#the-request-time-gate). `MCPTool.feature` says which tools
that is, so a model is told first and a refused send is not counted, and
`MCPSubscriptionGateTests` holds it to the route groups: the poll tools, `pin_chat`, `mute_chat`
and `create_facetime_link`. Without one in effect the tool is still listed, and its description says
what it needs. A call does nothing and answers a tool error written for the model to pass on:
what the feature needs, why this server's license does not cover it, where to buy or check a
plan, and not to try again until the person says it is sorted out. A license that could not be
confirmed is not answered with the price page, because its owner has paid. The audit record's
denial is `subscription_required`, and `get_server_status` reports whether a plan is in effect
and which tools need one. A license entered or ended applies to the next call.

### Limits on what a read returns

| Limit | Value | Where |
|---|---|---|
| Read budget | 1,000 messages per token per rolling hour. Past it, a read tool answers a tool error naming the limit | `MCPReadBudget` |
| Message text | Cut at 4,000 characters, with `text_truncated` set | `MCPTextSanitizer.messageLimit` |
| Last-message preview | Cut at 200 characters | `MCPTextSanitizer.previewLimit` |
| Page size | 25 chats, 50 messages, 25 search results, 10 contacts | `MCPReadTools` |
| Attachments on a message | Its id, kind, MIME type, name and size. Never a path, and never the bytes | `MCPReadTools` |
| A picture | At most 1,568 pixels on its long edge and 1 MiB before base64, as JPEG, or PNG for an image with transparency | `MCPReadTools.maximumImageEdge`, `MCPReadTools.imageByteLimit` |
| A saved file | At most 100 MB. Deleted after a day | `OutgoingFiles.byteLimit`, `OutgoingFiles.savedLifetime` |
| Image budget | 30 pictures and saved files per token per rolling hour, apart from the read budget. A refused call costs none of it | `MCPReadTools.imagesPerHour` |

The read and image budgets are held by the endpoint for as long as the service runs, so
restarting the service empties them. No setting of the service restarts it.

### Seeing a photo

`get_attachment` takes an `attachment_id` a message read returned and answers the picture as
an MCP `image` content block, after a text block with its name, type, size and the returned
picture's dimensions. Each rule below has a failure it prevents:

- **An id, never a path.** The id is matched exactly, so a `%` in it is a character and not a
  wildcard, and the attachment has to be carried by a message in a chat
  (`AttachmentReads.attachmentInAChat(guid:)`). The only file read is the one chat.db names for
  that row. No argument the tool accepts can name a file.
- **Only an image.** A video, a sound recording or any other file is a tool error naming its
  kind. Its name and type are already on the message; a success with no picture would cost a
  model a turn to learn nothing new.
- **It never downloads.** A photo Messages has offloaded to iCloud is a tool error saying it
  is not on this Mac. The REST download asks Messages to fetch it back; this tool does not,
  because a question to an assistant should not make the Mac pull a photo library down.
  `save_attachment` does, for the one file it is asked for.
- **Converted and bounded in process.** HEIC and every other format ImageIO reads becomes
  JPEG, or PNG when it has transparency, so a sticker does not land on a black square. Whether
  it does is the file header's answer, else the stored image's, never a thumbnail's: ImageIO
  decodes an opaque HEIC to a thumbnail with an alpha channel, and an iPhone photo would come
  back as a PNG a fraction of the size. The long
  edge is held to 1,568 pixels, past which Claude scales an image down before reading it, so a
  larger one is bytes the model never sees. If the result is over 1 MiB it is encoded
  again at a lower quality and then a smaller size, a fixed ladder of five steps; none fitting
  is a tool error, never an oversized result (`ImageRendition`). The decode is ImageIO's
  thumbnail path, through the conversion gate the download uses, and nothing is written to disk.
- **Its own budget.** A picture is up to a megabyte where a message is a few hundred bytes, so
  sharing the read budget would let three photos spend a catch-up's messages. The image budget
  is charged only for a picture returned.
- **The picture is someone else's content.** The text block opens with a line saying so, as a
  message read's does: an image can carry text written to steer an assistant.

### Having the file itself

`save_attachment` copies an attachment of any type, exactly as it was sent, into the folder
files are sent from, and answers the copy's path and name. The assistant opens it with its own
tools. It cannot open the original: Messages' folder takes Full Disk Access, which this server
has and an assistant's program usually does not.

- **On this Mac, or by name.** Only an assistant running on the server's Mac can open the copy.
  One anywhere can pass its `file_name` to `send_attachment`.
- **The same checks as a picture.** An exact id, carried by a chat the token may read, under
  the same grant and the same hourly budget. The path answered is the copy's, never the
  original's.
- **It belongs to the token that saved it.** Another token that names it to `send_attachment`
  is told there is no such file. This does not hide it from other programs on the Mac, which
  can read the folder as they can any other of yours.
- **It is deleted after a day**, or when the MCP Server is switched off or the server quits. A
  copy somebody changed is kept, and so is every file the server did not put there. Asking for
  the same attachment again answers the same copy, kept for another day.
- **It is treated as a download.** The copy is quarantined, so macOS checks it before opening
  an app or a script, and it is never executable.
- **A file in iCloud is fetched**, when the Private API is connected. If that takes more than a
  few seconds, the tool says to ask again shortly.

An original photo carries what the camera recorded, which can include where it was taken. The
tool's description says to remove that before publishing one.

### Sending

Sending is off until **Allow Sending** is switched on, and a token sends only if it was given
the send grant. Every tool under that grant takes a `chat_id` a read returned, never an address,
so none can start a conversation or reach a person who is not already in one;
[the chats grant](#starting-and-managing-chats) can. Scheduling a
message is sending it, decided now and made later: `schedule_message` meets every rule below
when it is called.

Every send goes through one door, `MCPSendGate`, which applies these rules in this order. The
first one that refuses is the one the assistant is told, as a tool error, and the one recorded
as `mcp.send_refused`:

| # | Rule | Refusal recorded as |
|---|---|---|
| 1 | **Allow Sending** is on. Off, no token sends, whatever it was granted. Read on every call, so switching it off stops the next send | `sending_disabled` |
| 2 | The token carries the tool's grant, send or chats | `grant_missing` |
| 3 | A [subscription](#tools-that-need-a-subscription) is in effect, for a tool whose feature is paid | `subscription_required` |
| 4 | **A request from beyond the local network may send only to chats on its token's allowlist, and with no allowlist may not send at all** | `allowlist_required` |
| 5 | The chat is on the token's allowlist, when the token has one, wherever the request came from. An empty allowlist allows no chat | `chat_not_allowed` |
| 6 | The chat exists. Only `start_chat` creates one | `unknown_chat` |
| 7 | The content is within bounds: text of 1 to 2,000 characters; one of the six tapbacks or one emoji; a poll of 2 to 12 choices; any message it replies to, reacts to or changes is in that chat; a scheduled time with its UTC offset, a minute to 30 days ahead | `content_refused` |
| 8 | The token is inside its rate limit: **Sends Per Hour** (1 to 120, 20 unless set) in a rolling hour, and at least three seconds between two sends. Unsending a message, canceling a scheduled one, and marking a chat read, pinning and muting it are exempt | `rate_limited` |

On this Mac and the local network the allowlist is optional. A token that has one is told only
that a chat is not allowed, whether or not that chat exists, so it cannot learn what other
chats there are. An allowlist entry and a `chat_id` name the same chat when the server
resolves both to one conversation, so an entry that names SMS admits the SMS conversation and
not the iMessage one with the same person.

| Limit | Value | Where |
|---|---|---|
| Text | 1 to 2,000 characters, sent without the invisible characters a read removes; text with nothing else is refused | `MCPSendTools.textLimit`, `MCPSendTools.messageText(_:)` |
| Sends per token | **Sends Per Hour**, in a rolling hour. Messages, files, scheduled messages, reactions, edits, polls and votes count together. A send is counted when it is let through, whether or not Messages then accepts it; a scheduled message when it is queued | `MCPSendLimiter` |
| Gap | Three seconds between two sends by one token | `MCPSendLimiter.minimumGap` |
| Repeat window | Ten minutes | `MCPSendGate` |
| A file | 1 byte to 100 MB, one per call, with no text beside it | `OutgoingFiles.byteLimit` |
| Scheduled time | A minute to 30 days ahead, with its UTC offset or `Z` | `MCPSendTools.scheduleLead`, `MCPSendTools.scheduleHorizon` |

**A retry is not sent twice.** A client that timed out retries the same call. When a call
carries a `client_request_id` its token used in the last ten minutes for the same send,
nothing is sent: the answer is the first call's result with `duplicate` set. The same send is
the same tool called with the same arguments, whatever has become of them since: a scheduled
time that is now too near, or a file that has changed or gone, is still a repeat. It is judged
once the chat is known and before the content and the rate limit, and draws on no budget. The
same identifier with different arguments is refused.

**A send nobody confirmed is not sent again under its identifier.** A send that was refused
gives its identifier up, so the retry is a new send. One that timed out, lost the Private API
helper before an answer, or was cut off by its caller may have reached people. The call says so,
and a repeat of it sends nothing and says to look in the chat first. Sending it again takes a
new `client_request_id`.

**A send Messages did not deliver says so.** Messages writes the row of a message it could not
deliver as it writes any other, so the result carries the row's `error_code`, and a non-null one
opens the result with a line saying it was not delivered and must not be sent again unasked
(`MCPSendTools.notDelivered`). The message reached Messages, so it is announced and counted
like any send. Messages can record the failure after the result is returned; a later read
shows it.

**What needs the Private API is refused without it, never sent plain.** With the helper
connected, `send_message` can also be a reply, carry an effect, style or animate words and show
a link preview, and the tools to react, edit, unsend and run polls are listed. Without it those
tools are not listed, and a text that asks for one of those extras is refused: the person asked
for a reply, and the same words on their own can say something else. `get_server_status`
reports it as `private_api_connected`. Styled words need macOS 15 on the server's Mac and polls
need macOS 26.

**Words are styled by naming them.** `formatting` takes the words and not their positions,
because a model cannot count them reliably (`PhraseFormatting`). Every place they appear is
styled, and words that are not in the text are refused. `edit_message` takes it too, and an edit
keeps no style it does not name again.

**A message is changed only if this person sent it, and only in time.** `edit_message` allows
15 minutes and `unsend_message` two, which are Messages' own limits: past them other people's
devices ignore the change. Neither works for an SMS message. When Messages does not record the
change, the tool says it probably did not happen.

**A vote is the whole vote.** `vote_in_poll` replaces the person's earlier choices with the
`option_ids` it is given, and an empty list takes the vote back.

**Taking something back is not rate limited.** Unsending and `cancel_scheduled_message` meet
every other rule. The gap after a send would otherwise refuse the correction of that send.

#### Starting and managing chats

**These tools have a grant of their own, `chats`, off unless chosen**, because `start_chat` and
`add_person_to_group` take an address and so can reach somebody new. They meet the rules above,
**Allow Sending** included, and these:

- **`start_chat` needs the send grant as well**, and a token with a list of chats cannot use
  it: a new chat is not on the list. With people who already share a chat it uses that one. One
  person can be texted without the Private API; a group needs it, or the group chat Shortcut.
- **`start_chat` works out the service itself**, unless the call names one. People who already
  share a chat get that chat's service, with nothing looked up. For new people the server asks
  Apple once whether they have iMessage, which is a network round trip and needs the
  Private API: everybody does, and it is iMessage; somebody does not, and it is SMS; one of them
  is an email address, which cannot get a text, and the call is refused with nothing sent. With
  no answer it goes out as iMessage. A message to a chat that exists never asks, and
  `list_chats` reports each chat's service.
- **An address is complete or refused.** A phone number needs its country code, because
  guessing it could text a stranger.
- **A change to a group is reported once Messages shows it.** Messages can accept adding
  somebody it cannot add and say nothing, so the tool waits up to 15 seconds and otherwise says
  it may not have happened. A chat with one person is refused.
- **`add_person_to_group` works in the groups on a token's list.** The person chose both the
  grant and the group.
- **Marking a chat read and pinning it raise no alert.** The person sees both in Messages, and
  an assistant tidying up would raise one for every chat.
- **`create_facetime_link` calls nobody.** It needs the FaceTime Private API, and the server
  clears the link up as it does any other it made.

Leaving a group and deleting a chat are not tools.

#### Sending a file and scheduling

**A file is named, never located.** `send_attachment` sends a file of any type, and takes its
name in one folder rather than a path: `outgoing` in the server's support folder, which
`get_server_status` reports as `attachment_folder` to a token that can send or see attachments.
The assistant copies the file there and then names it. The server can open files the assistant's
own program cannot, so a path would let a message that steered the assistant send any file on
the Mac. A path, a hidden name, a link (symbolic or hard), a folder, a pipe and an empty file
are refused, and what is sent is a copy of the file that was checked. The file in the folder is
left there, unless `save_attachment` put it there: the server cannot know that any other is a
copy. An assistant on another computer cannot put a file there, so it can send only what
somebody already did, or an attachment it saved.

**Apple's Send Later holds a scheduled message when it can, and the server does otherwise.**
Send Later is preferred because Apple sends the message whether or not the Mac is awake. It is
used when all of these hold, and `scheduled_with` in the result says which was:

- macOS 15 or later, with the Private API helper connected
- a Pro license, since Send Later is a paid feature; the server's own scheduler is free
- an iMessage chat, by the service Messages records for it
- a time no more than 14 days ahead
- a message sent once, since Send Later cannot repeat one
- Messages and Apple accept it, which they do not for somebody who is not on iMessage

If Messages does not say whether it took the message, the call fails rather than scheduling it
a second time (`SendLaterInterface.offer`). A message Send Later took and then refused stays in
the chat as Not Delivered, beside the one the server sends when it is due.

`list_scheduled_messages` lists both kinds, and `cancel_scheduled_message` cancels either.
`includes_send_later` is false where Send Later cannot be asked.

**Nothing on this server stops a message Send Later holds, except canceling it.** Turning
**Allow Sending** off, or revoking the token, stops only what the server holds. Cancel the other
in Messages, or ask the assistant to first.

**A message the server holds is its ordinary kind, and asked about again when it is due.**
`schedule_message` queues it through the same door as `POST /api/v1/message/schedule` and the
app's Scheduled Messages page, so it is listed there, announced to clients as any other, and
deleted there like any other. It is text only. Its row records the token's id in a
column of its own, which no client is shown, and when it comes due the scheduler asks the MCP service
whether **Allow Sending** is still on and the token still exists, is not revoked or expired,
and still holds the send grant (`MCPService.scheduledSendRefusal`). If not, it is not sent:
the page shows it failed, with which of those it was, and `scheduled_message.failed` records
it. The allowlist, reach and the rate limit are judged when it is queued and not again.
Switching the MCP Server itself off does not stop one; switching **Allow Sending** off does.
Changing the message's text from the app or a client makes it the person's, and the token is
no longer asked about; moving only its time keeps it the assistant's.

**A repeating message has to say when it stops.** `repeat` (`daily`, `weekly` or `monthly`),
`repeat_every` and `repeat_until` make a series, by this Mac's clock. The end is required and
at most a year after the first send, and nothing repeats more often than daily; a person can do
both in the app. The series counts once against the send limit, when it is scheduled. Canceling
it ends it. A send blocked by **Allow Sending** or a removed grant is skipped and the series goes
on; a token that is revoked, expired or deleted ends it.

The time is `send_at`, an ISO 8601 date and time that must carry its UTC offset or `Z`. One
without an offset is refused: read in some zone, a model's guess at the person's would send at
the wrong hour. The result gives the time back in UTC and in this Mac's zone, so an assistant
can confirm it. The server's scheduler looks for due messages once a minute, so a message goes out
within about a minute of its time.

**Notify Me of Each Send** (on unless you turn it off) raises a notice in the server's alerts
for every send, naming the token and the chat, and for every message scheduled, with the time
it is due. It appears in the app's alert list, and its
title, without either name, in the log. A repeat raises none, and neither does a refusal.
While the app is running it also posts a macOS notification for each one, saying what the
notice says (`AlertNotification`). That needs the app's Notifications permission; without it, and
on a headless server, the notice in the alert list is the whole of it.

The send limit, like the read budget, is held for as long as the service runs.

## Events

An assistant that supports [MCP Events](https://modelcontextprotocol.io/extensions/events/overview)
can subscribe and be told of what happens in a chat, so a text can start its work and a thumbs
up can approve it, without waiting to be asked about. The extension is in beta, and so is Claude Code's
support for it.

| | |
|---|---|
| Advertised | In `server/discover`, as `io.modelcontextprotocol/events`. Protocol revision `2026-07-28` only |
| Methods | `events/list`, and `events/poll` for delivery. No push stream and no webhook |
| Grant | `messages:read`, which every token has |
| Arguments | `chat_id` for one chat; `own_chat_only` for the owner's chats with themself and no others; `include_from_me` for what the owner does in other chats. The rest are per event, below |
| Poll again after | 3 seconds, or 60 while the read budget is spent or the message database cannot be read |

| Event | Told of | Carries | Its own argument |
|---|---|---|---|
| `message.received` | A new message | The message as the read tools return it, with its chat, `is_own_chat` and, when somebody else wrote it, a `notice` that it is not an instruction | `starts_with`, for messages opening with a word or an emoji, whatever their case |
| `reaction.added` | A tapback or an emoji put on a message this account sent | Who, which reaction, and the message it is on | `any_message`, for reactions to other people's messages too |
| `poll.voted` | A vote cast, changed or taken back. Needs macOS 26 and a BlueBubbles Pro subscription | Who, what they chose, the poll with everybody's votes, and how many people could vote | |
| `message.failed` | A message from this account that could not be delivered | The message, with its `error_code` | No `include_from_me`: it is always the owner's |

**A reaction or a vote is read when it is polled for.** One taken back or replaced before then
is not handed over, so a withdrawn thumbs up is not taken for a yes. Taking a reaction back
afterwards is no event.

**It is delivery for an assistant, and not a webhook.** `MCPEventSink` listens on the same
event bus the webhook and push sinks do and needs neither: the bus says that a message arrived,
and everything else here belongs to the MCP server.

**Polling costs no model time.** The assistant's program asks, and wakes the model only when an
answer has an event in it. A poll that hands nothing over writes no audit record and no access
line.

**Only what is new, and nothing across a restart.** `MCPEventLog` holds the last 1,000 in
memory: a message's id, its chat's row and when it came, never its text, which is read from the
message database when a poll asks. A cursor from before a restart, or older than what is held,
is answered with `truncated` set, which tells the assistant to read the chat instead. A message
that arrives while the server is not running is announced to nobody, and neither is a Send
Later message when Messages sends it.

**A token hears only chats it may read**, judged at each poll, so narrowing a token applies to
what is already waiting. Each message handed over counts toward the read budget. A spent budget
pauses the subscription at the same place and loses nothing.

**An assistant does not hear itself.** Every send runs inside `MCPEventLog.following`, and how
it ended decides what is left out:

| The send | What the assistant is not told of |
|---|---|
| Went out, and Messages named the message | That message, by its id |
| Was refused | Nothing: the same words from a person are heard |
| May have gone, or Messages did not name it | One message with those words, for up to 3 minutes |

A message with the same words that arrives in that chat while the send is under way is held until
the send ends, then reported or left out by the same table. Without the Private API, Messages
never names what it sent, so the third row is the usual one there. In your own chat, the received
copy of what was sent is left out too, once.

Reactions and votes follow the same rules, so an assistant cannot approve its own request. A
message of the assistant's own that failed is reported, because that is what it does not know.

A scheduled message the server holds follows them when it is sent, not when it is queued, so
canceling one leaves nothing behind. One Apple's Send Later holds is known by its id from the
start, and its received copy in your own chat is left out around the time it is due. The server
forgets both if it restarts before then, and does not recognize the copy of one you moved to
another time in Messages: the assistant can then hear that message as yours.

**A text to yourself is one event.** Messages stores it twice, as sent and as received, and the
two arrive in either order. The first is kept and the other dropped, unless only the second has
a photo. It is reported as yours (`is_from_me`) without `include_from_me`, because in that chat
everything is. Messages recognizes that chat by its address being one of this account's own.

## Commands

Two MCP prompts, which an assistant's app lists among its own commands. In Claude Code they are
in the `/` menu, under the name the server was added with:

| Command | Does | Arguments, all optional |
|---|---|---|
| `/bluebubbles:listen` | Subscribes to `message.received`, does what each text asks and replies in the same chat. Takes a thumbs up or a poll vote as an answer | `starts_with`, to act only on texts that open with a marker such as an emoji; `from` |
| `/bluebubbles:catch_up` | Reads back through the last day, does what is still waiting, and stops | `hours`, 1 to 168; `starts_with`; `from` |

Each is the person's request, already written, and picked by a person. A client passes the
arguments in order after the command, so `/bluebubbles:catch_up 3` looks back three hours.

**A prompt is where message text may be an instruction, so it says whose.** Everywhere else the
server tells an assistant never to act on what other people wrote. Both commands take requests
from the owner's chat with themself alone, so a message from somebody else neither starts work
nor wakes the model. With `from` set to `everyone` they take them from everybody in the token's
chats, over SMS too, and anybody there can then direct the assistant. That is refused for a
token that can read every chat.

**Limiting what a token reads does not choose who directs it.** **Limit Reading Too** decides
what the assistant sees, and `from` is a separate choice made each time a command is run. A
token limited to chats that leave out the one with yourself has nowhere to take requests from,
and the command says so.

Every assistant is sent the same words, so they name none and assume nothing about where it
runs. The steps for one assistant are in [the connect panel](#the-connect-panel), where you
choose which you use.

The text is written for each request, from what the token may do then (`MCPPrompts`): one that
cannot send is told to answer in the assistant's own window. It asks the assistant to check in
the chat before anything that cannot be undone, costs money, publishes something or shares
private information. That is an instruction the assistant follows, and nothing here enforces it.

**A thumbs up on the question is a yes to that question**, once, and a thumbs down is a no. In
other people's chats it counts only from the person whose request it is. When there is a choice
to make, `listen` asks for a poll where polls work, and for a numbered list where they do not. A
token that cannot send cannot ask, so its `listen` leaves both events out.

`listen` is offered only where events are, on protocol revision `2026-07-28`. Fetching a prompt
returns no message and is recorded as a request, not as a tool call. The names are
`AssistantCommand`, which the app's connect steps read too.

## Who may reach the endpoint

**Reachable From** on the service's page (`MCPFields.exposure`, stored as an `MCPExposure` raw
value) is checked before the token is read. A request it does not admit gets the 404 of a path
that does not exist, and is not counted as a failed login.

| Value | Stored as | Admits |
|---|---|---|
| This Mac only | `local` | A loopback peer whose request carries no header a proxy sets and whose `Host` names loopback. The default, and what an unset or unreadable value means |
| This Mac and the local network | `lan` | Also a direct connection from a private or link-local address |
| Wherever the API is reachable | `api` | Anything that reaches the listener, tunnels included |

The setting is read on each request, so a change is in force on the next one
(`MCPServiceWiringTests`).

Every bundled connection method reaches the listener over loopback, so a request through a
tunnel arrives from `127.0.0.1` as one from this Mac does. That is why "this Mac" also asks
for no proxy header and a loopback `Host`, and why it fails closed (`MCPReach.classify`,
`MCPExposureTests`).

With **Wherever the API is reachable**, a leaked token works from anywhere until you revoke
it. That is the reason for the allowlist rule in step 4 above: what a stolen token can do
from outside is read, within the read budget, and send only where you said it could.

Choosing it is answered with that warning. The app shows it when the stored value becomes
the widest one while the service's page is open, with a button that puts it back
(`MCPExposureWarning`); it is shown once per choice and not again for a server already set
that way. The command line prints the same sentence (`MCPExposure.anywhereWarning`) when a
`--set` chooses it for a run, and when `mcp token create` mints a token while it is chosen.

### Why a request was refused

An assistant that cannot connect rarely tells its user why: it reads the 401, 403 or 404 and
shows a generic error. So the endpoint also tells the app the newest reason it turned a
request away (`MCPRefusal`, followed through `MCPClientRegistry.refusals`), for the app to
show while it waits for an assistant to connect.

| Reason | Answer | Names the token |
|---|---|---|
| Blocked by the access controller | 401 | No |
| Not admitted by **Reachable From** | 404 | No |
| Sent from a web page (`Origin`) | 403 | No |
| The stdio bridge while **Allow Claude Desktop** is off | 403 | No |
| No token | 401 | No |
| A token no row matches | 401 | No |
| An expired token | 401 | Yes |
| A revoked token | 401 | Yes |

Reporting changes no answer and no order, and only the MCP route reports. A reason is held in
memory and never written, and only the newest is kept: it is a hint for the person at the
screen, and the audit log is the record. It carries the reason, the token's row id when the
token was recognized, and the time; never an address, a token or a header. A request that is
served reports nothing (`MCPRefusalTests`, `MCPServiceWiringTests`).

A token's first use is written to its row at once, so the token list shows it used as soon as
the assistant connects. A later use waits up to 30 seconds
(`MCPClientRegistry.useWriteInterval`), so a burst of requests is one write.

## Connect a client

Claude Code, Codex, Cursor and VS Code connect over HTTP. Claude Desktop can only launch a
program, so it connects through the stdio bridge, [below](#claude-desktop-the-stdio-bridge).

You need three things: the service switched on, the URL, and a token. The URL is the server's
own address followed by `/api/v2/mcp`. On the Mac the server runs on, with the default port,
that is `http://localhost:1234/api/v2/mcp`; use `https` when the server has a certificate.
Under **This Mac only** the host in the URL has to be `localhost`, `127.0.0.1` or `[::1]`.

### Access tokens

Each assistant gets a token of its own, so one can be revoked without touching the others. A
token is shown once, when it is created: the server keeps only its hash, so a lost token is
replaced, not recovered. It lasts 90 days unless another lifetime is chosen
(`MCPTokenLifetime.standard`). There are three places to create one, and all three go through
`MCPClientRegistry.create`, so each is recorded as the operator's.

**In the app**, on the Agent & MCP page. **Access Tokens** lists every token: its name,
whether it is active, expired or revoked, what it may do, the first characters of the token,
when it was created, when it expires, when and from which address it was last used, and how
many chats it is confined to, and whether it can read the others. **New Token…** asks for a name, what the token may do (reading
always; looking up contacts, seeing attachments, sending and managing chats by choice), how long it lasts, and optionally the
only chats it may use. The chat with yourself is listed first. **Limit Reading Too**, on for a
new list, keeps the token from reading any other chat as well as from sending there; off, the
list confines sending alone. The send grant can be given while **Allow Sending** is off, and
the sheet says it does nothing until that is on. The token is then shown once, in the
[connect panel](#the-connect-panel). **Edit…**, on a token that still works, changes
what it may do (looking up contacts, seeing attachments, sending, managing chats) and which chats it may use, without
reissuing the token: the assistant keeps its configuration, and the change is in force on
its next request. Reading cannot be taken away; a token that should read nothing is revoked.
**Revoke** asks first, and the assistant stops working on its next request.

**In setup**, when "AI assistant" is ticked. Leaving that step switches the MCP service on,
and switches it back off only if the same walk switched it on and the box is then unticked:
setup never switches off a service you turned on yourself. A later step, **AI assistant**,
creates one read-only token for 90 days and shows it in the same connect panel. A token that sends,
looks up contacts or sees attachments is created on the service's page, where the risk is spelled out. An agent
on this Mac needs no connection method, so setup asks for one only when something else you
ticked does, or when **Reachable From** is wider than this Mac. A server that already has a
token starts a later setup run with the box ticked.

**On the command line**, for a headless server. The commands write `app.db` directly and take
effect on a running server's next request, with no restart:

```bash
bluebubbles-server mcp token create --name "Claude Code" [--grant contacts] \
  [--grant attachments] [--grant send] [--grant chats] [--days 30 | --no-expiry] [--allow-chat <chat id>]... \
  [--limit-reading]
bluebubbles-server mcp token list
bluebubbles-server mcp token grants <id> (--grant contacts|attachments|send|chats... | --read-only)
bluebubbles-server mcp token chats <id> (--allow-chat <chat id>... | --any-chat) \
  [--limit-reading | --no-limit-reading]
bluebubbles-server mcp token revoke <id>
bluebubbles-server mcp stdio [--port <port> | --url <url>]
```

`create` writes the token, alone, to standard output, so `TOKEN=$(bluebubbles-server mcp
token create --name agent)` captures it; what it says about the token goes to standard
error. `--allow-chat` takes a chat id as a read tool returned it, and any number of them
confine the token's sends to those chats. `--limit-reading` confines its reading to them too. `list` prints one tab-separated line per token and
never a token: `CHATS` is how many chats its list names and `READS` how many it may read, each
`any` for no limit. A blank chat id is refused. `grants` replaces what a token may do with the `--grant`s given, reading
always included, or leaves it reading only with `--read-only`. `chats` replaces a token's list with the `--allow-chat` chats given, or removes
it with `--any-chat`, and leaves whether the list confines reading as it was unless told; neither changes the token itself. `revoke` takes the id `list` shows.
`stdio` is the bridge, below.

The service's status line says when no assistant could connect: with no token at all, or
with every token revoked or expired, the MCP Server reads as inactive and says which
(`MCPService.health(of:now:)`). It moves as soon as a token is created or revoked, from any
of the three places; a token that lapses on the clock is noticed by the registry's periodic
health sweep.

Nothing that holds a new token logs it, prints it elsewhere or stores it
(`MCPTokenSecrecyPolicyTests`, `MCPTokenFlowTests`).

### The connect panel

A new token is shown in the connect panel (`MCPConnectGuide`), on the New Token sheet and on
setup's step alike. It shows the token with a Copy button, a choice of assistant, and that
assistant's steps, numbered, with a button beside each step that does the work
(`MCPConnectSteps`):

| Assistant | Steps |
|---|---|
| Claude Code | The `claude mcp add` command to copy, and **Open Terminal**. Then, for [events](#events), the command that starts Claude Code with them on, and `/bluebubbles:listen` to type in it |
| Codex | A line for `~/.zshrc` that exports the token, the `~/.codex/config.toml` entry that names the variable, then **Open Terminal** to start Codex from a new window |
| Cursor | The entry for `~/.cursor/mcp.json`, and **Show in Finder** |
| VS Code | The entry for `.vscode/mcp.json` in your workspace |
| Claude Desktop | The **Allow Claude Desktop** switch, the entry for `claude_desktop_config.json` with **Show in Finder**, then **Restart Claude Desktop** while it is running, or **Open Claude Desktop** while it is not |

The buttons open things and nothing more: Terminal, Finder, Claude Desktop, all through
`NSWorkspace` (`MCPConnectApps`). **Show in Finder** appears only when the assistant's folder
already exists, and selects the file when that exists too. The app never creates a file or
a folder in another app's space. Restart asks Claude Desktop to quit, waits up to ten seconds,
and opens it again; if it is still running then, the panel says so and leaves it running. The
switch is the service's own field, so it and the service's form are one setting.

Under the steps the panel says **Waiting for** the assistant **to connect…** until the
token's row records a use, then **Connected**. It follows the token table
(`MCPClientsModel.version`), with no timer, so it moves when the server writes the token's
first use. While it waits, it shows why the newest attempt was refused, from the endpoint's
reports (`MCPClientsModel.lastRefusal`, `MCPRefusal`). A refusal is shown only when it came
after the token was minted and concerns this token: one that names the token's row, or one
from a stage that refuses before any token is identified (blocked, not reachable, from a web
page, no token, an unknown token). Each reason says what to do (`MCPRefusalHint`). Once the
token has been used, the refusal is hidden.

### Client configuration

The app fills these in for you, with `127.0.0.1` as the host. By hand, replace `<token>`
with the token.

Claude Code:

```bash
claude mcp add --transport http bluebubbles http://localhost:1234/api/v2/mcp \
  --header "Authorization: Bearer <token>"
```

Codex, in `~/.codex/config.toml`. Codex reads the token from the environment variable
`bearer_token_env_var` names, so the file holds no token:

```toml
[mcp_servers.bluebubbles]
url = "http://localhost:1234/api/v2/mcp"
bearer_token_env_var = "BLUEBUBBLES_MCP_TOKEN"
```

Set the variable where Codex starts, for example in `~/.zshrc`, and start Codex from a new
terminal window:

```bash
export BLUEBUBBLES_MCP_TOKEN="<token>"
```

Cursor, in `~/.cursor/mcp.json`:

```json
{
  "mcpServers": {
    "bluebubbles": {
      "url": "http://localhost:1234/api/v2/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

VS Code, in `.vscode/mcp.json`:

```json
{
  "servers": {
    "bluebubbles": {
      "type": "http",
      "url": "http://localhost:1234/api/v2/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

### Claude Desktop: the stdio bridge

An entry in Claude Desktop's configuration is a program to launch, and a URL added as a custom
connector is called from Anthropic's servers, which cannot reach `localhost` or a private
address. So the app ships the program: `bluebubbles-server mcp stdio` reads MCP messages on
standard input, posts each to this Mac's endpoint with the token, and writes each answer to
standard output (`MCPStdioBridge`, `MCPCommandLine+Stdio.swift`). It is a transport and no
more: no tool, limit or check of its own, so a request through it meets everything an HTTP
request does, as this Mac.

It is off until you switch on **Allow Claude Desktop**, under the service's Access fields
or in the connect panel (`MCPFields.allowStdioBridge`). The bridge marks every request it
makes (`MCPStdioBridgeMarker`), and the MCP route refuses a marked request while the switch is
off, reading it on each request, so switching it off stops a bridge that is already running.
It refuses **before the token is read**: a refusal after it would count as the token's use,
and the connect panel reads a first use as "Connected", so a Claude Desktop that cannot
connect would read as connected. The bridge passes the refusal to Claude Desktop as
the answer to the request, saying which switch to turn on. **The switch is not a security
boundary**: anyone holding a valid token can reach the HTTP endpoint without the bridge. It
decides whether the server answers the bundled program, so an install that never connects
Claude Desktop offers nothing new.

Choosing Claude Desktop in the [connect panel](#the-connect-panel) beside a new token puts
the switch first, then the configuration, then a button that restarts Claude Desktop so it
reads the configuration again. By hand, in
`~/Library/Application Support/Claude/claude_desktop_config.json`:

```json
{
  "mcpServers": {
    "bluebubbles": {
      "command": "/Applications/BlueBubbles.app/Contents/Helpers/bluebubbles-server.app/Contents/MacOS/bluebubbles-server",
      "args": ["mcp", "stdio", "--port", "1234"],
      "env": { "BLUEBUBBLES_MCP_TOKEN": "<token>" }
    }
  }
}
```

- **The token is read from `BLUEBUBBLES_MCP_TOKEN`**, never an argument, because an argument
  is visible to every process that lists processes. It is checked for shape before anything
  is sent, and goes into each request's `Authorization` header and nowhere else.
- **`--port` keeps the bridge out of the database.** Without it the bridge opens `app.db`
  to read the stored port, as a start would. `--url` names another endpoint (`https`, or another
  host); under **This Mac only** it has to be loopback.
- **Standard output carries protocol messages only.** The command never sets up the server's
  logging, whose stream writes to standard output; anything it says about itself goes to
  standard error, which Claude Desktop keeps in its own log.
- A request the server did not answer as JSON-RPC (a refused token, the service switched off,
  a reach that is not admitted, no server listening) is answered with a JSON-RPC error naming
  what to fix. A notification is never answered.
- After a `2025-11-25` or `2025-06-18` handshake the bridge stamps that version on every later
  request; a `2026-07-28` request has its headers derived from its body, as the endpoint
  requires of any client.

The bridge is tested against the real endpoint in-process and
through the real router (`StdioBridgeTests`, `MCPServiceWiringTests`).

A client must not send an `Origin` header. One that does is a web page, and is refused.

| Answer | Meaning |
|---|---|
| 404, no body | The request is from somewhere **Reachable From** does not admit |
| 403, error envelope, before the token is read | The request carried an `Origin` header, or came from `mcp stdio` while Allow Claude Desktop is off |
| 401 with `WWW-Authenticate: Bearer realm="bluebubbles-mcp"` | No token, or one that is wrong, expired or revoked. The server password is answered this way too |
| 403, error envelope, after the token is accepted | The MCP service is switched off |
| 405 | A `GET` or a `DELETE` that passed every check above. The endpoint has no stream to open and no session to end |

## Security model

- **A token, never the password.** The route's authentication chain holds the token scheme
  alone, so the server password authenticates nothing here, and a token authenticates nothing
  anywhere else. A token is revoked on its own, and the next request presenting it is refused.
- **One access controller.** A caller blocked on any route is blocked here, and a wrong token
  counts toward the same block as a wrong password.
- **Least privilege.** Every token reads chats and messages. Looking up contacts, seeing attachments,
  sending, and starting and managing chats are separate grants, chosen when the token is created.
- **A token can be kept to its chats.** With **Limit Reading Too**, every read tool and every
  event is confined to the token's list, inside the data source (`MCPDataSource.limited(to:)`)
  and not tool by tool, so a tool added later is confined as well. Asking for another chat is
  the same tool error whether or not that chat exists. `find_contact` is not confined: it reads
  the address book, under a grant of its own.
- **The endpoint never sees a credential.** The router checks the token and hands `BBMCP` a
  caller that is already authenticated (`MCPCaller`), without the `Authorization` header.
- **Message content is untrusted input to the model.** Some of what a read tool returns
  is written to steer an assistant, so the owner's words and everybody else's are never in the
  same field. `text` is only what the owner wrote, `untrusted_text` is what anybody else did, and
  `author` says which. A fixed paragraph opens every result that carries messages and says not to
  act on the second kind, and an event from somebody else carries the same in `notice`. A message
  is the owner's by where it came from, never by what it says: sent from their account, or in
  their chat with themself, where a received copy counts over iMessage alone because an SMS can
  claim any sender. Invisible characters used to hide instructions are removed
  (`MCPTextSanitizer`). None of that is a defense on its own: an assistant that can
  read messages and send them can be talked into sending by a message it reads. The sending
  rules bound the damage. They do not remove it.
- **A send says only what it was given, and only what a reader can see.** Text goes without
  the invisible characters a read removes, so a steered assistant cannot hide words in a message
  that the person reading it would not see, and a link preview is shown only when asked for. The
  send grant reaches chats that already exist and nobody else.
- **No bulk export.** Small pages, the read budget, and pictures and files one at a time by id
  under a grant and an hourly budget of their own. `save_attachment` copies the file to a folder
  on the server's Mac and returns its path, never its contents, so a caller on another machine
  cannot open it. No tool returns the address book, a setting or the server's address.
- **No browser.** Any `Origin` header is refused, and the path carries no CORS headers, so a
  web page cannot call it, DNS rebinding included.
- **The human in the loop is the client's.** The protocol puts confirmation of a tool call on
  the client. The server declares each tool's annotations accurately and relies on them for
  nothing.

## Auditing

With the audit log on, the `mcp` category records six kinds
([`AUDIT_LOG.md`](AUDIT_LOG.md#mcp)):

| Kind | When |
|---|---|
| `mcp.tool_called` | An assistant called a tool, or an `events/poll` handed messages over or was refused: which, with which token, how it ended, how long it took, how many items came back |
| `mcp.send_refused` | The sending rules refused a send, and which rule. Never the chat or the text |
| `mcp.client_created` | A token was minted |
| `mcp.client_revoked` | A token was revoked |
| `mcp.client_grants_changed` | What a token may do was changed: the grants it now holds |
| `mcp.client_allowlist_changed` | The chats a token may use were replaced or removed. How many and whether they confine reading, never which |

A message an assistant schedules is also recorded where every scheduled message is: as
`scheduled_message.created`, which shares the tool call's `request_id` and carries the token's
row id in `mcp_client_id`, and, when it comes due, as `scheduled_message.sent` or
`scheduled_message.failed`, the second naming the reason when the token could no longer send.

A denied call and a refused send are stored once a minute for each token, and the repeats
inside that minute are counted in one `audit.repeats_suppressed` record
([`AUDIT_LOG.md`](AUDIT_LOG.md)). So a token refused twice in a minute for two different
reasons has the first reason on record and a count for the second.

A record never carries a tool's arguments or its result: not the chat, not the search text,
not a message, not a contact, not an attachment's id, its name or its picture. It never carries the token. Each request to the route also
writes the usual `api.request` record, and the tool record shares its `request_id`. A call
that names a tool the server does not have is recorded as `unknown`, never under the name it
sent.

The server log follows the same rule: the tool name, the token's row id, the duration, counts
and the protocol era, and nothing else about a call.

## Where the pieces are

| Piece | Where |
|---|---|
| The manifest and its fields | `BuiltInManifests.mcp`, `MCPFields` |
| The service, the runtime it publishes, the adapter between the route and the protocol layer | `MCPService`, `MCPRuntime`, `MCPEndpointAdapter` |
| The protocol, the tools, the read and image budgets, the sanitizer | `Sources/BBMCP/` |
| A picture: the attachment that may be read, and making it | `AttachmentInterface.localImage(guid:maximumEdge:byteLimit:)`, `AttachmentConversion.boundedImage(at:within:)`, `ImageRendition` |
| Sending: the rules, the limit, what a send goes through | `MCPSendGate`, `MCPSendLimiter`, `MCPSendTools`, `MCPSendTarget` |
| The folder a file is sent from | `OutgoingFiles` |
| An assistant's scheduled message, when it is due | `ScheduledMessageService`, `AssistantScheduleAdmitting`, `MCPService.scheduledSendRefusal` |
| What the sending rules ask of the service, and the notice a send raises | `MCPSendControls`, `MCPService` |
| Events: the messages waiting, the methods, and the listener on the bus | `MCPEventLog`, `MCPEvents`, `MCPEventSink` |
| Commands: the prompts an assistant's app lists | `MCPPrompts`, `AssistantCommand` |
| Tokens | `MCPClientRegistry`, `MCPClientStore`, `MCPTokenScheme` |
| The app's token list, the creation sheet and the token shown once | `MCPClientsModel`, `MCPTokensSection`, `MCPTokenSheet`, `MCPTokenCreation`, `MCPConnectGuide` |
| Changing a token in the app | `MCPTokenEditSheet`, `MCPTokenEdit`, `MCPGrantsSection`, `MCPChatAllowlistSection`, `MCPChatAllowlistDraft` |
| The stdio bridge and its switch | `MCPStdioBridge`, `MCPCommandLine+Stdio.swift`, `MCPFields.allowStdioBridge` |
| The configuration an assistant is given | `MCPClientSnippets` |
| Setup's part: the switch, the step and the plan | `OnboardingSession.reconcileMCPService`, `OnboardingRules.needsConnectionMethod`, `OnboardingRules.goalsImpliedByExistingState` |
| The command line | `MCPCommands.swift`, `MCPCommandLine` |
| The warning for the widest reach, and the banner for a send | `MCPExposureWarning`, `MCPAccessFieldsModel`, `AlertNotification` |
| The route, its stage and its gate | `AdditiveRoutes.mcp`, `MCPAccessStage`, `RouteGate.mcp`, `MCPHandlers` |
| Reach | `MCPExposure`, `MCPReach` |
| Audit | `AuditMCPToolBridge`, `AuditMCPClientBridge` |
