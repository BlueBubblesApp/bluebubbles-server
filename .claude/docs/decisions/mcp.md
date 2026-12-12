# Decisions: the MCP server

Why the MCP server is shaped the way it is. The reference for what it does is
[`docs/MCP.md`](../../../docs/MCP.md); the credential and the order of checks are in
[`docs/AUTH.md`](../../../docs/AUTH.md#mcp-access-tokens). The index of every decisions file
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

## An assistant presents its own token, and never the server password (2026-11-26)

**The MCP route accepts an MCP access token and nothing else, and a token is accepted on no
other route.** The server password opens the whole API, is shared by every client, and can be
revoked only by changing it for all of them. An assistant's credential sits in a configuration
file on a developer's machine. So it is a separate credential, one per assistant, revocable on
its own, scoped by grant, expiring after 90 days unless chosen otherwise, and stored as a hash.

The service declares `.authenticateRequests` and never sees a token: the router's MCP stage
checks it and hands the protocol layer a caller that is already authenticated.

OAuth 2.1 is not built. It is needed only by clients that connect from the cloud, which also
need the server on public HTTPS. `TODO.md` holds how it would map onto the token rows.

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

**A repeat of a `client_request_id` is answered before the rate limit, for ten minutes, per
token.** A client that timed out retries at once; judged after the limit, the retry would be
refused by the three-second gap, read as a failed send, and tried again once the suppression
had lapsed. The identifier is kept in the gate and is not handed to the send as its temporary
GUID: the gate then covers reactions, which have none, and a string an assistant chose does
not travel on the event every connected client receives.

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
not have. `TODO.md` holds it.

## The app posts a banner for each send the alert center announces (2026-11-27)

Supersedes the last paragraph of
[A send is announced through the alert center](#a-send-is-announced-through-the-alert-center-2026-11-26).

**The app follows the alerts it already lists and posts a macOS notification for each one
raised under `MCPAlertCode.sent`.** The server still raises only the alert: that is the one
path a headless server has, and the banner is the app's addition under the app's own
Notifications permission (`MCPSendBanner`). So there is one switch, **Notify Me of Each
Send**, and no second setting for the banner: switching the alert off switches both off.

The banner says what the alert's body says, which names the token and the chat. That text is
shown and never logged, as the alert's body is. It is posted only for an alert that arrives
while the app is attached: the alerts the drawer is seeded with on launch are history, and a
restart must not announce yesterday's sends again (`AlertsModel.onRaised`).

It identifies a send by the alert's diagnostics code, one constant both modules read, never by
its title. A banner keyed on wording would stop the day the sentence was edited.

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

## MCP is free (2026-11-26)

**No MCP route, tool or grant asks for a subscription.** Every tool wraps something the REST
API does for free. A paid MCP would charge for a transport, and would leave the same assistant
able to reach the same data through v1 with the server password, which is the worse outcome
for security.

## HTTP only, with no stdio bridge (2026-11-26)

**The server ships no stdio adapter.** Claude Code, Cursor and VS Code connect over HTTP with
a header. A client that can launch only a stdio server can put `mcp-remote` in front of the
URL. `TODO.md` holds the adapter and what would justify it.

## What an MCP audit record carries (2026-11-26)

**The `mcp` audit category records that a tool was called, never its arguments or its
result.** The chat, the search text and the contact queried are content by the audit log's own
rule. The endpoint reports a call to an observer inside the request's `AuditContext`
(`AuditMCPToolBridge`), so the record shares the request's `request_id`. Token creation and
revocation are reported by `MCPClientRegistry` through `MCPClientAuditing`, a protocol beside
it, because `BBAuth` may not import the audit module. Recording at the registry rather than at
each caller means a token minted from the app, the command line or anywhere else is recorded
by the one door all of them use.
