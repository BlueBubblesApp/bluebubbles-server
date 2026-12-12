# Decisions: what the review passes found

The findings of the review passes that changed a decision rather than only fixing a bug, each
with the general shape worth recognizing next time. The method for checking a claim is the
`verify-a-claim` skill, which cites these as worked cases.

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## What the second audit pass changed

Ten findings, and four of them are worth recording as decisions rather than as fixes.

**A client-named `filePath` is confined to the upload store.** It was taken verbatim, with
`FileManager.fileExists` as the only check anywhere, in a process holding Full Disk Access — so
a caller with `messages:write` could name `chat.db`, a keychain or an SSH key and have it sent
to a chat of their choosing, and the refusal message was an existence oracle over the rest of
the disk. **This breaks no client**: the reference's message validator joins `part.attachment`
— a NAME — onto a fixed directory, and its routers only ever pass a server-derived
`attachmentPath`. The absolute-path door was ours. `UploadStore.confined` resolves symlinks on
BOTH sides before the prefix test, because resolving only the input refuses every legitimate
path (the store can sit under `/var`, which is a symlink) and resolving neither is defeated by
`..`. `UploadPathConfinementTests` scans the handler directory so a new route cannot skip it.

**One implementation of the send-text rule, not two.** `SendTextRequiredFieldTests` defined its
own `validate` mirroring the handler, so no line of `BBHandlers` ran: deleting the real guard
left all 2,918 tests green, and the copies had already drifted — the mirror did not reject an
unknown `method` and read `textFormatting` as "present" where the real one requires a
well-formed array. The rule is now two pure pieces the route calls and the test asserts, the
same shape as `HTTPService.reloadAction(for:)` and for the same reason:
`MessageSender.SendTextRequest.init(v1:)` reads the body, and `MessageSender.SendTextRequest.requireContent()`
decides whether the send has anything in it, for Send Later, the scheduler and the app as well
as the route.

**`BBInterfaces` lost media and the app database.** 9,188 lines to 7,118. Neither cluster was
domain logic, and while they were there the module every other layer is told to route logic
INTO also meant "and media transcoding, and `app.db`" — plus a transitive `BBSystem` and GRDB
dependency for everything downstream. Both new modules throw their own error type
(`UploadError`, `StoreError`) because the domain layer now depends on them and they cannot name
`InterfaceError` without a cycle. Moving `InterfaceError` down into `BBCore` was the obvious
alternative and was rejected: `BBInterfaces/CLAUDE.md` makes "this layer has its own vocabulary"
a rule, and the answer to a new boundary is a vocabulary for the new module. `SplitModuleWireShapeTests`
holds each new case to the response its `InterfaceError` case produced, because a refactor is
not a reason for a client to see anything different.

**`ScopedSettings` moved to `BBServiceKit`**, beside the manifest and the validator it enforces.
It was in `BBBuiltIns` — a module its own documentation calls "the built-in services AS DATA" —
under a comment claiming `BBServiceKit` "deliberately cannot see `BBSettings`". That was never
true for as long as `ConfigurableService.apply(_:)` has existed: the package declares the edge
and two files import it. The false constraint had a real effect, which is why it is here rather
than in a changelog: the check that makes a manifest mean anything sat in the data module, and
an out-of-process plugin loader would have had to link that data module to get the type that
polices it.

**And one thing that is NOT fixed.** The Firebase API key that was committed to a public
repository has been scrubbed from the fixture and the recorder's ordering bug is fixed, but the
key itself can only be rotated in the Google console. Treat it as disclosed until that is done.

## Three costs, and a `where` that was never there

**The chat page is one query per page, not per chat.** `ChatInterface.project` batched the
last-message sender lookup and then called `participants(chatGUID:)` once per row three lines
below it. `POST /chat/query` is the route every client hits on connect, `Query.parse` sets
`withParticipants` unconditionally and the limit defaults to 1000, so a real Mac issued 486
sequential queries for one request, each serializing through the single `DatabaseQueue` while
every other request queued behind it. (The change detector no longer shares that connection;
see "The change detector has a connection of its own" in `database.md`.)
`participants(forChatRowIDs:)` keys on ROWID
rather than GUID, which also skips the three-candidate prefix matching the per-chat form must
do. `ChatPageCostTests` counts statements through GRDB's trace hook; with the loop restored it
measures 144 statements for 43 chats against 24 batched.

That test asserts GROWTH rather than an absolute ceiling, and its first draft got this wrong in
a way worth recording: comparing a page of one chat against a page of three reported a
difference that was not an N+1 at all. The batch loaders return early on an empty input, so a
page whose chats happen to have no last-message sender legitimately costs two queries less. A
magic number would also have to be re-guessed whenever GRDB changes its pragmas. The property
that actually distinguishes a batch from a loop is that cost does not scale with the page.

**Everything a Socket.IO client SENDS is capped at 256 KB, not 100 MB: a long-poll body and a
websocket frame alike** (`SocketIOTransport.maximumInbound`). The old ceiling was `maxPayload`,
the cap on what the server batches back to a client — the wrong side of the connection. The
socket takes no client requests (the legacy socket API that carried sends and attachment
chunks is gone, and inbound events but the client's heartbeat are dropped), so all that arrives
is control packets. NIO
reads a whole websocket frame into memory before any code here sees it, so a 100 MB frame limit
let anyone who could reach the port hold 100 MB per connection without a password. The
handshake still advertises `maxPayload`, which governs what the server sends. `collect` buffered up to 100 MB and
`String(buffer:)` copied it, both before anything had checked the caller, on a server whose
stated idle budget is 60 MB. The session is now resolved BEFORE the body is read, too: an
unknown sid used to buy a full-size buffer and only then be rejected. What a client actually
POSTs here is a handful of Engine.IO control packets.

**Tailscale is not forked every two minutes.** The monitor called `tailscale status --json` on
a 120-second timer for the life of the service — 720 spawns of a ~50 MB static Go binary per
day, on hardware that is often a 2012-2017 Intel mini — and `--json` defaults to `--peers=true`,
so it serialized the whole tailnet into a parse that reads `BackendState`, `AuthURL` and three
fields under `Self` and never touches `Peer`. Now `--peers=false` and ten minutes. The setup
loop was quietly borrowing `monitorInterval` as its error backoff and got its own constant, so
raising one did not slow down the other: that one is on a path a person watches while they
sign in.

**And `/chat/query` has no `where`, in either server.** Recorded because the belief is easy to
arrive at and expensive to act on. The reference's repository function `getChats` DOES take a
`where` parameter — but the only caller that passes one is the internal `ChatChangePoller`. The
ROUTE reads `guid`, `sort`, `with`, `offset`, `limit` and nothing else, its validator declares
no `where` rule, and the
two `where` handlers on the socket surface are both message queries. Implementing one here
would be adding a v1 parameter the reference never had, which belongs in `AdditiveRoutes` under
v2 if it is ever wanted at all. `MessageFilter` — the typed allowlist with the eight statements
transcribed from the client — remains the only `where` this server understands, and
`/message/query` remains the only route that takes one.

## The last critical, and the restart limit that did not survive a restart

**A request body costs one allocation, and connections are capped.** `context.body` was
`Data(buffer.readableBytesView)` — a second copy of the whole body, made while the buffer was
still live, so a 100 MB upload peaked at 200 MB before a byte reached disk. It is now a
`.noCopy` `Data` referencing the buffer's storage, which is safe because nothing writes to the
buffer afterwards. Separately, `HTTPListener` now passes an `availableConnectionsDelegate`
capping concurrent connections at 128: the body cap bounds ONE request, and the comment in
`HTTPAPIBuilder.dispatch` that retracts the old ordering argument says exactly this — "N
unauthenticated connections cost N times the cap". Moving body collection below authentication
fixed WHO could do it and left HOW MANY unbounded.

**Superseded in part (2026-11-19) by [Uploads are written to disk as they arrive](media.md#uploads-are-written-to-disk-as-they-arrive).** An upload no longer goes through that property at all; the connection cap stands.

**The remote-restart rate limit is seeded from what was persisted.** `lastRestartAt` lived only
in memory, and honoring a command restarts the server, which tears the watcher down and builds
a fresh one: `lastHonored` came back (stopping a REPLAY of the same command) and the rate limit
did not (which is what bounds a stream of NEW ones). `/server/commands` is world-writable by
contract, so the documented "one restart an hour" degraded to one per poll interval,
unauthenticated, for as long as an attacker kept writing.

It is seeded from `lastHonored` rather than from a second persisted value, because the two are
the same moment to within the freshness window — a command is only honored if it is at most
that old — and erring by that window errs towards restarting LESS often, which is the safe
direction for a limit whose job is to bound a denial of service. The existing test could not
have caught this: it drives two `evaluate` calls against one live actor, and the defect is
entirely about what a REBUILT one knows.

**Image conversion always has a pixel ceiling.** `convert` went through ImageIO's thumbnail
path with a `maximumDimension` and called `CGImageSourceCreateImageAtIndex` without one — and
the docstring described only the first branch. The second is the common case: it is what
`GET /attachment/:guid/download` takes with no `width`/`height`, where a 12 MP HEIC is 48.8 MB
of RGBA for a ~2 MB file, held while the JPEG encodes beside it. The image's own longest edge
is now the ceiling when the caller names none, so the same pixels come out and ImageIO may
subsample. A header it cannot read falls back to a large bound rather than to none: an image
whose size ImageIO will not report is exactly the one not to hand an unbounded decode.

## The prose pass: eight claims, two of them code

Every high-severity documentation finding, handled together because they share one cause: a
claim written beside code that later moved, or never matched it. Two turned out to be code
defects wearing doc clothing, which is the reason this class is worth chasing rather than
tidying.

**Two were code.** The service form's save, then a function on `ServiceFormView`, was
documented as refusing an invalid write and never did — `validationFailure` existed, was unit-tested in isolation, and was called only by
the footnote renderer, so an invalid value was stored and the service restarted on it. The
sequence now lives on `ServiceFormModel`, where `ServiceFormModelTests` drives it. And
`DenyListedShapeCoverageTests` mapped the AppleScript send fixture to `SendShapeTests`, whose
argument table had eight rows and did not include it: the ratchet's own header says an entry is
a CLAIM that a named suite compares that fixture, "and if it does not, the claim is false and
the check below is worth nothing". AppleScript is the one send path with no Private-API
equivalent, so nothing else covered its response shape. The table now has nine rows, verified
by pointing one at a missing fixture and watching all nine cases run.

**Two claims were INVERTED**, which is the expensive kind.
- Permissions were documented as "declared, shown, and never enforced", with "nothing can make
  it a control". `ServiceRegistry.performStart` returns early for a missing `.required`
  permission. The true half of the old sentence is kept and separated: TCC is granted to the
  APPLICATION, so a permission cannot be a boundary BETWEEN services in this process — which is
  a different claim from "not enforced", and conflating the two made a live gate read as
  decoration someone could delete.
- `docs/AUTH.md` said an `Authorization: Bearer` header under `auth_mode = password` is
  "ignored rather than evaluated". `PasswordQueryScheme` strips the prefix and tries the token
  as a password, so it is evaluated, fails, and COUNTS — a token-configured client pointed at a
  password-mode server burns its failure budget and gets its IP blocked. That consequence is
  now on the page, because it is what someone would come to the page to diagnose.

**One was a false negative acted on as fact.** `OBSERVATION_LADDER.md` recorded
`FMFSessionDataManager` as "CLASS GONE" on macOS 26 and drew a roadmap conclusion from it. The
repo's own `docs/headers/macos-26.6.2/FMFSessionDataManager.h` carries `setLocations:`,
byte-identical to the Sonoma dump. The probe runs inside Messages.app, where `FMF.framework` is
not loaded, so `NSClassFromString` answered nil for a class that exists — a failure mode that
document warns about two paragraphs later. The rule now written down: **a nil from
`NSClassFromString` inside a sandboxed host means "not loaded here", not "not on this Mac", and
must be cross-checked against the committed header dumps before anything is concluded.**

**The rest were narrower.** `encrypted: false` is not emitted and is not missing: the reference
sets it on ACK responses to inbound socket COMMANDS, which this server does not answer (its one
ack, the heartbeat's pong, is a fixed value that carries `encrypted: false` itself);
broadcasts carry the raw object in both servers. The field stays with a note for whoever builds
that surface. The "a route with no handler is a hard failure at startup" comment described a
guard that could not fire, because the composition filled every missing handler with a 501
placeholder first, over a superset of what the guard checked. The code was later changed to
make the comment true: every route had a controller by then, so the fill only ever hid a
group added without one. Placeholders are test support now (`PlaceholderHandlers`, for a router
a test assembles around one handler), `RunningServer.start` refuses to start with a controller
missing, and `ShippingHandlerRegistryTests` builds the shipping registry in every configuration
and requires that none is. And the security-administration endpoints are `/api/v2`, not v1, and
`#if DEBUG`: the reason belongs on the page rather than only in the route table, because it is
the strongest security argument in the repo — under a shared-secret credential, anyone who guessed the
password could use those endpoints to switch off the blocklist that is bounding their guessing.

## A hedge is not a correction: the scope sentence

The API document told every authenticated caller — 164 of the 167 operations — "Requires the
`messages:read` scope. Under the default `auth_mode = password` the shared password grants
every scope, so this is only enforced with per-device credentials." The second half reads like
a careful caveat, and it is what kept the first half alive: a sentence that admits a limit
looks like it has already been checked.

It had not. `AuthenticationStage.authorize` genuinely runs for every authenticated route from
the dispatch path, so the usual finding — a guard nothing calls — does not apply here and the
check is live. The defect is one level further in: **no principal that lacks a scope can be
constructed.** The password scheme hard-codes `Scope.all`; the only other producer reads a
device row; that row's scopes are written exactly once, by `DeviceRegistry.register`, whose
single caller does not pass the argument and so takes the `Scope.all` default; and there is no
update path, no API and no screen that narrows a device. The `Forbidden` branch is unreachable
under **every** `auth_mode`. So the hedge was not merely incomplete, it was itself false:
per-device credentials do not enforce scopes either.

The same file already contained the right reasoning forty lines below, justifying
`x-required-scope` as an extension because stating a scope inside `security` "would tell a
client it must hold `chats:write` to make the call, which is false on a default server". The
prose asserted in the description exactly what the extension was carefully avoiding. One file,
two positions, and the rendered page showed the wrong one.

**What shipped.** The description now says a route requires authentication and stops;
`x-required-scope` is gone from the document. What did NOT change is the mechanism:
`RouteTable` still declares a scope per route, `authorize` still runs on the hot path, and
`ScopeEnforcementTests` still asserts it, because the design is wanted — it is unfinished, not
wrong. `OpenAPIDocumentTests.noScopeRequirementIsAdvertised` is the ratchet, and it names what
has to become true before it is deleted: a credential that can be issued with fewer scopes
than another.

**The general shape**, and it is worth naming because it is cheap to repeat: a claim with a
limiting clause is still a claim. "X, but only under Y" needs Y verified as hard as X, and a
reader who checks the caveat and stops has checked the easier half.

## The parameter audit: every v1 parameter the reference reads

**A v1 parameter the reference reads is applied or refused, and `RequestParameterParityTests`
holds it.** `where` on `POST /message/query` was the first parameter found accepted and
ignored. An audit of the whole v1 surface, joining what each reference router destructures
against what each handler here names and checking by hand, found these, all applied since:

| Route | Was ignored |
|---|---|
| `GET /chat/:guid/message` | `message.attributedBody`, `message.messageSummaryInfo`, `message.payloadData`. The app's FULL SYNC sends all three, so a sync imported no edits, no unsends, no rich links and no attributed body |
| `POST /message/:guid/edit` | `backwardsCompatibilityMessage`. The handler read `backwardsCompatMessage`, the reference's INTERNAL name; the wire name is what the client sends and what our own schema documents, so the user's fallback text was discarded on every edit |
| `POST /handle/query` | `address` and `with`. A client asking for one correspondent got an unfiltered page of a thousand |
| `GET /contact`, `/contact/external/:id`, `POST /contact/query` | `extraProperties` |
| `GET /message/count/me`, `/count/updated` | `chatGuid` |
| all three `/message/count*` | `minRowId`, `maxRowId` |
| `GET /server/statistics/totals` | `only` — four full table scans where one was asked for |
| `GET /backup/theme`, `/backup/settings` | `name` |
| `GET /webhook` | `id`, `url` |
| `GET /attachment/:guid/blurhash` | `width`, `height`, `quality` |

The shape worth recognizing: a parameter a handler never names produces a 200 with the wrong
rows, which no client can tell from the right ones, so the check has to be a join of the two
surfaces rather than a review of either. The rules that came out of it are in
[`api.md`](../api.md#every-v1-parameter-is-applied-or-refused-and-requestparameterparitytests-checks-it).
