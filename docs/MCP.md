# The MCP server

This server speaks the [Model Context Protocol](https://modelcontextprotocol.io) on one route
of its own API, so an AI assistant can list chats, read and search messages, look up contacts
and, when you allow it, send. This page is the reference for that surface: the tools, what
each is allowed to return, who may reach the endpoint, how a client connects, and what is
recorded.

The credential and the order of checks a request meets are in
[`AUTH.md`](AUTH.md#mcp-access-tokens). Why it is one route on the existing listener is in
[the MCP decision](../.claude/docs/decisions/mcp.md).

## What it is

| | |
|---|---|
| Endpoint | `POST /api/v2/mcp` on the server's own listener. `GET` and `DELETE` answer 405 |
| Transport | Streamable HTTP, stateless, JSON responses only. No session id, no event stream, no stdio |
| Protocol revisions | `MCPProtocolVersion.supported`: `2026-07-28`, and `2025-11-25` and `2025-06-18` for a client that opens with `initialize` |
| Credential | An MCP access token, sent as `Authorization: Bearer <token>`. The server password is refused here, and a token is refused on every other route |
| Service | `app.bluebubbles.integration.mcp` (`BuiltInManifests.mcp`), under Integrations as **MCP Server**. Off until you switch it on |
| Cost | Free. No route, tool or grant asks for a subscription |

The route is mounted on every server. Whether anything answers it is the service: `MCPService`
publishes the endpoint when it starts and withdraws it when it stops, and the route's gate
asks for it on each request. With the service off, a request that passes every other check
gets a 403 saying the MCP server is switched off. Switching the service on or off restarts
nothing else.

The protocol layer is `BBMCP`, which reads through the same interfaces every REST route uses
and never opens the message database itself: it cannot import a reader, because
`mcp-reads-through-the-interfaces` in `Tools/package-graph/check.py` refuses the edge, and
`MCPLayeringPolicyTests` refuses SQL in its source. It offers tools only:
no resources and no prompts.

## Tools

Every tool the server registers (`MCPToolRegistry.standard`), generated from the registry by
`swift run bb-docs emit`: the grant's scope string, the input from the tool's `inputSchema`, and
what it returns from its `reference`.

<!-- BEGIN GENERATED: mcp-tools (swift run bb-docs emit) -->

| Tool | Grant | Input | Returns, and its limits |
|---|---|---|---|
| `get_server_status` | `messages:read` | none | The server version, the macOS version, whether search covers recent messages, whether reactions are available, what this token may do, and what is left of its read budget and its send budget. Nothing about how to reach the server |
| `list_chats` | `messages:read` | `cursor` (optional), `limit` (1 to 25, default 10) | Chats, most recently active first, archived ones left out. Each has its `chat_id`, name, participants, service, and a preview of the last message cut at 200 characters |
| `get_chat_messages` | `messages:read` | `chat_id` (1 to 512 characters), `before` (optional), `limit` (1 to 50, default 20) | One chat's messages, newest first. Counts toward the read budget. An unknown chat is a tool error |
| `search_messages` | `messages:read` | `query` (3 to 200 characters), `chat_id` (1 to 512 characters, optional), `cursor` (optional), `limit` (1 to 25, default 10) | Messages whose text contains the query, newest first, reactions left out. The query is literal: a `%` or `_` in it is that character, not a wildcard. Counts toward the read budget. Says in the result when the search index is off or still building, because a search then misses most messages sent on macOS 26 and later ([`SEARCH.md`](SEARCH.md)) |
| `find_contact` | `contacts:read` | `query` (2 to 100 characters) | At most 10 contacts: a name and its addresses. The name is the one every other surface gives the contact (`ContactInterface.displayName(for:)`), so it is null for a contact filed under a family name alone, which is still found. Answers without Full Disk Access, where every message tool is a tool error: contacts are not in chat.db. A tool error while the Contacts integration is off |
| `send_message` | `messages:write` | `chat_id`, `text` (1 to 2,000 characters), `client_request_id` (1 to 128 characters, optional) | Sends text to an existing chat. No subject, effect, attachment or link preview. Answers the new message's `message_id` and `sent_at`. Listed only while **Allow Sending** is on |
| `react_to_message` | `messages:write` | `chat_id`, `message_id`, `reaction` (`love`, `like`, `dislike`, `laugh`, `emphasize` or `question`), `client_request_id` (1 to 128 characters, optional) | Adds a tapback to a message in that chat. Needs the Private API: listed only while **Allow Sending** is on and the helper is connected |

<!-- END GENERATED: mcp-tools -->

`tools/list` returns only the tools the token's grants permit, so a token without
`contacts:read` is never shown `find_contact`. Calling a tool the token may not use is a tool
error (`isError: true`) naming the grant it needs, not an unknown-tool error.

The grants are `MCPGrant`: `read`, `contacts` and `send` on a token's row, and the scope
strings in the table on a principal.

### Limits on what a read returns

| Limit | Value | Where |
|---|---|---|
| Read budget | 1,000 messages per token per rolling hour. Past it, a read tool answers a tool error naming the limit | `MCPReadBudget` |
| Message text | Cut at 4,000 characters, with `text_truncated` set | `MCPTextSanitizer.messageLimit` |
| Last-message preview | Cut at 200 characters | `MCPTextSanitizer.previewLimit` |
| Page size | 25 chats, 50 messages, 25 search results, 10 contacts | `MCPReadTools` |
| Attachments | A count and a kind (`image`, `video`, `audio`, `file`). Never bytes, a file name or a path | `MCPReadTools` |

The read budget is held by the endpoint for as long as the service runs, so restarting the
service empties it. No setting of the service restarts it.

### Sending

Sending is off until **Allow Sending** is switched on, and a token sends only if it was given
the send grant. Both tools take a `chat_id` a read returned, never an address, so neither can
start a conversation or reach a person who is not already in one.

Every send goes through one door, `MCPSendGate`, which applies these rules in this order. The
first one that refuses is the one the assistant is told, as a tool error, and the one recorded
as `mcp.send_refused`:

| # | Rule | Refusal recorded as |
|---|---|---|
| 1 | **Allow Sending** is on. Off, no token sends, whatever it was granted. Read on every call, so switching it off stops the next send | `sending_disabled` |
| 2 | The token carries the send grant | `grant_missing` |
| 3 | **A request from beyond the local network may send only to chats on its token's allowlist, and with no allowlist may not send at all** | `allowlist_required` |
| 4 | The chat is on the token's allowlist, when the token has one, wherever the request came from. An empty allowlist allows no chat | `chat_not_allowed` |
| 5 | The chat exists. No tool creates a chat or adds a recipient | `unknown_chat` |
| 6 | The content is within bounds: text of 1 to 2,000 characters; one of the six tapbacks, on a message that is in that chat | `content_refused` |
| 7 | The token is inside its rate limit: **Sends Per Hour** (1 to 120, 20 unless set) in a rolling hour, and at least three seconds between two sends | `rate_limited` |

On this Mac and the local network the allowlist is optional. A token that has one is told only
that a chat is not allowed, whether or not that chat exists, so it cannot learn what other
chats there are. An allowlist entry and a `chat_id` name the same chat when the server
resolves both to one conversation, so an entry that names SMS admits the SMS conversation and
not the iMessage one with the same person.

| Limit | Value | Where |
|---|---|---|
| Text | 1 to 2,000 characters | `MCPSendTools.textLimit` |
| Sends per token | **Sends Per Hour**, in a rolling hour. Messages and reactions count together. A send is counted when it is let through, whether or not Messages then accepts it | `MCPSendLimiter` |
| Gap | Three seconds between two sends by one token | `MCPSendLimiter.minimumGap` |
| Repeat window | Ten minutes | `MCPSendGate` |

**A retry is not sent twice.** A client that timed out retries the same call. When a call
carries a `client_request_id` its token used in the last ten minutes for the same send,
nothing is sent: the answer is the first call's result with `duplicate` set. A repeat is
answered before the rate limit and draws on no budget. The same identifier with different
content is refused. A send that failed releases its identifier, so the retry is a new send.

**Notify Me of Each Send** (on unless you turn it off) raises a notice in the server's alerts
for every send, naming the token and the chat. It appears in the app's alert list, and its
title, without either name, in the log. A repeat raises none, and neither does a refusal.
While the app is running it also posts a macOS notification for each one, saying what the
notice says (`MCPSendBanner`). That needs the app's Notifications permission; without it, and
on a headless server, the notice in the alert list is the whole of it.

The send limit, like the read budget, is held for as long as the service runs.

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

## Connect a client

The server speaks HTTP only. A client that can launch only a stdio server needs a bridge such
as `mcp-remote` in front of the URL. Claude Desktop is one: an entry in its configuration
file is a program to launch, and a URL added as a custom connector is called from Anthropic's
servers, which cannot reach `localhost` or a private address.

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

**In the app**, under Integrations, MCP Server. **Access Tokens** lists every token: its name,
whether it is active, expired or revoked, what it may do, the first characters of the token,
when it was created, when it expires, when and from which address it was last used, and how
many chats it is confined to. **New Token…** asks for a name, what the token may do (reading
always; looking up contacts and sending by choice), how long it lasts, and optionally the
only chats it may send to. The send grant can be given while **Allow Sending** is off, and
the sheet says it does nothing until that is on. The token is then shown with a Copy button,
beside ready-made configuration for Claude Code, Cursor or VS Code with the token and this
Mac's address already in it. **Revoke** asks first, and the assistant stops working on its
next request.

**In setup**, when "AI agent" is ticked. Leaving that step switches the MCP service on,
and switches it back off only if the same walk switched it on and the box is then unticked:
setup never switches off a service you turned on yourself. A later step, **AI assistant**,
creates one read-only token for 90 days and shows it the same way. A token that sends or
looks up contacts is created on the service's page, where the risk is spelled out. An agent
on this Mac needs no connection method, so setup asks for one only when something else you
ticked does, or when **Reachable From** is wider than this Mac. A server that already has a
token starts a later setup run with the box ticked.

**On the command line**, for a headless server. The commands write `app.db` directly and take
effect on a running server's next request, with no restart:

```bash
bluebubbles-server mcp token create --name "Claude Code" [--grant contacts] [--grant send] \
  [--days 30 | --no-expiry] [--allow-chat <chat id>]...
bluebubbles-server mcp token list
bluebubbles-server mcp token revoke <id>
```

`create` writes the token, alone, to standard output, so `TOKEN=$(bluebubbles-server mcp
token create --name agent)` captures it; what it says about the token goes to standard
error. `--allow-chat` takes a chat id as a read tool returned it, and any number of them
confine the token's sends to those chats. `list` prints one tab-separated line per token and
never a token. `revoke` takes the id `list` shows.

Nothing that holds a new token logs it, prints it elsewhere or stores it
(`MCPTokenSecrecyPolicyTests`, `MCPTokenFlowTests`).

### Client configuration

The app fills these in for you, with `127.0.0.1` as the host. By hand, replace `<token>`
with the token.

Claude Code:

```bash
claude mcp add --transport http bluebubbles http://localhost:1234/api/v2/mcp \
  --header "Authorization: Bearer <token>"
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

A client must not send an `Origin` header. One that does is a web page, and is refused.

| Answer | Meaning |
|---|---|
| 404, no body | The request is from somewhere **Reachable From** does not admit |
| 403, error envelope, before the token is read | The request carried an `Origin` header |
| 401 with `WWW-Authenticate: Bearer realm="bluebubbles-mcp"` | No token, or one that is wrong, expired or revoked. The server password is answered this way too |
| 403, error envelope, after the token is accepted | The MCP service is switched off |
| 405 | A `GET` or a `DELETE` that passed every check above. The endpoint has no stream to open and no session to end |

## Security model

- **A token, never the password.** The route's authentication chain holds the token scheme
  alone, so the server password authenticates nothing here, and a token authenticates nothing
  anywhere else. A token is revoked on its own, and the next request presenting it is refused.
- **One access controller.** A caller blocked on any route is blocked here, and a wrong token
  counts toward the same block as a wrong password.
- **Least privilege.** Every token reads chats and messages. Looking up contacts and sending
  are separate grants, chosen when the token is created.
- **The endpoint never sees a credential.** The router checks the token and hands `BBMCP` a
  caller that is already authenticated (`MCPCaller`), without the `Authorization` header.
- **Message content is untrusted input to the model.** Everything a read tool returns was
  written by someone else, and some of it is written to steer an assistant. Results are
  structured data, with message text in its own field. A fixed line saying the text is quoted
  content opens every result that carries any. Invisible characters used to hide instructions
  are removed (`MCPTextSanitizer`). None of that is a defense on its own: an assistant that can
  read messages and send them can be talked into sending by a message it reads. The sending
  rules bound the damage. They do not remove it.
- **A send says only what it was given.** Text, to a chat that already exists, with no link
  preview fetched for a URL in it. An assistant cannot attach a file, start a conversation,
  add a person, edit or unsend.
- **No bulk export.** Small pages, the read budget, and no tool that returns an attachment,
  the address book, a setting or the server's address.
- **No browser.** Any `Origin` header is refused, and the path carries no CORS headers, so a
  web page cannot call it, DNS rebinding included.
- **The human in the loop is the client's.** The protocol puts confirmation of a tool call on
  the client. The server declares each tool's annotations accurately and relies on them for
  nothing.

## Auditing

With the audit log on, the `mcp` category records four kinds
([`AUDIT_LOG.md`](AUDIT_LOG.md#mcp)):

| Kind | When |
|---|---|
| `mcp.tool_called` | An assistant called a tool: which, with which token, how it ended, how long it took, how many items came back |
| `mcp.send_refused` | The sending rules refused a send, and which rule. Never the chat or the text |
| `mcp.client_created` | A token was minted |
| `mcp.client_revoked` | A token was revoked |

A denied call and a refused send are stored once a minute for each token, and the repeats
inside that minute are counted in one `audit.repeats_suppressed` record
([`AUDIT_LOG.md`](AUDIT_LOG.md)). So a token refused twice in a minute for two different
reasons has the first reason on record and a count for the second.

A record never carries a tool's arguments or its result: not the chat, not the search text,
not a message, not a contact. It never carries the token. Each request to the route also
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
| The protocol, the tools, the read budget, the sanitizer | `Sources/BBMCP/` |
| Sending: the rules, the limit, what a send goes through | `MCPSendGate`, `MCPSendLimiter`, `MCPSendTools`, `MCPSendTarget` |
| What the sending rules ask of the service, and the notice a send raises | `MCPSendControls`, `MCPService` |
| Tokens | `MCPClientRegistry`, `MCPClientStore`, `MCPTokenScheme` |
| The app's token list, the creation sheet and the token shown once | `MCPClientsModel`, `MCPTokensSection`, `MCPTokenSheet`, `MCPTokenCreation`, `MCPTokenReveal` |
| The configuration an assistant is given | `MCPClientSnippets` |
| Setup's part: the switch, the step and the plan | `OnboardingSession.reconcileMCPService`, `OnboardingRules.needsConnectionMethod`, `OnboardingRules.goalsImpliedByExistingState` |
| The command line | `MCPCommands.swift`, `MCPCommandLine` |
| The warning for the widest reach, and the banner for a send | `MCPExposureWarning`, `MCPAccessFieldsModel`, `MCPSendBanner` |
| The route, its stage and its gate | `AdditiveRoutes.mcp`, `MCPAccessStage`, `RouteGate.mcp`, `MCPHandlers` |
| Reach | `MCPExposure`, `MCPReach` |
| Audit | `AuditMCPToolBridge`, `AuditMCPClientBridge` |
