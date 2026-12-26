# Testing strategy

*What* is asserted and why. How to run any of it is in
[`../docs/agents/workflow.md`](agents/workflow.md).

The organizing idea: **the failure mode that keeps recurring is code that is written,
unit-tested, reported healthy, and reachable from nothing.** Unit tests cannot catch it by
construction: the missing thing is the call site, and a test is itself a call site. A module with
passing tests and no production caller looks exactly like a module that works.

So a component is not done when its tests pass. **It is done when the composition root calls it
and a test asserts that call exists.** `Tests/CompositionTests/EventDeliveryWiringTests.swift` is
the pattern: it asserts *wiring* rather than behavior, because behavior was never the part that
was broken.

---

## The parity harness: the backbone

`Tests/CompatibilityTests/FixtureReplayTests` mounts the **shipping** router in-process:
`ServerComposition.buildHandlers`, over the synthetic `chat.db` from `Tools/chatdb-fixtures`,
replays every recorded v1 fixture against it, and structurally diffs the answers. Runs in CI.

**Two things it must be read with:**

- **It compares SHAPE, not values.** The fixtures were recorded against a real Mac holding real
  conversations; the replay runs against three synthetic chats. No count, GUID, address or body
  text can agree. So `DiffMode.shape` keeps keys, types, and the literal strings that ARE the
  contract (`status`, `message`, `error.type`) and drops the rest. Value-level parity needs two
  servers over one database, which is `bb-parity` below.
- **The baseline is a ratchet, not a suppression list.**
  `Tests/CompatibilityTests/Fixtures/replay-baseline.json` lists the fixtures that cannot match
  here and why: HARNESS (no helper, no network, no log sink), DATA (the recorded row is not in
  the synthetic database), OPEN (a real divergence nobody has settled), and DECIDED (a
  divergence we examined and chose to keep (contact ids are the standing example). A fixture
  that starts matching must be **removed** from it or the suite fails, and one that stops
  matching and is not listed fails too.

  **Only OPEN is work.** The split exists because a settled won't-fix left sitting under OPEN
  makes the ratchet overstate what is left to do, and the next person re-litigates a decision
  instead of reading it. A DECIDED entry is added only once the reasoning is written in
  the decisions files, and it states the decision inline so the baseline can be read on its own.

**Nothing that acts on the machine is ever replayed.** This is not tidiness: the first run of the
harness locked the developer's Mac and restarted Messages, on a machine being used over a remote
session. Each such route says so in the route table (`disruptsHost`), so a harness reads
`RouteTable.hostDisruptingRoutes` rather than keeping a list of its own, and `FixtureReplay`
refuses every one at any tier. `ReplayDenyListTests` asserts it, pins the set as a literal so a
removal is a reviewed change, and checks the side-by-side corpus against it.

**What a fixture reaches is a ladder, not a yes/no** (`ReplayTier`). The flat deny-list was right
about the danger and too coarse about the cause: in the in-process harness the server's `app.db`
is in memory and its `chat.db` is a temporary copy, so what actually matters is whether a route
leaves the process. Three rungs, plus a floor that does not move:

| Tier | Reaches | Admitted by |
|---|---|---|
| `harness` | the in-memory `app.db` and the `chat.db` copy: every GET but an unacknowledged admin one, the four query POSTs, and the writes named as touching only our own tables | **the default** |
| `stub` | the published `FailingPrivateAPI` double and nothing further: every other write carrying `requires: .privateAPI` | `BB_PARITY_TIER=stub` |
| `live` | Messages.app through AppleScript, FindMy, the system, and every write nothing above names | **not built** |
| `never` | `mac/lock`, `mac/imessage/restart`, the FaceTime restart, both server restarts, the update install, and any path the route table does not serve | nothing |

The middle rung is safe for a specific, checkable reason: `FailingPrivateAPI` is a struct with no
socket and no IMCore whose members throw unless a closure or a success-set entry says otherwise,
so a gated call cannot arrive anywhere. **The classification is derived from the route table**
— `ReplayTierSelection.routeReach`, over every route in `RouteCatalog` — and it fails closed: a
write is `harness` only when its handler is named as server-local, `stub` only when it carries
the gate, and `live` otherwise, and a path no route serves is `never`. A list of dangerous paths
fails open the day a route is added outside it. `ReplayTierSelectionTests` asserts that every
route is classified, that every route below `live` is there for a reason the table states, and
that no route that can send is ever admitted.

Raising the tier is a deliberate act and the suite says what it covered, every run:

```
fixture replay: BB_PARITY_TIER=stub
  compared 70 of 117 v1 fixtures
  0 withheld by the tier
  22 never replayed: they act on this Mac
```

A value that is unrecognized, or names a rung that is not built, **fails the suite** rather than
falling back to the default: a run that quietly dropped a tier would report a pass over routes it
never replayed, which is the failure the whole ladder exists to prevent.

`BB_PARITY_TIER=stub` widened the replayed set and immediately found two v1 contract breaks — `POST` and `DELETE /chat/:guid/typing` answered the default `"Success"` where
the reference sends `"Successfully started typing!"` and `"Successfully stopped typing!"`. Neither
was reachable before: `SuccessMessageTests` is forward-only by design (it checks that every string
we send is one the reference sends, not that every string the reference sends is present), and the
replay denied every helper-backed route outright. Its own header had already named the fixture
replay as the thing positioned to catch exactly that.

An environment variable rather than a flag, and that is forced rather than preferred: `swift test`
parses its own arguments and refuses an unknown one, with or without a `--` separator. It is also
how the other opt-in suites here are gated (`BB_LIVE_TOOL_INSTALL=1`, `BB_BENCH=1`,
`BB_TYPEDSTREAM_CENSUS=1`, `BB_LIVE_CHATDB_PLANS=1`, `BB_LIVE_KEYCHAIN=1`).

**A deny-listed fixture is still diffed, just not by replaying it.** Most of them record what
a real Node server answered, and a recording nothing compares drifts unnoticed: `POST
/chat/new` once answered with one key against the reference's twelve, and `PUT /chat/:guid`
with `data: null`. Three suites serialize a real row through the same call the handler makes
and diff the KEY SET against the recording, with no server and no requests:
`SendShapeTests` (the eight message sends), `ChatWriteShapeTests` (the two chat writes) and
`ScheduleWriteShapeTests` (the two scheduled-message writes). `DenyListedShapeCoverageTests` is
the ratchet over all three: it enumerates every deny-listed, **Node-recorded** fixture carrying
a payload and fails if one is not claimed by a named suite, so a new one cannot appear
unnoticed. Self-recorded fixtures are excluded by construction — diffing one compares the
candidate against a photograph of the candidate.

### The event pipeline, end to end

`Tools/event-probe/probe.mjs` attaches to a RUNNING server on all three delivery channels at
once: the socket, a webhook it registers against itself, and ntfy (point `ntfy_server` at the
probe), triggers real activity, and prints what each channel received.

It exists because neither half of the pipeline was ever tested against a payload the change
detector produced. `SocketEndToEndTests` drives the transport with hand-built events and the
webhook suite drives delivery with hand-built events, so both were green while every emitted
event carried `chats: []`.

```bash
node Tools/event-probe/probe.mjs --password "$PW" --seconds 40 \
    --send 'any;-;someone@example.com' --react
```

No dependencies: the socket is Engine.IO v4 over long-polling, the same path
`SocketEndToEndTests` uses. `--send` and `--react` reach a real conversation: pass them
deliberately, and only to an address cleared for testing.

**What it cannot show on every Mac.** Typing indicators and FindMy locations are INBOUND
events, observed through the helper. When the server logs "The helper attached to no
inbound-event source on this macOS", neither is ever emitted and neither channel can be
checked; see `docs/OBSERVATION_LADDER.md`.

### What a fixture database cannot tell you

**A fixture database has its rows already complete. A live one does not, and the difference is
where the bugs are.** Every one of these passed a full green suite and was found by sending a
real message:

| Assumption | What Messages actually does |
|---|---|
| A sent message's `text` column holds its text | **NULL** on an AppleScript send, and never filled in; the words are in `attributedBody`. Match `universalText()`. |
| A message row arrives with its chat | The `chat_message_join` row lands **after**, in a later commit. A wait for "the row exists" answers `chats: []`, and so did `new-message`, until the detector held a message for its chat (`ChatJoinHoldTests`, which write in that order). |
| An unsend moves `dateRetracted` | It moves **`dateEdited`**; `dateRetracted` stays null. Watching the obvious column times out every time. |
| A helper call that compiles, works | `notifyAnyways` took only a message GUID and could never resolve the chat. Every call failed; nothing tested it. |

So: **anything that depends on the timing or completeness of what Messages writes is unverified
until it has run against a real send.** `FailingPrivateAPI` proves the translation of a refusal
and nothing about IMCore's behavior.

Running one, on a Mac with the Private API set up:

```bash
swift build --arch arm64e --product BlueBubblesHelper     # Messages runs arm64e; a plain arm64 dylib maps nowhere
.build/arm64-apple-macosx/debug/bluebubbles-server --headless     --set socket_port=1234 --set password=… --set enable_private_api=true     --private-api-helper "$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib"
```

`server/info` reports `helper_connected`. **Send only to an address you have been told you may
send to** (these reach real people) and never commit one.

**A fixture is only a contract if the REFERENCE recorded it.** Thirteen v1 routes, all of them
Private API writes, have no fixture except one this server produced, which cannot fail and
proves nothing;
`CorpusProvenanceTests` pins that set so it cannot grow. The source is each file's own
`recordedFrom`, which the recorder writes from its required `--from node|swift`; it refuses a
response whose `server` header contradicts that (the Swift listener sends `server: BlueBubbles`,
the reference sends none), and `RecordedFixture` refuses a file that does not say.

**A missing key always fails, and an added key fails unless it is declared** in
`acceptedDifferences`. The first is the compatibility contract; the second is a drift check, so a
field that replaced another cannot pass as an addition. Together they are what mechanically
enforce the contract: every opt-in field (`?fields=extended` on
alerts, `replay=1` on the socket, negotiated codecs) is proven *absent* from the default response
rather than merely intended to be. Broadcast socket frames are asserted byte-identical for a
client that requests nothing.

It asserts status codes, `error.type` strings, **key presence/absence** (not just values),
epoch-ms date encoding, and the macOS-version-gated field sets across all three schema profiles.

The envelope's `message` and `error.message` are checked for PRESENCE and for being a string,
never for their words, in both modes (`DiffMode.wordingPaths`): v1's sentences may be reworded
or made more specific, and only the keys, the status and `error.type` are fixed
(`docs/agents/decisions/compatibility.md` § "Messages are ours to word"). The relaxation is by path, so a
field called `message` inside `data` is content and is compared as content.

### The corpus is committed, and scrubbed

`Fixtures/http/`. Recording runs against a real Mac with real conversations, and this repository
is public, so the scrub is what makes the corpus committable.

**It replaces personal values while keeping everything the diff asserts**: keys, types, array
lengths, and the literals a client branches on. The envelope's sentences survive verbatim too
(`"message": "Successfully fetched messages!"`), as the record of what the reference said; message text becomes `REDACTED`; every address becomes
`person@example.com`. Addresses are stripped from **paths and filenames** too, since a chat GUID
is an address.

`--no-scrub` exists for a local run and its output must never be committed; a test fails if it is.

**If you record against a live server, re-audit before pushing.** The scrubber is a filter, not a
guarantee, and it has been wrong before: multipart bodies once bypassed scrubbing entirely,
link-local IPv6 addresses embed the interface MAC, and stack traces carried absolute
`/Users/<name>` paths.

### A field one release omits needs a recording from that release

The payload schemas in `Sources/BBOpenAPI/Resources/schemas.json` are inferred from the corpus,
and inference marks a key **required when every recording has it**. A corpus recorded on one
macOS therefore publishes as guaranteed every field that release happens to answer, including the
ones an older or newer release leaves out on purpose. A hand edit to the schema table does not
fix that: `infer-schemas --check` regenerates the table and fails on any difference, which is the
point of it.

The fix is evidence. The chat-filter routes record both shapes: the `any;-;person@example.com`
fixtures were recorded on macOS 26, where `filter_category` is readable, and the
`any;+;b070791abb7e9ea04a21756bd0b7325e` fixtures (`filter` GET and POST, `known`, `junk`, `spam`)
were recorded on macOS 27.0.1, where it is not and the serializer omits it. Together they make it
optional. The 27 `junk` and `spam` recordings send `dryRun: true`, which reads a count and reports
nothing.

`GET /api/v2/chat/:guid/presentation` is the case this cannot yet cover: each of its seven fields
arrived in a different release, so one release's recording would publish all seven as required.
It stays in `docs/api/uncovered-routes.txt`, documented from its declared shape, until a
macOS 14 recording can sit beside a later one.

### Live differential runs

`bb-parity` diffs two running servers against identical traffic:

```bash
BB_REFERENCE_PASSWORD=… BB_CANDIDATE_PASSWORD=… swift run bb-parity \
    --reference http://localhost:1234 --candidate http://localhost:1235 --chat-guid '…'
```

Three properties make the output trustworthy rather than merely reassuring:

- **The corpus is read-only, and a test asserts it.** This runs against a real Mac with real
  conversations. A corpus that sent anything would send it *twice* (once per server) to a real
  person.
- **It shares `ResponseDiff` with the fixture harness.** Two copies of a comparison this specific
  would drift, and the drift would be silent: a live run reporting "no differences" because its
  copy had stopped checking something.
- **It was validated in both directions.** Two identically configured servers report clean;
  running one with a non-legacy codec is caught as two added keys on `server/info`, and the tool
  exits non-zero.

Requests are issued **sequentially, not concurrently**: both servers read the same live
`chat.db`, and a message arriving between two parallel requests shows up as a real but meaningless
difference in counts.

---

## Default-off enforcement

The tests that keep "available but unused" from quietly drifting into "used":

- With default settings the **full route table matches the reference**: the auth endpoints **404,
  not 401**.
- **No signing key, device table, or enrollment state is created** on a fresh install.
- An `Authorization: Bearer` header is **ignored rather than evaluated** under
  `auth_mode = password`.
- A default server emits `legacy-v1` to every target **regardless of what any client advertises**,
  and advertises no new `server/info` fields.

---

## `chat.db` is never written

**`Tests/BBIMessageTests/ChatDatabaseSafetyTests.swift`.** Three assertions, against a working
copy of the committed per-release fixtures, so it runs anywhere without a live Messages:

- a write reaching past every repository at the connection comes back **`SQLITE_READONLY` (8)**,
  which is SQLite refusing rather than a Swift guard a refactor could remove;
- a representative read (tables, columns, rows from `message` and `chat`, a change token) leaves
  the file, its `-wal` and its `-shm` **identical in size and mtime**;
- **no `SELECT *`** appears anywhere in `Sources/BBIMessage`, because Apple owns this schema and
  it changes per release.

The strongest guarantee is still structural rather than tested: `ReadOnlyDatabase` vends no write
API, so nothing *can* write. The suite exists because that is one refactor from gone.

What the suite deliberately does NOT pin is *which* layer refuses the write. Measured: with
`configuration.readonly = true` the connection refuses and `PRAGMA query_only` reads 0; set that
flag to `false` and GRDB sets `query_only = 1` inside every `read` block instead, and the write
is refused identically. Either satisfies the rule, so asserting one would fail on a GRDB release
that changed the other.

### Every schema, from the file to the JSON

**`Tests/BBIMessageTests/SchemaProfileWireTests.swift`**, over the databases in
`SchemaProfileMatrix.swift` (`Profile.all`, which `SchemaProfileReadTests` runs over too): the
committed Sonoma, Sequoia, Tahoe and Golden Gate fixtures, and Big Sur and Monterey built
from their dumps in `docs/database/samples`. Those two are below the floor and are there because
every column the message serializer gates on is present from Ventura on, so without them the
absent branch is never reached through a real `SELECT`. Each case writes a filled and an empty cell into every
gated column its schema has, then asserts:

- each of the seven gated message keys is **absent** where the schema lacks its column, and
  present with the cell's exact JSON where it has it, a NULL or zero cell included, through the
  listing and the single lookup;
- every other key of a message, and every key of a chat, handle and attachment, is the same as on
  Sequoia's, so a key that follows a column without being listed fails;
- every read in `QueryPlanCatalog` answers, and its statements name only the seven tables every
  schema has. `message_processing_task` is in Sonoma's dump and not Sequoia's (whose file of that
  name holds another table; Tahoe and Golden Gate have it), and no read names it;
- the matrix still reaches both sides of every gate, so it cannot quietly stop discriminating.

Not covered: the absent branch of
`payloadData` and `messageSummaryInfo`, whose columns every dump from High Sierra on carries;
`SchemaGatingTests` holds that on hand-built rows. Each assertion was broken once on purpose (an
absent key sent as null, a row that ignored the statement's columns, a wrong flag value, a guarded
read of `message_processing_task`, an unlisted gated key, the older schemas dropped) and failed.

### Timestamps

Round-trip every date column through `AppleTimestamp` at both unit scales, asserting the High
Sierra boundary. Separately assert Notification Center's Cocoa *seconds* are not decoded with the
nanosecond scale: the two live in one codebase and the failure is a plausible-looking wrong date
rather than an error.

---

## Every `chat.db` read is planned

**`Tests/BBIMessageTests/QueryPlanTests.swift`**, over the catalog in `QueryPlanCatalog.swift`.
We cannot add an index to `chat.db`, so a read that misses Apple's reads every row of `message`
and returns the right answer anyway: only a slow Mac notices. The suite CALLS each reader method,
records the statements it hands SQLite, and plans each with `EXPLAIN QUERY PLAN` on every
committed release fixture, once with the join's date copy trusted and once with it zeroed. A plan
may not `SCAN` (or build an `AUTOMATIC` index over) `message`, `chat_message_join`,
`message_attachment_join` or `attachment`, unless the catalog entry admits that walk with a
reason: a page read down an index and cut off at its limit, a count of everything, a statistic.

- Each fixture copy is given **`sqlite_stat1` from a real, long history** before it
  is opened, because SQLite picks between indexes by it and a fixture has none. With it, the
  fixtures plan every statement as that database did.
- **A reader method with no catalog entry fails the build**, and so does an entry naming a
  method that is gone: `everyReaderMethodIsPlanned` reads every `package func` on a
  `ChatDatabaseReader` out of `Sources/BBIMessage`.
- `BB_LIVE_CHATDB_PLANS=1` plans the same statements against `~/Library/Messages/chat.db` too.
  The statements still run against the fixture; only the plan is asked of the real file, so
  only its schema and statistics are read.

What it cannot see is the cost of a seek: a read scoped to one conversation may read all of it.
`ChatOrderingPlanTests`, `JoinDateWindowTests` and `RowIDWindowPlanTests` hold those reads to
their pages.

---

## The deployment matrix

Integration tests run against **four** configurations, not one: socket-only (no push, no
webhooks); webhook/ntfy-only; full push; and each of those **with and without the Private API**.

**A test that only passes in the fully-configured case is a failing test.**

Specifically assert that a socket-only install starts with **zero warnings**, completes setup with
no Firebase step, and reports its active delivery routes accurately.

**Non-SIP send path** is a first-class suite, not a fallback afterthought: send text, send an
attachment and start a 1:1 chat with the helper absent, and a group chat through the installed
Shortcut (AppleScript has no group path), asserting the returned `Message` matches the
Private-API path's shape. Assert the capability matrix in
`GET /api/v1/server/info` reports honestly in both modes.

---

## What the audit pass added

Each of these suites is written against a specific way the code could go wrong again:

- `SocketTransportTests`: the Private API event stream fans out. Two subscribers taken before
  a helper registration both receive it. Against the previous single-shared-`AsyncStream` this
  fails, with one subscriber never served.
- `DeviceRegistrationTests`: the push registration WRITE runs. Nothing had ever executed it,
  which is how it kept inserting into a column a frozen migration had renamed. One test pins
  the migrated column name directly.
- `OptionalAuthenticationTests`: drives the real listener and asserts a blocked caller is
  refused on the one route whose credential check is optional, and never reaches the handler.
- `HelperVocabularyTests`: what the compiler cannot check about the helper command enums:
  the two stay disjoint but for the liveness probe, raw values stay kebab-case and unique, the
  client keeps sending typed requests rather than strings, and no request or reply payload is
  built or read outside the contract's codecs (`Requests.swift`, `Replies.swift` and each
  action's `HelperRequest` type). Exhaustiveness is the build's job and is
  deliberately not restated here.
- `HelperRequestRoundTripTests`: every helper action, called through `PrivateAPIClient` and
  carried by the real socket to the real dispatch, reaches a RECORDING bridge as exactly the
  values the client was given. A coverage check fails when an action has no case, so the
  pairing between a client method and its dispatch is held for every action rather than for
  whichever ones a test happened to name. It also holds the liveness probe (a helper that
  stops answering is refused at once and restored when it answers) and the capability report
  reaching the client.
- `PrivateAPIPumpOrderTests`: structural, and says so: the event pump must be attached before
  the runtime starts. The behavior needs a real injection to reproduce, so the order is
  asserted in the source in the same shape as `NamingConventionTests`.
- `OwnedTaskPolicyTests`: a stored bare `Task` anywhere under `Sources/` or `Helper/` is
  refused, held directly or in a nested type, a collection or a lock's state, and a service's
  `stop()` must await each `OwnedTask` it holds. The scan tracks scopes by brace, so a local
  in a function or a closure is not a stored task; a test of its own pins each shape it must
  find. The exemptions name a declaration, not a file: the three doors themselves, two
  chains in which each operation waits for the one before it, a probe's one-call deadline and
  a helper registration callers join.

## Per-subsystem assertions

**Recovery from a transient failure, in three places where it could be read as permanent.**
Each of these guards a path where something that can only go wrong once would be treated as
terminal; see
[the transient-failure decision](agents/decisions/services.md#a-transient-failure-must-never-become-a-permanent-one) for what each one was.

*The listener saying it died.* `HTTPListenerExitTests` binds a real port with placeholder
handlers — never the shipping registry, because these tests drive a live listener and the real
handlers act on this Mac. It asserts both directions, and the second is what keeps the first
usable: an exit nobody asked for is reported exactly once, and an ordinary `stop()`, a failed
bind, and a `stop()` following an exit that was already reported are all silent. A notice that
cries wolf on every shutdown is one people learn to ignore.

*The tunnel coming back.* One state machine decides every retry of a connection method
(`TunnelMachine`), and `TunnelMachineTests` pins its decisions as lines of events: the pace
(fast, then every five minutes, for ever), the one "has stopped" notice at the attempt that
spends the fast retries, a tunnel that flaps staying in one incident, and the interleavings
that cost an address before: a returning network arriving while a reconnect is in flight, a
program replaced or arriving during the attempt that looked for it. `TunnelSupervisorTests`
runs the same machine with real providers on a `TestClock`, and pins that the decisions reach
the provider in order: a return does not disconnect a reconnect in flight, a replaced
provider's late drop is ignored, a stop ends a wait and cuts a connect short, and a session
restart waiting for idle is stopped rather than left to reconnect. `TunnelDropReportingTests`
drives a real shell daemon and pins the other side: a tunnel that dies reports the drop and does
NOT restart itself, because a second retry layer is what the supervisor replaced.

*The address being recorded.* `ServerAddressAnnouncerTests` injects a fast retry schedule (the
production one is measured in minutes, and a test that waited it out would be a sleep nobody
trusts) and asserts three things: a failed durable write is retried until it lands, retrying
outlasts the stepped schedule and continues at the steady interval, and a newer address
supersedes a retry still chasing the old one rather than letting a stale write land on top.

All three suites were checked by mutation — reverting each fix in turn and confirming the
relevant tests fail — because a regression test for a silent failure is exactly the kind that
can pass without exercising anything.


**The audit log: the record, the wiring and the document.** `BBAuditTests` holds the module:
`AuditRepositoryTests` pins newest-first paging with the total from the same read, the
oldest-first keyset walk the export uses, filters that escape `LIKE` wildcards and the
retention sweep; `AuditRecorderTests` pins that a disarmed recorder drops and an armed one
stores and forwards in storage order; `SyslogMessageTests` pins the RFC 5424 header field by
field, the category as `MSGID` (and that a kind would not fit), octet counting by byte and
the refusal of unreadable PEM; `AuditCSVTests` pins RFC 4180 quoting and the formula
defense. The page is what a SIEM rule is written against, so its catalog of kinds and
metadata fields, its categories and its severities are generated from the declarations
(`GeneratedDocsTests`), and `AuditDocumentationTests` reads the prose around them and fails on
any outcome, source, actor kind, subject kind, envelope key or CSV column the code has and the
page does not name.
`CompositionTests/AuditWiringTests` is the wiring half: each bridge translates its emitter's
value into the right kind with the right actor, the settings store reports a write with the
task-local actor in scope, and `AuditLogService` started against the fixture context arms the
container's recorder and leaves `recording_started` and `recording_stopped` as the run's first
and last rows. `AccessControlAuditingTests` and `AuthenticationAuditingTests` pin that the
emitters hand over every refusal and change, against the route template and never the path;
`LicenseStageTests` does the same for a refusal at the subscription gate, and
`LicenseRuntimeTests` that every status move, exchange, revocation and removal reaches the
license auditor once, with a repeated revocation and a reload that moved nothing both silent.
The app's `SidebarDestinationsTests` pins that the Audit Log row is shown only when the
feature is known to be on and that a selection whose row leaves falls back to Home.

**The MCP service: the join, and the page.** The route, the token stage and the protocol layer
each have a suite that drives one of them against a stand-in for the others.
`CompositionTests/MCPServiceWiringTests` is the join, through the router `HTTPService` builds,
with the shipping handlers, over a committed `chat.db`: the composition root registers the
service; with it running, `tools/list` answers the read tools the token's grants allow and
`list_chats` returns rows from that database; the route answers the gate's 403 before the
service starts and after it stops; a write to the reach field changes the answer to the next
request with no restart; no field restarts the service; stopping it writes out a token's last
use; and a tool call leaves an `mcp.tool_called` record that shares the request's
`request_id` and carries only its declared keys. A second test builds the shared services the
way a server does and asserts a token created and revoked is recorded without the token, its
hint or its name. The tools table in `docs/MCP.md` is generated from
`MCPToolRegistry.standard` (`GeneratedDocsTests`), and `BBMCPTests/MCPDocumentationTests`
holds the prose around it: no code-font name for a tool the registry lacks, every sending
rule, every reach value and every protocol revision.

**Sending by an assistant: every rule, from the outside.** `BBMCPTests/SendPolicyTests` drives
`tools/call` against a scripted send target, so nothing in it reaches Messages, and asserts
for each sending rule the refusal the caller reads, the one `MCPSendRefusal` naming the rule
and the token, and that the target was asked to send nothing: the switch (ahead of the
grant), the grant, the remote and allowlist matrix, an allowlist that hides whether a chat
exists, an unknown chat, the content bounds, and the rate limit and the gap on a clock the
test moves. It also holds duplicate suppression (a retry sends nothing, draws on no budget and
is not held to the gap; the window; a reused identifier; a failed send releasing its
identifier), the helper-gated listing of `react_to_message`, and the budget
`get_server_status` reports. `MessageToolTests` holds what a text may carry besides its words,
whose message can be edited or unsent and for how long, polls, and that taking something back
is not rate limited. `SendAttachmentTests` holds the same rules for a file, and
`OutgoingFilesTests` that no name, link or pipe reaches a file outside the folder one is sent
from. `InterfaceSendTargetTests` proves what an allowlist rests on,
against the committed Sonoma database: which row each spelling of a chat identifier resolves
to, that one naming SMS is not the iMessage chat, and that a message belongs to its own chat.
`MCPServiceWiringTests` then sends through the composed router with a recording target:
sending ships off and the refusal is an `mcp.send_refused` record with only its declared keys;
switched on, a send reaches the target and raises one alert naming the token and the chat in
its body and neither in its title; and a request a proxy carried sends only to its token's
allowlist. **No suite sends through `MessageSender`**: both of its backends wait for the row
Messages writes, which only Messages can produce (see "What a fixture database cannot tell
you").

**The contact index: behavior AND cost.** `ContactSearchTests` covers paging, SQL search and
ordering; `ContactEnablementTests` covers which contacts are served; `ContactPageCostTests`
covers what a page costs. The split is deliberate, because two of these fail in ways a
behavioral test cannot see.

*Cost.* Reading a page hydrates addresses in one query. The per-row form is for single lookups,
and using it for a list made a page of fifty issue fifty-two selects — an implementation that
passes every behavioral assertion in the suite. The test counts statements through GRDB's
trace hook (installed via `Configuration.prepareDatabase`, the only hook that sees the reads
inside `database.read`) and asserts the count does not grow with the page. It also asserts the
addresses still ARRIVE, because a batch that returned none would be very fast indeed.

*Surviving a re-index.* `reindexAll` deletes every address-book row and re-inserts it, so
anything about a contact kept on `contact` is wiped whenever the address book is re-read. The
test performs exactly that delete-and-reseed and asserts a disabled contact is still disabled.
Without it, enablement stored as a column passes every other test here and silently reverts in
the field.

*The lookup cache.* A disabled contact must stop resolving a handle to a name, and the
resolution cache holds records by address — so the test warms the cache first, then switches
the contact off, then asserts the lookup misses. Without the warm-up it passes against an
implementation whose setting takes five minutes to take effect.

**Messages-backed interfaces.** Every operation carried out by Messages reports a backend refusal
as `IMessageError` (HTTP 500, `error.type = "iMessage Error"`) rather than as a generic
`Server Error`, and a `BadRequest` the interface raised itself still arrives as a 400.
`ChatFailureTests` asserts this by walking **all twenty-four** chat operations rather than
sampling: the risk with a rule applied call site by call site is not that the rule is wrong, it is
that one call site was missed, and only an exhaustive walk finds it. Verified non-vacuous by
unwrapping one operation and confirming the walk fails.

`FailingPrivateAPI` (`Tests/BBTestSupport/`) is the fake that makes this reachable. It conforms
to the whole of `PrivateAPI` and throws from every member, which is affordable because each one is
`async throws`: **every stub body is `throw error` and no return value has to be constructed**.
Reach for it for the exhaustive walks above rather than writing a narrower stub; a selective one
cannot catch the missed call site. `InterfaceFixtures` supplies the empty database these interfaces
need to exist but never read.

**When the helper answers.** A double that throws can only ask "was this wrapped". Everything on
the other side (did the interface send down what the caller asked for, does it return what came
back) needs one that succeeds, and for a long time none existed: a conformance was an
all-or-nothing 76-member obligation, so the failing double was the only one anybody could justify
writing.

`PrivateAPI` is now a composition of sixteen ROLES (`PrivateAPIConnection`, `MessageSending`,
`ChatMuting`, `HandleAvailability`, `FaceTimeControl`, …), and each interface declares the roles it
calls as its `MessagesBackedInterface.Helper`. `HandleInterface`'s slice is three methods and
`AttachmentInterface`'s is one, so a succeeding stub for either is a dozen lines:
`Tests/BBTestSupport/SucceedingHelpers.swift`, driving `HelperSuccessPathTests`. Two rules there: a stub **records what
it was asked**, because half the value is asserting what went down rather than what came back; and
an unarranged member **throws** rather than returning a default, so a test that wanders onto an
unexpected path fails there instead of passing on a zero value.

Prefer the narrowest role that covers the operation. A real `any PrivateAPI` still satisfies every
one of them, so nothing at the composition root changes.

**Where a suite lives.** `BBInterfacesTests` stands up ONE interface against a repository and a
helper double and asserts what it does, in the interfaces layer's own vocabulary. It builds no
`AppContext` and links no transport, which is the property that makes it worth having: a failure
there points at the interface. `CompositionTests` is for what genuinely spans layers: the wiring
assertions, and the suites that check an `InterfaceError` reaches a client as the right envelope,
which needs BBInterfaces, BBHandlers and BBHTTPAPI at once.

Fakes both need live in `BBTestSupport`, a plain library target under `Tests/`. It belongs to no
product, so nothing ships it, and everything in it is `package` API reached with no `@testable`,
which is what lets it be a library at all. Two copies of a fake is how two copies drift, and a drifted fake
is worse than none: both suites go on passing. It holds:

| What | For |
|---|---|
| `Repository` | The checkout root, found once and checked, for any test that reads a file in the tree: `Repository.url("Fixtures/http")`, `Repository.read("docs/AUDIT_LOG.md")`. A test never climbs out of its own `#filePath`; `SourcePathPolicyTests` fails the build on one that does. |
| `SourceScanner` | The one walk over the tree a policy test reads, with comments lexed out and a floor on what it finds. |
| `TestSettings` | A `SettingsStore` over an in-memory `app.db`: `store()` with `SettingsSchema` alone, or `store(database:)` over a database the suite also reads. |
| `CommittedChatDB` | A private copy of a committed `chat.db` fixture (`copy`), or a WAL copy with its writer held open (`walCopy`). A copy belongs to a scope and is removed, sidecars and all, when the scope ends: the suite declares `.removingChatDBCopies`, and a harness with a lifecycle of its own (`ReplayServer.run`) calls `withCopies`. A copy made outside a scope throws, so a forgotten removal fails on its first run instead of filling the temporary directory. |
| `LegacyConfigDatabase` | An Electron install's `config` table, for the import and its wiring. |
| `waitUntil`, `waitFor` | Polling for state another task changes, throwing at the deadline. |
| `InterfaceFixtures` | An empty chat.db, and the repository and serializer an interface needs, for paths that fail before a row is read. `staging` is where an interface built for a test copies an attachment: a temporary directory for the process, never Messages' container, which the server's `AttachmentStaging.messages` writes to. Every interface that sends a file takes its staging as a required parameter, so a test cannot reach Messages' directory by leaving it out. |
| `FailingPrivateAPI`, `SucceedingHelpers` | Private API doubles for the failure and success paths. |
| `RecordingAlerts` | Every raise as the alert the drawer would show, and the errors as themselves. |
| `RecordingSink` | An event sink that keeps the events, their names and their payloads. |
| `CapturingAuditor<Event>` | Any one-method auditing seam's events, in order. It conforms to BBAuth's two seams; a seam only one target tests conforms in that target. |

`Repository`, `SourceScanner`, `PolicyRule`, `TestClock`, `waitUntil`, `waitFor` and
`FakeHTTPTransport` (the network for every outbound client, answered by a handler and recording
what it was asked) are in `BBTestCore` (`Tests/BBTestCore/`), which needs nothing above BBCore
but the leaf `BBHTTPClient`, and `BBTestSupport`
re-exports it. A target that uses only those depends on `BBTestCore`, so a change to a domain
module the fakes link does not reach it, and the test selector in
`Tools/package-graph/affected-tests.py` does not run it for one.

A fake one target uses stays in that target. Two fakes that share a name and genuinely differ
are renamed until the name says how: the notification provider that records
(`RecordingProvider`, BBEventsTests) and the one that drops everything (`InertProvider`,
CompositionTests); the helper transport (`StubHelperTransport`) and the download transport
(`StubToolTransport`). BBIMessageTests' `ChatDatabaseFixture` builds a synthetic schema and is
not `CommittedChatDB`.

**A test that races a write against a poll holds the task and awaits it.** Two of these
existed and both wrote `Task.detached { try? await ... }`, which discards the error. When the
write failed the poll simply ran to its limit, so the failure arrived sixty seconds later
reading "answered before the join": a true sentence about an entirely different cause, and
one that sends you reading the hydration logic rather than the test's own write. Hold the
`Task`, `await` its value before the assertions, and let a failed write fail as itself. Pass
an explicit policy too where the API takes one: `SendHydrationTests.waitsForTheChatJoin` was
the only test in its file taking the sixty-second default, which is what made its flake
expensive as well as misleading.

**Diagnostics separation.** `log.error(…)` alone creates **no** `UserAlert`; `alerts.raise(…)`
creates exactly one; repeated raises with the same `dedupeKey` coalesce and increment
`occurrenceCount`; `GET /api/v1/server/alert` returns the legacy field shape (asserted by **set
equality** on the key set); a Copy Diagnostic Report bundle contains **no value sourced from a
setting marked `isSecret`**.

**Payload codecs.** `legacy-v1` output byte-identical to captured fixtures. `sealed-v2` verified by
**decrypting what it produced with a real keypair**: a codec round-tripped only through its own
encoder proves nothing, since the same bug on both sides cancels out, plus tamper tests on the
ciphertext, the header and the sender hint, and a wrong-key test. Per-device negotiation verified
by registering one legacy device and one `sealed-v2` device and asserting **one event produces two
different payloads in one send**.

**Socket conformance.** Replay the captured handshake and frame transcript for both transports and
both EIO3 and EIO4, asserting frame-level equality. Verified against the canonical
`socket.io-client@4`, including the polling→websocket upgrade and the silent close on a bad
password.

> A cautionary case worth keeping in mind: the packet codec and server existed with golden-vector
> tests and **nothing was mounted**: `/socket.io/` 404'd and no client could connect, while every
> unit test in the module passed.

**Settings.** Every key round-trips to its declared type, with explicit cases for a numeric setting
whose value is `0` or `1`, a password of `"1"`, and a delay stored as `"0.0"`. Secrets land in the
Keychain and plaintext rows are gone. `RenderableSettingsTests` fails when a setting declares a
presentation and is missing from `Settings.renderable`; `SettingApplicationTests` pins which
settings need a restart to apply and that every legacy row stays hidden.

`KeychainFallbackTests` covers the one place the Keychain is exercised for real rather than
through `InMemorySecretStore`. Two halves. `KeychainFallback.decide` is the rule as a value —
which `OSStatus` from the data protection keychain means "try the legacy one", and which of
those also means "this build has no entitlement" — because as control flow it is reachable only
through a real Keychain on a real signature, and the case most easily got wrong (a lookup
answering `errSecItemNotFound`) could then be stated by no test. The other half seeds an item
into the legacy keychain with `SecItemAdd` directly, under a per-run service name, and asserts
`KeychainSecretStore.get` finds it. Seeded directly on purpose: going through `set` would latch
`entitlementIsMissing` on the way in, and the read would then skip the data protection attempt
entirely — which is exactly how `CheckKeychain` passed over the bug for as long as it did.
`resetEntitlementLatchForTesting` is what puts the test in the app's ordering (read first) rather
than the probe's (write first).

`UnreadableSecretTests` holds the three-way verdict the store has to reach about a secret:
`readSecret` for the value, `presence(ofSecretKey:)` for existence without reading, and both
agreeing that a Keychain which *refuses* is not a Keychain with nothing in it. Including the
cases that look like nothing and are not — a secret genuinely stored as the empty string, and a
command-line override that must resolve without a Keychain call at all.

**Service lifecycle.** Start/stop ordering under a synthetic dependency graph, restart-with-
dependents on a `socket_port` change, gated services declining to start, and supervised
restart-with-backoff on a service that throws, with an alert raised on policy exhaustion.
`CanceledStartTests` holds a start that throws `CancellationError` part-way, first attempt or
supervised retry, to being stopped, dropped and reported as stopped, with no retry.

**Contacts.** Benchmark lookup against a synthetic 5,000-contact address book and assert it is an
**indexed lookup, not a scan**. Assert the bulk ingest never requests image data, that an
incremental re-index touches only changed identifiers, and that two contacts sharing a full name do
not collide.

**Memory.** Assert the budget table in CI on a fixture dataset, plus a 24-hour soak driving the
poller, socket and send paths that asserts a **flat** memory curve. Assert that downloading a large
attachment does not grow the heap proportionally to file size.

**Access control.** The highest-value test is the tunnel footgun: simulate requests arriving
through a trusted proxy and **assert the tunnel egress address is never blocked**, with failures
attributed to the forwarded client. Assert that with no resolvable client address the system falls
back to global throttling instead of blocking the proxy. Assert blocks expire on their TTL, survive
a restart, escalate on repeat offenses, that loopback and allowlisted CIDRs are never blocked, that
unblocking takes effect immediately, and that `bluebubbles-server clear-blocklist` recovers a fully locked-out
server.

**Permissions.** Assert Full Disk Access detection is the authoritative `chat.db` open. Assert
`AEDeterminePermissionToAutomateTarget` is called with `askUserIfNeeded: false` so status checks
never surface a prompt. Assert every deep link opens the correct pane, that the walkthrough refuses
to advance past an unmet required permission without a recorded acknowledgment, that revoking a
permission at runtime raises an alert, and that the registry refuses to start a service whose
required permission is missing.

**Message search.** Five suites, and the thing they mostly guard is not "does search work"
but "can the index ever return LESS than the server did without it".

*The defect itself.* `MessageSearchRoutingTests.emptyTextIsFoundThroughTheIndex` inserts a row
whose `text` column is empty and whose words live only in `attributedBody` — the macOS 26
shape — and asserts the **rows and the `total`**. Both, because they are computed by different
call paths sharing one predicate, and a page of matches beside a whole-database total is the
bug that made the incremental sync page everything.

*Never narrower than `LIKE`.* The index and the column answer different questions and neither
answer contains the other, so `ChatDatabase.resolve(_:scopingChat:)` ORs them. Three tests hold
that, each failing if the `OR` half goes: `infixTermFallsBackToLike` (a fragment mid-word — the
index matches no token, where `LIKE` finds every message holding it),
`partialIndexMatchStillUnionsWithLike` (the index matches *one* token by prefix, which looks like a
working answer while the other rows go missing) and `unspacedScriptFallsBackToLike` (`unicode61`
makes a whole Chinese sentence one token).

*The two ways the index can be silently wrong about which database it is describing.*
`replacedDatabaseDiscardsTheIndex` rewrites the pinned row's `guid`, which is what a restore
looks like, and requires the index to be thrown away; `deletingTheNewestMessageIsNotAReplacement`
deletes the newest row — which puts `MAX(ROWID)` below the cursor in a file nobody touched —
and requires the index to be **left alone**. The pair is the point: the first version compared
maxima and passed the first test while failing the second, which would have rebuilt the
whole index every time somebody unsent a message.

*Residue.* `deletedMessagesArePruned` deletes a message from `chat.db` and requires its words
to leave the index. It passes `pruneInterval: .zero` so the assertion does not turn on whether
the delete landed before or after the first sweep.

*The state machine.* `steadyStateIsNotABuild` indexes one arriving message and asserts health
is still `.running` — the shared walk used to announce `.building` on every page of both
phases, so one message left a finished index reporting itself as building for ever.

*The promises the copy makes.* `SearchIndexStoreTests` asserts that turning it off removes the
file **and its sidecars**, that the file is `0600` in a `0700` directory, and — as a privacy
assertion rather than a capability one — that a phrase query **fails**, because token positions
are what would make the index reconstructable into sentences.

Measuring any of this by hand needs care: a reader opened with `immutable=1` skips the WAL, and
on a live Mac that means invented orphans and a `MAX(ROWID)` several below the truth. See
`ReadOnlyDatabase`, which never sets it.

**Security regression suite.** Each finding of the 2023 report is a permanent test so it cannot
silently return: no plaintext credential on disk after provisioning; Keychain items carrying an
ACL bound to the app's code signature; the published ruleset denying `write` on `/server/config`
while `/server/commands` **remains writable**; the restart limiter capping at one per hour with
replayed and stale commands ignored; auto-remediation rewriting permissive rules **and a simulated
client still able to read config and write `nextRestart` afterward**; lockout triggering under
sustained failures with a `UserAlert` naming the source IP.

---

**Home, and the server's own numbers.** The dashboard is decided off the view and the
numbers are sampled on the server, so both halves are stated in tests rather than looked at.

*What a card says.* `HomeDashboardTests` poses `HomeDashboard` the questions a summary gets
wrong: a switched-off service is counted and not reported, a degraded service that measures
its progress is in flight and not a problem, failures list ahead of degraded ones, a failed
sign-in lands in its own hour and one outside the window is dropped, minutes fold into a
wider bucket by sum, peak or mean according to what the metric is, overlapping availability
spans count once, and a relative age is to the minute and never mentions seconds.

*What a visit costs.* `ScreenModelTests` pins `reload(for:unlessFresherThan:)`: a visit inside
the age with the same key reads nothing, a moved key or a stale value reads, a failed refresh
keeps the value and loses its freshness, a manual reload keeps the key, and a canceled read is
not a failure. `ReadFreshnessTests` pins the value type underneath. `HomePlaceholderTests`
asserts every placeholder carries every row a card can add, that a card has arrived only when
everything it draws has, and that a device or webhook version moves the Delivery card's key
and no other. `HomeDetailTests` round-trips the Basic/Advanced choice through a settings
store and reads an unknown spelling as Basic.

*What the server counts.* `ServerMetricsTests` drives `ServerMetrics` on a manual clock:
requests, events and pushes count from start, a finished minute holds that minute's
difference and reaches `MetricsStore`, a helper's availability span opens and closes with its
connection, stopping closes every span and a span a crash left open is closed at the next
start, and nothing older than the retention window survives a prune. Its `wiring` test reads
the `ServerComposition` family and the services for the four lines that, deleted, leave everything
above passing and the dashboard reading zero.

*What the message queries return.* `MessageActivityQueryTests` seeds a fixture `chat.db` and
asserts each message is counted once in its local hour, the day's offset moves it out of its
UTC hour, start is inclusive and end exclusive, a tapback is neither a message nor the start
of a conversation, twins under two service prefixes are one entry, and an old conversation's
new service twin is not a new conversation. `MessageFlowTests` covers the day boundaries,
including a 23-hour day across a clock change, and the fold into days and the heatmap.

## What CI cannot cover

Private API, permissions and AppleScript need a real Mac. **A green PR is meaningful but not
sufficient before a release.**

Two categories are only reachable by *running* the thing:

- **Wiring.** Static sweeps find code with no caller; they cannot tell you whether a wired call
  site is *correct*. Live exercises are what found duplicated sends, a silent `sendAttachment`, a
  `setDisplayName` timeout, a contacts wipe, and a misleading AppleScript error, none of which any
  static analysis would have shown.
- **Host-environment behavior.** `NSAppleScript` re-entrancy under a nested run loop, and TLS
  hostname selection: a SAN dNSName is an ASN.1 IA5String and the macOS default computer name is
  `<Name>’s MacBook Pro` with a **U+2019 apostrophe**, so certificate generation throws on a stock
  Mac and HTTPS silently degrades.

**Manual end-to-end on a real Mac** with Full Disk Access and SIP disabled: send text and
attachment via both backends; create a group; rename it; add and remove participants; send and
remove a tapback; edit and unsend; receive a message and confirm it arrives over socket, push and
webhook simultaneously with the correct per-sink payload shape; toggle each proxy service; change
the password mid-session and confirm connected clients are kicked; pair a device and confirm it
keeps working after the password changes.

**Opt-in live tests** sit between the two. `TailscaleLiveInstallTests` downloads the
recommended Tailscale archive from `packages.macports.org` into a temporary directory, checks
its signature against the MacPorts key in `MacPortsRepository.archiveKeys`, and runs both
`tailscaled` and its `tailscale` companion. It is the only check that the shipped key is the
one MacPorts signs with and that the pinned version is still on the server, and it is skipped
unless `BB_LIVE_TOOL_INSTALL=1` is set, because it needs the internet and a 33 MB download:

```bash
BB_LIVE_TOOL_INSTALL=1 swift test --filter TailscaleLiveInstall
```

Run it after bumping a Tailscale pin, on each architecture the pin covers. What it does not
reach is the daemon signed in (the browser link, `serve` and `funnel`) which needs a tailnet
and a person, and is on the manual list above.

`LiveSendTests` sends one real message through the real AppleScript runner and waits for its row
in `chat.db`, in the chat it named and marked as sent. It is skipped unless `BB_LIVE_SEND_GUID`
names a chat you may message, and `RealSenderPolicyTests` fails the build if that gate is removed:

```bash
BB_LIVE_SEND_GUID='iMessage;-;someone@example.com' swift test --filter LiveSend
```

A failure with error 22 is Messages reporting that the address is not registered for iMessage.
The script itself succeeded, which is why the test reads the row rather than the sender's answer.

`ConformanceHarnessTests` runs the Model Context Protocol's own conformance suite against the
MCP endpoint. The unit suites in `BBMCPTests` assert this server's reading of the
specification; the suite asserts the specification's. It is the npm package
`@modelcontextprotocol/conformance`, pinned to **0.2.0-alpha.12** in `ConformanceSuite`: a
prerelease, because it is the newest release with scenarios for the 2026-07-28 revision, and
every server scenario of the newest stable release (0.1.16) is in its 2025-11-25 set. It is
skipped unless `BB_MCP_CONFORMANCE=1` is set, because `npx` downloads and runs the package:

```bash
BB_MCP_CONFORMANCE=1 swift test --filter ConformanceHarnessTests
```

The suite cannot send an `Authorization` header, so it is never pointed at a server. The
harness mounts `MCPEndpoint.handle` on a loopback port inside the test process, over scripted
data and one fixed caller, and runs the suite twice, once per protocol era
(`--requirements 2025-11-25`, then `--requirements 2026-07-28`). Most of the suite's scenarios
are for parts of the protocol this server does not offer (resources, prompts, completion,
logging, progress, requests to the client), so each run is given a baseline, written from
`ConformanceSuite.expectedFailures`, where every entry carries its reason. The suite enforces
the baseline in both directions: a failure that is not on it fails the test, and so does an
entry that has started passing. One entry is a deliberate difference rather than an absent
feature: the suite expects a loopback `Origin` to be served, and this endpoint refuses every
`Origin`. Set `BB_MCP_CONFORMANCE_OUTPUT` to a directory to keep each check's JSON and the
suite's log. Run it after changing `MCPEndpoint`, `JSONRPCCodec` or the tool registry's
framing, and when adopting a newer release of the suite, which is an edit to the pin.

**CI itself** is verified too: a PR from a **fork** builds and tests green with no secrets
available; the release workflow refuses a tag that is not an ancestor of the default branch, and
refuses a tag whose version disagrees with the app target.

---

## The recorded fixtures are replayed

`Fixtures/http/` holds the recorded request/response pairs from the reference server, one file
each, and they are the most precise statement of the contract this project has. `FixtureReplayTests` replays the
v1 subset against a real listener on every run; see **Fixture replay** above for what it compares
and why the baseline is a ratchet.

The harness exists because the gap is not theoretical. Two `POST /api/v1/backup/*` defects sat in shipped code and were found by reading a fixture rather
than by a failing test: the response carried a `data` key the reference does not send, and the
success message fell back to `"Success"` because its `SuccessMessages` key was misspelled. Both
were single-line diffs against a fixture that was already committed.

`SideBySideRunner` still cannot run here, and correctly says so: value-level parity needs both
servers live against one database, which is `bb-parity` and a Mac.

---

## Success-message keys must name real routes

`SuccessMessageTests` checks the message STRINGS. `SuccessMessageKeyTests` checks the KEYS, and
they are different failures: a key matching no route is not a wrong string, it is a string
nothing looks up, so the route silently answers `"Success"`: the exact bug the table was added
to fix, returning as a typo. Four keys had drifted (`backup.saveTheme`, `backup.saveSettings`,
`chat.setIcon`, `chat.removeIcon`; the routes are spelled `create…`, `setGroupIcon`,
`removeGroupIcon`).

The check runs against `RouteCatalog.routes`, not `RouteTable.groups`, because two of the four
belonged to additive routes a v1-only check would not have seen.

---

## Do not grep for whether a handler is implemented

Handlers are not all registered from a string literal. Several are registered from a loop:

```swift
for (name, pinned): (HandlerID, Bool) in [("chat.pin", true), ("chat.unpin", false)] {
```

so `grep 'registry.register("chat.pin")'` finds nothing and reports a working route as missing.
Backups are registered the same way, through `HandlerID(id)` built from a variable. **The
authoritative answer is `HandlerRegistry.missing(for:)`**: the same question the router asks at
mount time, and the count is logged at start-up as `"Endpoints not yet implemented"`.

---

## Source-scanning policy tests read through one scanner

A rule the compiler cannot check ships with a test that reads the tree for it. The table below
is the list, generated from the suites themselves by `swift run bb-docs emit`: every test file
outside `Tests/BBTestCore` whose code calls `SourceScanner.`, whatever it is named, and each
`PolicyRule` it declares, in order. A suite that frames no failure of its own (a wiring check
that reads one file) has one row, the opening sentence of its header. `AGENTS.md` states the
rule and links here. A new scanner needs no row written: `emit` adds it.

A scanner that compiles against nothing but `BBTestCore` (and `BBLintConfiguration`, the leaf
that reads `.swiftlint.yml`) goes in `Tests/SourcePolicyTests`, whatever module it polices.
They share one process there, so the tree is read and lexed once per run rather than once per
target, and the test selector runs them for a change to any path they read rather than with
the module they sat beside. A scan that needs a module's types to
compile, such as a parity check against a route table, stays in that module's target.

A scanner builds every regular expression through `SourceScanner.regex(_:)`, which sets simple
word boundaries. Swift's default is Unicode's, under which `store.get` and
`BBAppleScript.AppleScriptRunner` are each one word, so a `\b` after a dot never matches and
the scanner passes a tree full of what it refuses. `ScannerRegexPolicyTests` refuses any other
constructor, and a `\b` in a regex literal.

<!-- BEGIN GENERATED: policy-scanners (swift run bb-docs emit) -->

| Suite | Rule | Fix | Written in |
|---|---|---|---|
| `AccessibilityPolicyTests` | A control a person can press has a name: a label that is only an image is an unnamed button to VoiceOver, and a tooltip cannot fix that. | Add `.accessibilityLabel("…")` naming the ACTION, as the button does for a sighted person, or give the label text. | Sources/BlueBubblesApp/AGENTS.md, "A control a person can press has a name" |
| `AlertIdentityPolicyTests` | An alert source, an error domain and a dedupe key come from the constants in `Sources/BBCore/AlertIdentity.swift` or a module's `AlertIdentity+<Module>.swift`, never from a string at the raise site. | Use an existing `Subsystem` or `AlertKey` constant, or add one to the identity file of the lowest module every raiser links (BBCore's when they share nothing else), with a comment saying where the value goes. Keep any value already on the wire as it is. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `AlertIdentityPolicyTests` | The identity constants are declared in BBCore's `AlertIdentity.swift` and in at most one `AlertIdentity+<Module>.swift` per module, each listed in this suite. | Add the constant to the module's existing identity file, or list a module's first one in `identityFiles`. Never declare a constant in a second file of the same module. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `AllocationPolicyTests` | The helper allocates an IMCore object through `IMCoreRuntime.create(_:_:_:)`, which owns the +1 that `alloc` returns and `init` consumes; nothing else names an ownership-transferring selector. | Replace the `alloc`, `new`, `copy` or `mutableCopy` send with `IMCoreRuntime.create`. | Helper/AGENTS.md, "Allocation" |
| `AllocationPolicyTests` | An allocation is never separated from its initializer: no `init…` selector travels through `invoke` or `send`, and no vended allocator exists. | Construct with `IMCoreRuntime.create(_:_:_:)`, class, initializer and arguments in one call. | Helper/AGENTS.md, "Allocation" |
| `AmericanSpellingPolicyTests` | Prose and every identifier we own are spelled in American English. | Use the American spelling each line names. A stored or wire value keeps its spelling: rename the Swift name around it, and allowlist the value here with the reason. | docs/NAMING.md, "Spelling" |
| `AuthClockPolicyTests` | BBAuth reads the time from the `BBClock` it is given, never from the wall clock. | Read `clock.now` from the injected `BBClock` instead of `Date()` or `Date.now`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `BlockingCallPolicyTests` | The Automation consent check is called in `automationConsent` only, because it blocks the calling thread on an XPC round trip and on a person. | Call `automationConsent` instead of `AEDeterminePermissionToAutomateTarget`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `BlockingCallPolicyTests` | `automationConsent` runs only inside `boundedSyncProbe`, on a thread of its own, never on the cooperative pool. | Wrap the call in `boundedSyncProbe { … }`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `BlockingCallPolicyTests` | `SMAppService` is called from `LaunchAtLogin` only, and only inside `offThePool`, because each call blocks its thread on Background Task Management. | Add a `LaunchAtLogin` method whose body runs inside `offThePool { … }` and call that. | Sources/BBSystem/LaunchAtLogin.swift, its header |
| `BlockingCallPolicyTests` | The whole-address-book enumeration runs in `ContactsIngestor.stream`, and `stream` runs only inside `onOwnThread`, because it holds its thread for the whole pass. | Enumerate inside `ContactsIngestor.stream`, and call it from `onOwnThread { … }`. | Sources/BBCore/OwnThread.swift |
| `BundleClassificationTests` | Every test target in `Package.swift` is listed in exactly one of `Tools/compat/os-dependent-bundles.txt` and `Tools/compat/os-independent-bundles.txt`, with the reason, and each line names a test target. | Add the target to the list it belongs in, with a one-line reason: os-dependent when its answer comes from the OS (SQLite, Foundation's encoders, the system), os-independent otherwise. Remove a line for a target that no longer exists. | docs/agents/workflow.md, "The OS-dependent subset is one list" |
| `BundledHelperPathTests` | A release build injects only the helper in its own bundle: the helper flags are honored under `#if DEBUG` and nowhere else, and no setting names a helper. | Keep `HelperOverride.isHonored` true under `#if DEBUG` only, and return the bundled path before the launch arguments are read when it is false. | docs/agents/private-api.md, "Only the bundled helper is injected" |
| `ChatDatabaseSafetyTests` | Apple's chat.db handle, `ReadOnlyDatabase`, is held only by the BBIMessage files that own a chat.db repository, so every query against it is written against the two rules in `ChatDatabase`'s header. | Query it through `ChatDatabase` or `StickerRepository`, or add the file to `chatDatabaseReaders` in this suite after reading their headers. | docs/agents/database.md, "`chat.db`: read-only, and structurally so" |
| `ChatDatabaseSafetyTests` | No file under Sources/ holds its own GRDB connection outside the five that own one, because a connection is read-only only when whoever opened it said so. | Reach chat.db through `ReadOnlyDatabase` and app.db through `AppDatabase`, or add the file to `rawConnectionOwners` with the database it opens and why. | AGENTS.md, "`chat.db` is Apple's, and it is opened read-only by construction" |
| `ChatDatabaseSafetyTests` | No chat.db query selects every column: Apple's schema changes per release, and `SELECT *` binds the query to the columns of one machine. | Name the columns the query reads. | docs/agents/database.md, "Never `SELECT *`" |
| `ChatGUIDClausePolicyTests` | A chat-GUID clause in SQL is built only by `MessageQueryPlan.chatCondition`, never by hand against a chat alias's `guid`. | Call `MessageQueryPlan.chatCondition(_:alias:)` and interpolate the `SQL` it returns, which carries its own arguments. | AGENTS.md, "Chat GUIDs are not stable and not comparable" |
| `ChatGUIDClausePolicyTests` | A requested chat GUID is resolved by `ChatGUID.matchPlan()`, which honors the service it names; nothing outside `ChatGUID` expands it with the service-blind `lookupCandidates()`. | Resolve it through `ChatGUID.matchPlan()`, or in SQL through `MessageQueryPlan.chatCondition(_:alias:)`. | AGENTS.md, "Chat GUIDs are not stable and not comparable" |
| `ChatGUIDClausePolicyTests` | Every helper send resolves its chat through a lookup that checks the service the GUID named, because Messages can hold an address's iMessage and SMS conversations as one chat. | Use `IMChatRegistry.requireChat(forSending:)` or `requireConversation(forSending:)`. | AGENTS.md, "Chat GUIDs are not stable and not comparable" |
| `CodePatternPolicyTests` | A `try?` says where the failure goes, in a comment on its line or the three above it; the unexplained ones may only become fewer. | Propagate the error, or say in a comment where the failure is reported or why the value is only a glance. When the count falls, lower the ceiling. | AGENTS.md, "A `try?` says where the failure goes." |
| `CodePatternPolicyTests` | Work that outlives its caller belongs to an owner that can cancel it; the bare `Task {` outside the app may only become fewer. | Use an `OwnedTask`, `SingleFlightTask` or `DrainLane`, or await the work. When the count falls, lower the ceiling. | docs/agents/performance.md, "Timeouts, waits, retries and long-running tasks each have one door" |
| `CodePatternPolicyTests` | `@unchecked Sendable` turns the compiler's check off; the count may only fall. | Hold the mutable state in `Locked` (an `OSAllocatedUnfairLock` in the helper) and drop the annotation. When the count falls, lower the ceiling. | docs/agents/performance.md, "Locks" |
| `CodePatternPolicyTests` | A `DispatchQueue` is a second concurrency model beside the cooperative pool; the count may only fall. | Use an actor, `onOwnThread` for blocking work, or `Locked` for shared state. When the count falls, lower the ceiling. | docs/agents/performance.md, "Async boundaries that have already bitten" |
| `CodePatternPolicyTests` | A `static let shared` is a dependency nothing injects; the count may only fall. | Build the value in the composition root and hand it to what uses it. When the count falls, lower the ceiling. | docs/agents/architecture.md, "The composition root" |
| `CodePatternPolicyTests` | Shared state on the server is a `Locked`, whose state is reachable only inside `withLock`; a direct `OSAllocatedUnfairLock` may only become rarer. | Use `Locked<State>`. When the count falls, lower the ceiling. | docs/agents/performance.md, "Locks" |
| `CodePatternPolicyTests` | A wait goes through a BBCore door (`withTimeout`, `poll`, `retrying`, a `DrainLane` debounce); a bare sleep outside them may only become rarer. | Use the door for the shape: a deadline, a retry schedule or a debounce. When the count falls, lower the ceiling. | AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a long-running task." |
| `CodePatternPolicyTests` | A loop that runs until canceled is `poll` or `retrying` with a `RetrySchedule`; the hand-written `while !Task.isCancelled` loops may only become fewer. | Use `poll` or `retrying` (`BBCore/Polling.swift`). When the count falls, lower the ceiling. | AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a long-running task." |
| `CodePatternPolicyTests` | A deadline is `withTimeout`; a task group racing a sleep may only become rarer. | Use `withTimeout(_:operation:)`. When the count falls, lower the ceiling. | AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a long-running task." |
| `CodePatternPolicyTests` | A wait with a deadline, or one whose resumer may fire twice or never, is `awaitContinuation`; a raw continuation is only for a callback that resumes exactly once, and those may only become fewer. | Use `awaitContinuation(timeout:timeoutError:register:abandon:)`. When the count falls, lower the ceiling. | AGENTS.md, "Never hand-roll a timeout, a wait, a retry loop or a long-running task." |
| `CodePatternPolicyTests` | A case is identity and its title is a computed property; the enums whose raw value is the words a person reads may only become fewer. | Give the enum a `title` property and let the raw value go (or make it the wire value it is, and allowlist the file with the contract). When the count falls, lower the ceiling. | Sources/BlueBubblesApp/AGENTS.md, "A case is identity; its title is a computed property" |
| `CodePatternPolicyTests` | Chat GUIDs are never compared with `==`; the comparisons left may only become fewer. | Use `ChatGUID.sameChat(_:_:)`. When the count falls, lower the ceiling. | AGENTS.md, "Chat GUIDs are not stable and not comparable." |
| `CodePatternPolicyTests` | A `#if DEBUG` is behavior a release build never runs and CI never tests; the count may only fall. | Gate the behavior on a setting or a route requirement instead. When the count falls, lower the ceiling. | docs/TESTING.md, "Counted patterns" |
| `CodePatternPolicyTests` | A `try?` on an `IMCoreRuntime` call folds "this macOS lacks the selector" into the same nil as "the property is nil"; the ones left are effects and refusals reported elsewhere, and may only become fewer. | Read through `IMCoreRuntime.readObject` / `readString` / `readBool` and the rest, which record a missing selector; pass `absence: .expected` or `.expectedBefore(macOS:)` where absence is the answer. When the count falls, lower the ceiling. | docs/agents/private-api.md, "Optional reads record what is missing" |
| `CommentReferencePolicyTests` | A type, member, test or file named in code font, in a comment or a document, exists under that name: code font is a claim the reader acts on. | Point the span at the current name; write a former or foreign name in plain prose; or, if it is Apple's, JavaScript's or Dart's and code never spells it, add it to `external` with whose it is. | docs/WRITING.md, "Code font is a claim that the thing exists" |
| `CommentReferencePolicyTests` | Every `external` entry is still consulted: one that nothing names any more, or that the tree spells, is stale. | Remove the entry. | docs/WRITING.md, "Code font is a claim that the thing exists" |
| `CompatibilityContractTests` | What the corpus IS, and what the diff engine does with two objects. Not the replay. |  |  |
| `CompletionBoundPolicyTests` | Every wait on an IMCore completion has a deadline: a completion that never fires would otherwise park the helper for good. | Use `wait(timeout:onTimeout:)` and say what the absent answer is. | Helper/AGENTS.md, "Bridging a completion block" |
| `CompositionRootImportPolicyTests` | A file in Tests/CompositionTests imports BlueBubblesServerCore: a suite that needs one module belongs in that module's test target. | Move the suite to `<Module>Tests` (a listener comes from BBTestHTTP, a fake from BBTestSupport), or list it in `staysWithoutTheRoot` with the reason. | docs/agents/workflow.md, "One rule: a unit test goes in `<Module>Tests`." |
| `CompositionRootImportPolicyTests` | A file in Tests/CompositionTests names a type BlueBubblesServerCore declares: a suite that imports the root and names nothing in it exercises some other module. | Move the suite to the target of the module it exercises, or list it in `staysWithoutTheRoot` with the reason. | docs/agents/workflow.md, "One rule: a unit test goes in `<Module>Tests`." |
| `ContactsPromptPolicyTests` | Only the permissions layer asks a contact store for access, so the system dialog appears when a person asks and never when a service starts. | Go through `PermissionsService.request`, and list the caller in `UnansweredContacts`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ContactsPromptPolicyTests` | Neither the Contacts service nor the ingestor names a prompt: both run with no person asking. | Remove the request; read what access there is and let the permissions layer ask. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ContinuationDeadlinePolicyTests` | A wait that somebody else resumes, with a deadline, is never a raw continuation raced against a sleep. | Use `awaitContinuation(timeout:timeoutError:register:abandon:)` in BBCore/Timeout.swift and store the `OnceContinuation` it hands back. | AGENTS.md, "Never hand-roll a timeout" |
| `ContinuationDeadlinePolicyTests` | A loop bounded by a deadline or a count never sleeps with `try?`, which spins the loop to its end once the caller is canceled. | Use `poll(_:within:)` or `retrying` with a `RetrySchedule` in BBCore/Polling.swift, which end on cancellation. | AGENTS.md, "Never hand-roll a timeout" |
| `ContinuationDeadlinePolicyTests` | A loop whose catch-all wraps a throwing sleep says what it does with cancellation, or it counts the cancellation as one more failure and goes round again. | Rethrow with `catch is CancellationError`, or check `Task.isCancelled` or `checkCancellation` inside the loop. | AGENTS.md, "Never hand-roll a timeout" |
| `DaemonLedgerPolicyTests` | Nothing declares or reaches a process-wide daemon ledger: the one the composition root built is passed to whatever spawns. | Take the ledger the caller was given instead of a `.shared` default. | docs/agents/decisions/services.md, "A daemon never outlives the server unnoticed" |
| `DaemonLedgerPolicyTests` | Only the composition root names the installation's ledger file. | Build the ledger in `ServerComposition` and pass it down. | docs/agents/decisions/services.md, "A daemon never outlives the server unnoticed" |
| `DesignTokenPolicyTests` | A corner radius under Views/ is a `SettingsMetrics` token, never a literal. | Use `SettingsMetrics.cardCornerRadius`, `tileCornerRadius`, `fieldCornerRadius` or `rowCornerRadius`, or name a control's own geometry as a constant in its file. | Sources/BlueBubblesApp/AGENTS.md, "A measurement is a token from `SettingsMetrics.swift`" |
| `DesignTokenPolicyTests` | A sheet's size is a `SheetSize`, never a literal ideal width or height. | Add or use a `SheetSize` and frame the sheet with `.sheetFrame(_:)` or `SheetScaffold(size:)`. | Sources/BlueBubblesApp/AGENTS.md, "Sheets declare a `SheetSize`, never a fixed" |
| `DocumentationDriftTests` | What AGENTS.md and the agent-facing documents state about this repository is still true. |  |  |
| `DocumentationStyleTests` | A document or a Swift comment is written timelessly: no word that dates it to the moment it was written. | State the fact without the anchor, or move the dated statement to a decisions file with a date or a version. | docs/WRITING.md, "Write timelessly" |
| `DocumentationStyleTests` | A document or a Swift comment uses no Latin abbreviation. | Write `for example`, `that is` or `and so on`, or rewrite the sentence so it needs none. | docs/WRITING.md, "No Latin abbreviations" |
| `DocumentationStyleTests` | A document or a Swift comment uses inclusive terms. | Write allowlist or blocklist, and `final check` rather than `sanity check`. | docs/WRITING.md, "Inclusive terms" |
| `DocumentationStyleTests` | A comment in Sources/ or Helper/ states the decision and the failure it prevents, not what the code used to do; the count of "used to" may only fall. | Rewrite the sentence in the present tense ("without X, Y happens"), or move the history to a decisions file. When the count falls, lower `usedToCeiling` to match. | docs/WRITING.md, "State the decision and the failure it prevents" |
| `ErrorSentencePolicyTests` | Error text a person will read comes from `DiagnosticText.sentence(for:)`, never from a `localizedDescription` read beside it. | Replace the `localizedDescription` read with `DiagnosticText.sentence(for:)`, or list the file in `allowed` with the reason the read is not a sentence for a person. | AGENTS.md, "Error text a person will read goes through `DiagnosticText.sentence(for:)`" |
| `ErrorSentencePolicyTests` | Text a person reads is never `String(describing:)`, which prints a Swift enum (`tooPredictable(bits: 34.2, minimum: 60.0)`) at them. | Use `DiagnosticText.sentence(for:)` for an error, or the value's own sentence (`description`, `body`, `title`) where it has one. | Sources/BlueBubblesApp/AGENTS.md, "Error text goes through `DiagnosticText.sentence(for:)`." |
| `ErrorTypePolicyTests` | An error type declared under Sources/ conforms to `BBError`, or to `LocalizedError` where it cannot link BBCore, so `DiagnosticText.sentence(for:)` has a sentence to find. | Conform the type to `BBError` (a stable `code`, a `domain`, a `title` and a `body` written for a non-developer), or list it in `allowed` with the reason it never reaches a person. | AGENTS.md, "Error text a person will read goes through `DiagnosticText.sentence(for:)`" |
| `ExceptionBudgetTests` | Every exception the build grants is counted by a ledger in `ExceptionBudgetTests`, and no ledger holds more than its budget. | Fix the code so the exception is not needed. If it is needed, raise the ledger's budget in the same change and say in that change why the rule cannot hold. | docs/TESTING.md, "The exception budget" |
| `ExceptionBudgetTests` | Every exception list in a test target is counted by a ledger in `ExceptionBudgetTests`, so none can grow unseen. | Add a `Ledger` for the list with its current count, or, if it lists something other than exceptions, add it to `notExceptions` with what it is. | docs/TESTING.md, "The exception budget" |
| `ExpectIdentityPolicyTests` | No test writes `===` or `!==` directly inside `#expect(...)`, which crashes Swift 6.3 SILGen when an operand is an existential or `AnyObject`. | Bind the comparison to a local `Bool` (`let same = a === b`) and pass that to `#expect`. | Tests/SourcePolicyTests/ExpectIdentityPolicyTests.swift, its header |
| `FailureTranslationCoverageTests` | Every interface operation that reaches Messages has a failure-translation test, or is declared as not walked. | Add the operation to the suite that walks its type, or to `knownUncovered` with the reason. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FailureTranslationCoverageTests` | An operation that IS walked is not also listed as uncovered. | Remove the operation from `knownUncovered`. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FailureTranslationCoverageTests` | Every failure-translation suite on disk is registered in `walks`, or every assertion here is blind to it. | Add the suite and the type it exercises to `walks`. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FailureTranslationCoverageTests` | Every `knownUncovered` entry names an operation that reaches Messages. | Remove the entry, or rename it to the operation's current name. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FailureTranslationCoverageTests` | An entry in a walk over several interfaces names an operation exactly one of them declares. | Split the walk by type, or rename the entry to the operation it exercises. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FailureTranslationCoverageTests` | The helper is used inside `withMessages`, never returned from it. | Make the call inside the closure, so its failure is translated. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through the door" |
| `FrontEndPlumbingPolicyTests` | A front end builds no exporter, importer or migration run from storage's fields: `ServerComposition.Storage` hands them out. | Use `storage.exporter()`, `storage.importer()` or `storage.runMigration(_:)`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `FrontEndPlumbingPolicyTests` | A child model is attached and detached through the one attachment list, never by hand, so nothing is attached that the teardown forgets. | Go through `attachments.attach(_:_:)`, which records the detach in the same call. | Sources/BlueBubblesApp/AGENTS.md, "attach and teardown are one list" |
| `FrontEndPlumbingPolicyTests` | Every model with an `attach` conforms to `ServerAttachable`, or it cannot go through the attachment list and would be attached by hand. | Add the conformance in `ServerAttachments.swift`. | Sources/BlueBubblesApp/AGENTS.md, "attach and teardown are one list" |
| `FrontEndPlumbingPolicyTests` | A facade door never hands back the `AppContext` itself, which a caller can recover with `as? AppContext` from a capability existential. | Return the one thing the door opens, or a private forwarder. | Sources/BlueBubblesApp/AGENTS.md, "Reach the server through a facade, never `AppContext`" |
| `FrontEndPlumbingPolicyTests` | Only the model and the facades name `AppContext` or read a server's context. | Add a door to a facade in `ServerAccess.swift` and reach the state through it. | Sources/BlueBubblesApp/AGENTS.md, "Reach the server through a facade, never `AppContext`" |
| `FrontEndPlumbingPolicyTests` | Only the facades in `ServerAccess.swift` read a member of `AppContext`; the model passes the context to a facade and reads what the facade opens. | Add the door to `AttachmentSources` or a group in `ServerAccess.swift`. | Sources/BlueBubblesApp/AGENTS.md, "Reach the server through a facade, never `AppContext`" |
| `FunctionComplexityPolicyTests` | A function's body holds at most 60 lines of code, 15 decisions and 5 levels of nesting, and a function takes at most 6 parameters and no `Bool` with a default; one over a limit today is held at its recorded measure. | Split the function along the seams it already has: a function per branch, a type for the parameters that travel together, a second function or an enum naming each behavior in place of a flag. A record in `Tools/complexity/baseline.json` is raised only by hand, with the reason in the change. | docs/TESTING.md, "Function complexity" |
| `FunctionComplexityPolicyTests` | Each record in `Tools/complexity/baseline.json` holds at least one measure, and each measure is a metric this suite knows. | Correct the metric's name, or run this suite with `BB_LOWER_COMPLEXITY_BASELINE=1`, which rewrites the file from what it measures. | docs/TESTING.md, "Function complexity" |
| `FunctionComplexityPolicyTests` | Each record in `Tools/complexity/baseline.json` has a `kind`, `whole` for a function that is long by nature and stays so or `debt` for one that should be split, and a `reason` saying why, for that function. | Read the function and its file's header. Write `whole` with why splitting would scatter it, or `debt` with the seam it splits along. Nothing writes a reason for you. | docs/TESTING.md, "Function complexity" |
| `HandlerBoundaryPolicyTests` | A handler never takes the Private API client, the FaceTime coordinator or the FindMy runtime: logic behind a route lives on an interface. | Put the operation on an interface in `Sources/BBInterfaces/`, inside `throughMessages { … }` where it reaches Messages, and call that from the handler. | Sources/BBHandlers/AGENTS.md, "A handler does not take the helper" |
| `HandlerBoundaryPolicyTests` | A handler declares no serializer: a projection lives beside the type it projects. | Move the function to a `static` on the interface or a `json` on the record, so the app and a test reach the shape without HTTP. | Sources/BBHandlers/AGENTS.md, "Handlers are thin" |
| `HandlerBoundaryPolicyTests` | A handler never spawns a task: work that outlives the request belongs to an owner that can cancel it when the service behind it stops. | Hand the work to its owner, such as `ServerLifecycle.schedule` or a coordinator, instead of a `Task`. | Sources/BBHandlers/AGENTS.md, "Handlers are thin" |
| `HandlerBoundaryPolicyTests` | A handler does not import an infrastructure module outside the files that still do, and that list only shrinks. | Move the work onto an interface in `Sources/BBInterfaces/` and call it, or, if a file stopped importing the module, delete it from `infrastructureImports`. | Sources/BBHandlers/AGENTS.md, "Handlers are thin" |
| `HandlerBoundaryPolicyTests` | A handler never holds the secret store: it would read every secret the server keeps to answer a route that needs one or two Keychain items. | Compose a capability vending the store for those items (`PushCredentialProviding` for the Firebase documents) and read through it. | AGENTS.md, "a secret is never declarable" |
| `HandlerBoundaryPolicyTests` | Every send route claims its `tempGuid` through `WriteHandlers.send(claiming:...)`; no other handler file reaches the send cache. | Wrap the send in `Self.send(claiming:on:interfaces:reply:_:)` (WriteHandlers+Sending) instead of touching `sendCache`. | Sources/BBHandlers/AGENTS.md, "Handlers are thin" |
| `HandlerBoundaryPolicyTests` | A route that reads a `tempGuid` and sends claims it, so a retry is refused rather than sent twice. | Pass the `tempGuid` to `Self.send(claiming:on:interfaces:reply:_:)`, or to `Self.claiming(_:on:_:)` for a route whose answer is not the sent message, within a few lines of reading it. | Sources/BBHandlers/AGENTS.md, "Every send route is one call." |
| `HandlerBoundaryPolicyTests` | The inline `.object([` projections in handlers only go down. | Build the value with a `static` serializer on the interface, or a `json` on the record, and call that. If the count fell, lower `objectLiteralCeiling` to match. | Sources/BBInterfaces/AGENTS.md, "Interfaces return typed values" |
| `HelperVocabularyTests` | The client originates every helper command as a case of its action enum, never as a string literal. | Build the action's `HelperRequest` type and send it with `perform(_:)`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `HelperVocabularyTests` | A request payload is encoded and decoded only by its `HelperRequest` type, and a reply only by its reply type; neither the client nor a dispatch reads or builds one by hand. | Add or change the field in `Requests.swift` or `Replies.swift`, and pass the typed value through. | Helper/AGENTS.md, "Order of work" |
| `HelperVocabularyTests` | A wire field is a case on `WireKey`, never a string literal on either side of the helper socket. | Add the field to `WireKey` and use the case in place of the literal key or subscript. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `IMCoreRuntimeBarrierPolicyTests` | Inside `IMCoreRuntime`, every dispatch into Objective-C runs inside `guarding`, so a raise is an error rather than an abort inside Messages. | Wrap the call in `try guarding(selectorName) { … }`. | Helper/AGENTS.md, "Always go through `IMCoreRuntime`" |
| `IMCoreRuntimeBarrierPolicyTests` | A typed IMP is bound as `let imp = …`, the one spelling the dispatch scan recognizes. | Rename the binding to `imp`. | Helper/AGENTS.md, "Always go through `IMCoreRuntime`" |
| `IMCoreRuntimeBarrierPolicyTests` | Nothing outside `IMCoreRuntime` calls an IMP or performs a selector itself. | Go through `IMCoreRuntime`. | Helper/AGENTS.md, "Always go through `IMCoreRuntime`" |
| `IMCoreRuntimeBarrierPolicyTests` | A C symbol called through a `@convention(c)` cast runs inside `IMCoreRuntime.guarding`, because no door can reach it. | Call the symbol inside `IMCoreRuntime.guarding`. | Helper/AGENTS.md, "Always go through `IMCoreRuntime`" |
| `IMCoreRuntimeBarrierPolicyTests` | Every `async` function inside the Messages and FaceTime helpers runs on `@MainActor`, so Swift 6.1 does not hop onto the cooperative pool before calling IMCore or TelephonyUtilities. | Annotate the enclosing type or the function with `@MainActor`. | Helper/AGENTS.md, "Always go through `IMCoreRuntime`" |
| `IntegrationCatalogTests` | The app reads manifests through `IntegrationCatalog`, never `BuiltInManifests.all`, so a service the registry loads from elsewhere is found by every screen at once. | Look the manifest up through `IntegrationCatalog`. | Sources/BlueBubblesApp/AGENTS.md, "Manifests come from the catalog" |
| `IntegrationsListingTests` | What the Integrations screen lists, and what it asks before switching a service off. |  |  |
| `InterfaceRequestTypePolicyTests` | An interface operation takes typed values, never a raw `JSONValue` body, so the app can call it in-process without building v1 JSON. | Give the operation a request type with a static `parse` or an `init(v1:)` that the handler calls, or list the operation in `allowed` with the reason the document is the value. | Sources/BBInterfaces/AGENTS.md, "A send takes a request, never loose parameters" |
| `LaunchStartupOwnershipTests` | The server is started from the application delegate, never from a view. |  |  |
| `LegacyMigrationTests` | An Electron-era settings key is spelled only in the registry and the one-time migration: a legacy key read at runtime is a setting with two spellings. | Read the typed setting through `Settings.<name>` instead of the legacy key. | docs/agents/database.md, "Settings storage" |
| `ListenerStopPolicyTests` | A test never stops a listener or server from a task spawned in a `defer`, which lets the test end while the server is still listening. | Run the server through `TestHTTPServer.run` or `ReplayServer.run`, or stop it with do/catch and `await` on both paths. | docs/TESTING.md, "Tests that bind a port: one harness, port 0, an awaited stop" |
| `LiveRestoreTargetTests` | An import into a running server is seen by that server at once, and cannot be undone by it. |  |  |
| `LoadPathPolicyTests` | `HelperStartup` runs `onLaunch` only from its `didFinishLaunching` observer, after the client exists, so nothing a helper defers runs on the dyld constructor path. | Move the call inside the observer, and keep `HelperSocketClient(` ahead of it. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `LoadPathPolicyTests` | A helper's `start()` reaches nothing expensive before its `onLaunch:` argument: that code runs before the host's `main()`. | Move the call into the `onLaunch` closure. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `LoadPathPolicyTests` | The Messages helper registers its observation before `client.start()`, so the handshake reports the rung it reached. | Register `EventObservation.start` first, and pass `startsClient: false`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `LogRedactionPolicyTests` | A log metadata key that names an address, a handle or a chat wraps its value in `Redaction`. | Wrap the value in `Redaction.address`, `Redaction.chatGUID` or `Redaction.url`, or log a count or a kind instead. | AGENTS.md, "Never log a secret, and never log a person" |
| `LogRedactionPolicyTests` | Message content, a display name, a credential or a payload is never a log key: there is no redacted form of one worth writing down. | Remove the pair, or log a GUID, a count or a kind in its place. | AGENTS.md, "Never log a secret, and never log a person" |
| `LogRedactionPolicyTests` | A helper log line interpolates nothing that names an address, content, a person's name or a file path, because the helper has no `Redaction` and logs `.public`. | Log a count, a kind, or an error's domain and code instead of the value. | AGENTS.md, "Never log a secret, and never log a person" |
| `LogRedactionPolicyTests` | An error whose description is Messages' or a helper's own prose, which can quote an address, is logged through `Redaction`. | Wrap the description in `Redaction.identifiers(in:)`. | AGENTS.md, "Never log a secret, and never log a person" |
| `MCPLayeringPolicyTests` | Nothing under `Sources/BBMCP` writes SQL; a read tool is one interface call and a projection, and the module cannot import a reader or a database handle. | Ask the interface (`ChatInterface`, `MessageReader`, `ContactInterface`) from `InterfaceDataSource`, adding the read to the interface if it does not have one. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `MCPLayeringPolicyTests` | No module re-exports a module `mcp-reads-through-the-interfaces` refuses the MCP endpoint (`BBIMessage`, `BBPersistence`, `BBAppStore`, GRDB). | Import the module where it is used instead; a type the MCP tools need goes in `BBIMessageModel` or behind an interface. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `MCPTokenSecrecyPolicyTests` | A file that holds a new MCP access token, or the configuration built from it, names no logger, no `print` and no preference store. | Show the value (`CopyableValue`, `CopyableSnippet`) or hand it to the caller. Log the token's row id where a log line is needed, which is what the registry does. | docs/MCP.md, "Access tokens" |
| `MessageColumnTests` | The message SELECT asks for exactly the columns `IMessageRow` maps. |  |  |
| `MessagesRefusalPolicyTests` | BBPrivateAPI never constructs `rejectedByMessages`: a refusal by Messages comes only from the helper's reply, rebuilt in the contract, and every failure the server finds itself is one Messages never answered. | Throw the case that fits: `notConnected` for an absent helper, `connectionLost` for one that went away before it answered, `transportUnavailable` for a socket that cannot be stood up, `protocolMismatch` for a request or reply the protocol cannot carry, or this module's own `BBError` for a local condition such as `AttachmentStagingError`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `NamingConventionTests` | Every key v2 invents is snake_case; a camelCase key is allowed only where v1 already defines it, because an inherited entity field keeps v1's casing. | Rename the key to snake_case, or route it through the shared v1 serializer if it is an inherited entity field. | docs/NAMING.md, "Why v2 is snake_case" |
| `NamingConventionTests` | Every settings key and feature flag id is snake_case. | Rename the key or id to snake_case, with a migration for any stored value. | docs/NAMING.md, "The short version" |
| `NamingConventionTests` | Diagnostic context keys are snake_case: they reach clients through `?fields=extended`, so they are wire keys. | Rename the key to snake_case where the `Diagnostics(` value is built. | docs/NAMING.md, "The short version" |
| `OSVersionGateTests` | A macOS gate in the interfaces layer reads the version it was injected with, never the host's, so a test can hold it to more than the answer this Mac gives. | Take a `majorVersion` parameter and pass the interface's `osMajorVersion`; the one `operatingSystemVersion` read is the initializer default that injects it. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `OpenAPIDocumentTests` | Every group declared on `AdditiveRoutes`, in any `AdditiveRoutes+*.swift` file, is in `AdditiveRoutes.all`, the one list the router mounts and the document describes. | Add the group to `AdditiveRoutes.all` in `RouteMounting.swift`, with the `MountCondition` that decides whether it is mounted. | docs/agents/api.md, "`groups` vs `alwaysMounted` vs `AdditiveRoutes`" |
| `OperatorAttributionPolicyTests` | Every change the app makes to audited server state runs inside `asOperator`, or the audit log records it as nobody's. | Wrap the call in `asOperator { … }`, or make it through `model.settings`, whose every write opens one. | Sources/BlueBubblesApp/AGENTS.md, "A change the app makes to the server runs inside `asOperator`" |
| `OutboundHTTPPolicyTests` | An outbound request is an `HTTPRequest` sent through the `HTTPTransport` the composition root hands in; nothing outside BBHTTPClient opens a `URLSession`. | Take `any HTTPTransport` as a parameter and set the request's timeout, size cap and redirect policy on the `HTTPRequest`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `OwnedTaskPolicyTests` | A long-running task something owns is an `OwnedTask`, never a stored bare `Task`. | Hold an `OwnedTask` (BBCore/OwnedTask.swift) instead, or list the file in `bareTaskAllowed` with the reason it cannot. | AGENTS.md, "Never hand-roll a timeout" |
| `OwnedTaskPolicyTests` | A service's `stop()` awaits the `stop()` of each `OwnedTask` it holds, so a stop that returns has nothing of the service still running. | Replace the `cancel()` with `await task.stop()`. | AGENTS.md, "Never hand-roll a timeout" |
| `OwnedTaskPolicyTests` | An app model's `detach()` awaits the `stop()` of each `OwnedTask` it holds, so nothing it followed writes after it has cleared. | Make `detach` `async` and replace the `cancel()` with `await task.stop()`. | AGENTS.md, "Never hand-roll a timeout" |
| `PageModelPolicyTests` | A page that sequences server calls has a page model in `Models/`: a view's `private func … async` calls the app model at most once. | Move the sequence into an `@Observable` page model over the doors it needs, held as `@State` and built in `init`; a read that is the page's content is a `ScreenModel`. | Sources/BlueBubblesApp/AGENTS.md, "A page that sequences server calls has a page model in `Models/`" |
| `PageModelPolicyTests` | A view does not hand-write a busy flag: no `@State` `is…ing` set around an `await`. | Use an `ActionRunner` (`runner.isRunning`) for an action, or `ScreenModel.isReading` for a read. | Sources/BlueBubblesApp/AGENTS.md, "A one-off action's busy flag and outcome are an `ActionRunner`" |
| `PermissionGrantTests` | From a probe answering differently to a service running: the monitor, the gate and the read path. |  |  |
| `PermissionGuidanceTests` | What the Permissions page calls each state, and what it tells someone to do. |  |  |
| `PinnedIMCoreRangeTests` | A helper read excused below a release with `absence: .expectedBefore(macOS: N)` names a selector pinned in PinnedIMCoreNames as `.absentBefore(macOS: N)`, the same N. | Pin the selector with `.absentBefore(macOS: N)` in the list for its area, or correct N on whichever side the header dumps disagree with. | Helper/AGENTS.md, "A read whose failure is a default goes through an optional read, never `try?`" |
| `PrivateAPIPumpOrderTests` | The Private API event pump must be attached before the runtime is started. |  |  |
| `ProcessConstructionPolicyTests` | Shipping code runs a child process through `Subprocess.run` or `Subprocess.launch`, or supervises one through `DaemonProcess`; nothing else constructs a `Process`. | Call `Subprocess.run` with a timeout, or `Subprocess.launch` for something that is not waited on; a long-running supervised daemon goes through `DaemonProcess`. | AGENTS.md, "Never construct `Process`." |
| `ProxyManifestDispatchTests` | BBProxy names no connection method: each provider is handed its method's manifest identifier by the composition root. | Take an `identifier:` parameter and pass `host.manifest.id` from the method. | Sources/BBProxy/Tunnels.swift, the note above the factories in `Tunnels` |
| `ProxyStartRetryTests` | A connection method never spells an alert's dedupe key by hand: a literal falls outside `everyAlertPrefix`, and nothing withdraws its notice. | Use a `ProxyAttentionAlerts.Key`. | Sources/BlueBubblesServerCore/AGENTS.md, "Every key a connection method raises comes from `ProxyAttentionAlerts.Key`" |
| `QueryPlanTests` | A chat.db read seeks Apple's indexes and never reads a whole table that grows with the user's history, unless its catalog entry admits that walk with a reason. | Rewrite the statement so the plan SEARCHes an index Apple ships; if the walk is what the question means, or stops early by construction, add a Walk to the entry saying so. | Tests/BBIMessageTests/QueryPlanTests.swift, its header |
| `QueryPlanTests` | A catalog entry admits only the walks its plans still make. | Remove the Walk from the entry: the read seeks now, and should be held to it. | Tests/BBIMessageTests/QueryPlanTests.swift, its header |
| `QueryPlanTests` | Every package method on a ChatDatabaseReader has an entry in QueryPlanCatalog, and every entry names a method that exists. | Add a PlannedRead calling the method (one per argument shape that renders different SQL), or rename or remove the stale entry. | Tests/BBIMessageTests/QueryPlanTests.swift, its header |
| `RealSenderPolicyTests` | No test names the real `AppleScriptRunner`, which sends through Messages from the developer's own account. | Give the test a stub runner, such as `InterfaceFixtures.noSender`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `RealSenderPolicyTests` | No test builds the real `ShortcutsCommand`, because running the Shortcut sends. | Give the test a stub, such as `InterfaceFixtures.noShortcuts`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `RealSenderPolicyTests` | Shipping code builds what sends in one place, the composition root's shared services, so a test composition can replace it. | Move the construction into `ServerComposition+SharedServices.swift` and take the value from there. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ReferenceCitationPolicyTests` | A Swift comment or a document never names a file in another repository: no TypeScript or Dart file, no Objective-C file with a line number, and no path into the reference, the client or the helper. | State what that codebase does as a fact and name the fixture, test or method that holds it; drop the file and the line. | docs/WRITING.md, "State the wire as a fact" |
| `RequestBodyPolicyTests` | A handler never reads a request with `try?`, which turns a body it could not read into an absent one and runs the route with every argument defaulted. | Read the body with `try request.values()`, which keeps an absent body lenient and lets a malformed one fail. | Sources/BBHandlers/AGENTS.md, "Never `try?` a body read" |
| `RequestBodyPolicyTests` | A handler never shortens a list it could not read: a dropped element reads as "all of them" on more than one route. | Read the list with `values.strings`, which refuses a value that is not a list of strings, or exempt the route with the reference line that drops the same elements. | Sources/BBHandlers/AGENTS.md, "Leniency is not the same as accepting anything" |
| `RequestParameterParityTests` | Every v1 parameter the reference reads is named by the handler that serves the route: a parameter accepted and dropped answers a different question with a 200. | Apply the parameter or refuse it; a deliberate exception goes in `knowinglyInert` with the reason, and one read a layer down in `readOutsideTheHandler`. | AGENTS.md, "A request parameter the server accepts and ignores is worse than one it refuses" |
| `RequestParameterParityTests` | Every route the reference table names resolves to the file that registers its handler, or the scan would check nothing for that route and still report green. | Register the handler with `registry.register(.id)` or in a registration loop, or fix the route's key in `referenceParameters`. | AGENTS.md, "A request parameter the server accepts and ignores is worse than one it refuses" |
| `RequestValuePolicyTests` | A request boolean is read through `RequestValues`, never with `.boolValue` on the raw field, which reads a form's `"true"` as absent. | Use `values.bool(_:)`, or `values.truthy(_:)` where the reference coerces with `isTruthyBool`. | Sources/BBHandlers/AGENTS.md, "Reading a request" |
| `RequestValuePolicyTests` | A request integer is read through `RequestValues`, never with `.intValue` on the raw field, which answers nil for "25" and for 25.0. | Use `values.parsedInteger(_:)` or `JSONValue.parsedInteger` where the reference reads it with `parseInt`, or `values.int(_:)` where it does not. | Sources/BBHandlers/AGENTS.md, "Reading a request" |
| `RouteGatePolicyTests` | A route behind a switch declares it in the route table; no handler checks a switch itself. | Declare `requiring:` on the route in the route table and remove the `requireOn(` call. | Sources/BBHandlers/AGENTS.md, "A route behind a switch declares it in the route table, never in its handler" |
| `RowSubscriptPolicyTests` | A database another process writes is read through `MappedRow`, never a raw `Row` subscript, which traps on a mistyped cell. | Read the cell through `mapRows(in:)` or `Row.mapped(in:)`. | Sources/BBPersistence/AGENTS.md, "Read every cell through `MappedRow`" |
| `RowSubscriptPolicyTests` | A row of `app.db` read with raw SQL is read through `MappedRow`, never `row["x"]`: SQLite keeps a cell of any type in any column, and the typed subscript traps on one it cannot convert, which for a table restored at launch is a server that cannot start. | Map the rows with `mapRows(in: .appDatabase)` and skip a row whose required cell reads as nil, or read through a record's throwing decode. | Sources/BBPersistence/AppDatabase.swift, `RowSource.appDatabase` |
| `SQLPlaceholderPolicyTests` | A bound-parameter placeholder list is built by `SQLPlaceholders`, never by hand. | Use `SQLPlaceholders.list(_:)` or `SQLPlaceholders.rows(_:width:)` in place of the repetition or map. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ScannerMessagePolicyTests` | A source-scanning policy test reports its offenders through a `PolicyRule`, so the failure says what the rule is, how to fix an offender and where the rule is written. | Declare a `static let` `PolicyRule` near the top of the suite and hand the offenders to its `comment(_:)` in the `#expect`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ScannerRegexPolicyTests` | A test builds a regular expression from a string only through `SourceScanner.regex(_:)`, which sets simple word boundaries. | Replace the `Regex` initializer with `SourceScanner.regex(_:)`. | Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift, its header |
| `ScannerRegexPolicyTests` | A regex literal in a test never uses `\b`, whose default Unicode meaning does not break a word at a dot. | Write the pattern as a string and build it with `SourceScanner.regex(_:)`. | Tests/SourcePolicyTests/ScannerRegexPolicyTests.swift, its header |
| `SchemaProfileWireTests` | On every schema in the matrix, from the file to the JSON: a field whose column the schema lacks is ABSENT, never null, and one whose column it has carries the cell's value. |  |  |
| `ScreenLoadingStatePolicyTests` | A page whose content is a server read says so while it is reading, rather than showing its empty state over a read that has not finished. | Branch on `screen.state.isLoading` before the empty case and show `LoadingNotice`, or hand the screen to `ListPage`. | Sources/BlueBubblesApp/AGENTS.md, "An empty state is not shown while the read is still running" |
| `ScreenLoadingStatePolicyTests` | A page that reads from the server draws something in every state: its body's branching is closed by a `switch` or a final `else`. | Close the chain with an `else`, or switch over the screen state, so no state renders nothing and skips the `.task` that reads. | Sources/BlueBubblesApp/AGENTS.md, "The branching that decides which state to draw is CLOSED" |
| `ScreenLoadingStatePolicyTests` | A page whose whole content is a server list goes through `ListPage`, which decides every state in one `switch`, rather than drawing the whole-page stopped notice itself. | Hand the screen to `ListPage` and remove the page's own `ServerStoppedNotice`. | Sources/BlueBubblesApp/AGENTS.md, "A read that can fail shows that it failed" |
| `ScreenReloadPolicyTests` | A page that reads from the server reads again when the server starts: its read is keyed on the server phase, never a bare `.task`. | Use `.reloads(screen, following: model)` or `.task(id: model.phase.isRunning)`. | Sources/BlueBubblesApp/AGENTS.md, "A read is keyed on the server phase, never a bare `.task`" |
| `SelectorLookupPolicyTests` | The helper asks about selectors through `IMCoreRuntime`, which checks existence, arity and return type before anything is sent; nothing else looks one up. | Name the selector as a string and ask `IMCoreRuntime.responds(_:to:)`, `instancesRespond(_:to:)` or `requireResponding(_:among:)`. | Helper/AGENTS.md, "Never look a selector up yourself" |
| `SelectorLookupPolicyTests` | A selector version ladder goes through `IMCoreRuntime`, so a ladder that runs out is reported as unavailable on this macOS rather than as Messages refusing. | Use `IMCoreRuntime.requireResponding(_:among:)`, or `firstResponding` where running out is an answer, instead of a `where IMCoreRuntime.responds(` loop. | Helper/AGENTS.md, "Never look a selector up yourself" |
| `SendCorrelationTests` | A send answers with the GUID of the message it sent, never the chat's last sent message, which can be somebody else's send that landed first. | Read the GUID off the message object the send returned. | Helper/AGENTS.md, "Sending" |
| `SendCorrelationTests` | `lastSentMessageGUID` is the `before` half of `IMTapbacks.send` only; no other send path calls it. | Correlate the send through the message it returned instead. | Helper/AGENTS.md, "Sending" |
| `ServerMetricsTests` | The dashboard's numbers: what is counted, how a minute is rolled up, what is kept and for how long, and that the server actually feeds all of it. |  |  |
| `ServerRestartSchedulingTests` | A whole-server restart is serialized with the server's stop, and a request that joins a pending restart is honored rather than dropped. |  |  |
| `ServerStoppedNoticeTests` | A page does not write its own "server not running" state: `ServerStoppedNotice` is the one place the sentence lives, and the one place with the Start button. | Draw `ServerStoppedNotice` with a `placement:` and the `purpose:` as the tail of "Start the server to …". | Sources/BlueBubblesApp/AGENTS.md, "A page does not write its own "server not running" state" |
| `ServiceHealthReportingTests` | A service whose `health` awaits state that moves on its own tells the registry when it changes, or says in `exempt` why it need not. | Conform to `HealthChangeReporting` and call `serviceHealthDidChange(Self.id)` where the state moves. | Sources/BlueBubblesServerCore/AGENTS.md, "A service whose health moves on its own reports it" |
| `ServiceHealthReportingTests` | Every `exempt` entry names a service whose health still awaits state. | Remove the stale entry. | Sources/BlueBubblesServerCore/AGENTS.md, "A service whose health moves on its own reports it" |
| `ServiceHostPolicyTests` | A service is handed its manifest's `ScopedSettings`, never the store, so an undeclared read or write throws. | Take `ScopedSettingsProviding` in the service's `Host` and ask it for the scope. | AGENTS.md, "A service declares every setting it touches" |
| `ServiceHostPolicyTests` | A service is never handed the secret store: a secret cannot be declared, so the store would give it every secret the server keeps. | Take a capability vending the store for the items the service needs (`PushCredentialProviding` is the pattern), built by the composition root over the shared store. | AGENTS.md, "a secret is never declarable" |
| `ServiceHostPolicyTests` | A service asks for its own manifest's scope and nobody else's, or it is handed another service's permissions. | Ask `scopedSettings(for: Self.manifest)`. | AGENTS.md, "A service declares every setting it touches" |
| `ServiceHostPolicyTests` | A service's `Host` names only the capabilities the service uses: the typealias IS its dependency list. | Remove the capability from the `Host` typealias, or use it. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ServiceSettingsDeclarationTests` | Every core setting a service reads or writes is in its manifest's entitlements. | Add the setting to the `readSettings` or `writeSettings` entitlement in the service's manifest. | Sources/BBServiceKit/ScopedSettings.swift |
| `SettingKeyLiteralTests` | A setting's key is spelled once, in the registry; nothing else writes it as a literal. | Use `Settings.<name>.key` in place of the literal. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `SettingReaderPolicyTests` | Every `Setting` declared with a `presentation:` is read somewhere outside the registry, or its row saves a value that changes nothing. | Read the value where the behavior it names happens (`get`, `valueOrDefault`, `requireOn`, `secret`), or remove the setting and its row. | docs/agents/database.md, "Settings storage" |
| `SettingsWritePolicyTests` | A settings or secret write is never discarded with `try?`. | Propagate the error, catch it and say it, or use `trySet`, which logs the refusal. | AGENTS.md, "A `try?` says where the failure goes" |
| `SharedComponentPolicyTests` | A shape the app draws in more than one place is drawn by its one component or door, never by hand; each offender line names the component. | Replace the hand-drawn code with the component the offender line names. | Sources/BlueBubblesApp/AGENTS.md, "Shared views live in `Views/Components/`" |
| `SharedComponentPolicyTests` | A password is generated by `SecretField`'s `generator:`, the one field that can show what it generated. | Pass the generator to the `SecretField` instead of generating the value beside it. | Sources/BlueBubblesApp/AGENTS.md, "A secret is read when somebody asks for it, never when the screen appears" |
| `SharedComponentPolicyTests` | A section with nothing in it says so with `SectionEmptyText`, never a hand-drawn line. | Replace the line with `SectionEmptyText`. | Sources/BlueBubblesApp/AGENTS.md, "A section with nothing in it says so with `SectionEmptyText`" |
| `SharedComponentPolicyTests` | A card that opens with a literal title is `TitledCard`. | Replace the `ContentCard` and its headline `Text` with `TitledCard`. | Sources/BlueBubblesApp/AGENTS.md, "A card that opens with a headline is `TitledCard`" |
| `SharedComponentPolicyTests` | A state's color is a `StatusTone`'s, never a color of its own. | Map the state to a `StatusTone` and use its `tint`. | Sources/BlueBubblesApp/AGENTS.md, "A state's color is a `StatusTone`" |
| `SharedComponentPolicyTests` | Rows divided by a line are `DividedForEach`, never a hand-written divider loop. | Replace the loop with `DividedForEach`. | Sources/BlueBubblesApp/AGENTS.md, "Rows divided by a line are `DividedForEach`" |
| `SharedComponentPolicyTests` | A tick box over a set is `Binding(contains:in:)`, never a hand-written contains-insert-remove binding. | Replace the binding with `Binding(contains:in:)`. | Sources/BlueBubblesApp/AGENTS.md, "Rows divided by a line are `DividedForEach`" |
| `SharedComponentPolicyTests` | A failure said in one line is `ErrorLine`. | Replace the hand-drawn line with `ErrorLine`. | Sources/BlueBubblesApp/AGENTS.md, "A failure said in one line is `ErrorLine`" |
| `SharedUtilityPolicyTests` | The *name* job is done through its one door in BBCore, never by hand. | Use *door*, or list the file in the rule's `allowed` with the reason it cannot. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `SharedUtilityPolicyTests` | Epoch milliseconds are read through one door, never by dividing inside `Date(timeIntervalSince1970:)`. | Use `Date(epochMilliseconds:)`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ShutdownTargetTests` | A quit that arrives while the server is starting waits for the start and stops what came up. |  |  |
| `SocketAccessControlWiringTests` | The composition root hands the socket engine the SAME access controller the HTTP middleware uses. |  |  |
| `SocketEventNameTests` | The Socket.IO event names are a fixed contract: a shipped client matches on each spelling and cannot learn a new one. | Restore the name. If the change is a deliberate addition, add it to `golden` here, knowing it becomes a contract the moment a client reads it. | AGENTS.md, "Client compatibility outranks everything, including security fixes." |
| `SourcePathPolicyTests` | A test reaches a file in the tree through `Repository`, never by climbing out of its own `#filePath`. | Use `Repository.url(_:)` with a path from the repository root, `Repository.read(_:)` or `Repository.root`. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `SourceScannerTests` | The lexer every policy test reads through. |  |  |
| `SourceSizePolicyTests` | A Swift file under `Sources/` or `Helper/` is at most 1000 lines. | Split it along a seam it already has, as a pure move into a sibling file named for the part, and name the siblings in the base file's header; or add it to `SourceSizePolicyTests.allowed` with a one-sentence reason. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `SourceWalkPolicyTests` | A test outside the test-support targets reads the tree through `SourceScanner`, never a directory walk of its own. | Read through `SourceScanner.files(under:)` or `SourceScanner.file(_:)`, or list the file in `exempt` with the reason what it walks is not source. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `StagingOrderPolicyTests` | An attachment is staged before `throughMessages`, never inside it, or a failed copy on this server's disk reaches the client as Messages having refused. | Bind the `staging.stage(` call to a `let` before the `throughMessages` closure and pass the result in. | Sources/BBInterfaces/AGENTS.md, "Anything that reaches Messages goes through `throughMessages`" |
| `StartMinimizedWindowTests` | Minimizing as soon as the setting is known, without hiding what comes after. |  |  |
| `StockToolPolicyTests` | Shipping code runs only tools a stock macOS has: a tool that is missing, or is an `xcode-select` stub, does not run on a Mac with no developer tools. | Read the file or the header in-process instead of running the tool. | AGENTS.md, "Run only what a stock macOS has" |
| `SwiftLintConfigPolicyTests` | A SwiftLint exception at a site is `// swiftlint:disable:next <rule> - <reason>` (or `disable:this`), naming a rule `.swiftlint.yml` enables, with its reason after ` - `. | Write the reason after ` - `, name the rule exactly, or remove the disable and fix the line. A file-wide `disable` or an `enable` is never the answer: say it per line. | docs/TESTING.md, "Banned patterns" |
| `SwiftLintConfigPolicyTests` | An `excluded` path in `.swiftlint.yml` names a file or directory that still holds what its rule bans, with the reason in a `#` comment on the same line. | Add `# <reason>` to the entry, or remove an entry that no longer matches anything. | docs/TESTING.md, "Banned patterns" |
| `SwiftLintConfigPolicyTests` | Every banned-pattern rule is an error, and a custom rule's message says the rule, then `Fix:`, then `Rule:` naming where it is written. | Set `severity: error` and write the message as the rule, `Fix: …` and `Rule: …`. | docs/TESTING.md, "Banned patterns" |
| `SwiftLintConfigPolicyTests` | The banned-pattern lint runs in the build: `BBCore` carries the `BannedPatterns` plugin, which reads `.swiftlint.yml`. | Attach the plugin to `BBCore` in `Package.swift` again. | docs/TESTING.md, "Banned patterns" |
| `TestDataPolicyTests` | No committed email can reach a real mailbox: every address sits on a reserved domain, in code, fixtures, comments and documents alike. | Use `someone@example.com`, or add a documented exemption to this file if the domain names a SERVICE rather than a person. | docs/TESTING.md, "Test data: never real addresses" |
| `TestDataPolicyTests` | No committed phone number can reach a real handset: every number is in a reserved range. | Use `+12025550143` or another number in the NPA-555-0100 to 0199 block. | docs/TESTING.md, "Test data: never real addresses" |
| `TestSleepCeilingPolicyTests` | A test waits for a condition, a quiescence point or a test clock, never for a guessed interval; the fixed sleeps left under Tests/ may only become fewer. | Replace the sleep with `waitUntil`/`waitFor`, an awaitable point such as `ServiceRegistry.settled()`, or a `TestClock` the code under test sleeps on. | docs/TESTING.md, "Waiting for asynchronous work" |
| `ToolDiscoveryPolicyTests` | Tool resolution never spawns a process: it is synchronous and reached at every service start. | Probe in `ToolDiscovery`, and have `ToolManager` read back its recorded answer. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ToolDiscoveryPolicyTests` | Discovery takes its search path from its fixed prefix list, never from the environment, which would let a dotfile choose what binary runs. | Search `searchPrefixes` only; remove the `ProcessInfo` or `PATH` read. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ToolDiscoveryWiringTests` | The scan is reached from the composition root, and reached BEFORE anything that depends on its answer. |  |  |
| `ToolRecordPolicyTests` | A tool's record is saved through `ToolManager.commit` or `commitTolerating`, which decide what a failed save means, and nowhere else. | Route the change through `commit` (refuse on a failed save) or `commitTolerating` (keep it and raise an alert) instead of calling `store.save(` directly. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `ToolScriptTests` | Every script a person runs loads `.env` before any `cd`, or it reads no configuration from the file and, if it signs anything, falls back to ad-hoc silently. | Source Tools/dotenv.sh and call `bb_load_dotenv` before any `cd`, or add the script to `exempt` with the reason. | CONTRIBUTING.md, "`.env`" |
| `ToolScriptTests` | The injected helpers are built, and their slices checked, by `bb_build_injected` in Tools/helper-build.sh and nowhere else. | Source Tools/helper-build.sh and call `bb_build_injected`, or `bb_assert_slices` for a slice check, instead of `swift build`, `--arch arm64e` or `lipo` by hand. | AGENTS.md, "A helper is built for the slice of the app it is injected INTO" |
| `ToolScriptTests` | Every bundle is signed inside-out by `bb_sign_app` in Tools/app-signing.sh, and nothing signs with `--deep`. | Source Tools/app-signing.sh and call `bb_sign_app` with the purpose, instead of `codesign` by hand. | CONTRIBUTING.md, "Signing order" |
| `ToolScriptTests` | Every bundle script embeds the Swift back-deployment libraries and checks that every `@rpath` dependency resolves inside the bundle, before it signs anything. | Source Tools/swift-runtime.sh and call `bb_bundle_swift_runtime "$APP"` once the binaries and Sparkle are in place and before `bb_sign_app`. | Tools/swift-runtime.sh |
| `ToolScriptTests` | The bundle's layout is assembled by `bb_assemble_bundle` in Tools/app-bundle.sh and nowhere else, so the dev bundle and the release cannot drift apart. | Source Tools/app-bundle.sh and call `bb_assemble_bundle`; put a new part of the layout in that function rather than in one script. | Tools/app-bundle.sh |
| `ToolScriptTests` | The pre-commit hook runs only the checks that read the staged change cheaply: no build, no `swift test`, no `swift run`, and no `.env`. | Leave a slow check to the gate, or run it through a binary the last build left, as the hook runs bb-docs. | docs/agents/workflow.md, "The pre-commit hook" |
| `ToolStoreIsolationPolicyTests` | A test never builds a `ToolManager` or `ToolStore` on its default location, which is the real managed-tools directory it would read and write. | Pass a `ToolStore` built on a temporary root. | docs/TESTING.md, "Source-scanning policy tests read through one scanner" |
| `UnarchivePolicyTests` | A message archive is never read by something that instantiates the classes it names: no NSUnarchiver, and a keyed archive only with secure coding on, where the class list binds. | Read a typedstream with `TypedStreamReader`; for a keyed archive follow `AppMessagePayload.root(of:)` (secure coding on, an allowlist, a placeholder delegate), or record the file in `knowinglyInsecure` with the reason. | Tests/SourcePolicyTests/UnarchivePolicyTests.swift, its header |
| `UploadPathConfinementTests` | A file path a client named is confined to the upload store before anything reads it: it may only be a file this server handed the client. | Pass the value through `UploadStore.sendable(_:presentedAs:)`, or `UploadStore.confined` where there is no name to give it, within a dozen lines of reading it. | Sources/BBMedia/UploadStore.swift |
| `V2ParameterParityTests` | Every v2 input the API document promises is named by the handler that serves the route: either the handler stopped reading it, or the document offers something never built. | Read the input in the handler, or remove it from docs/api/openapi.json; decide rather than silence. | AGENTS.md, "A request parameter the server accepts and ignores is worse than one it refuses" |
| `V2ParameterParityTests` | Every documented v2 route resolves to the file that registers its handler, or the scan checks nothing for it. | Register the handler with `registry.register(.id)`, or fix the route's path in the document. | AGENTS.md, "A request parameter the server accepts and ignores is worse than one it refuses" |
| `ViewPlumbingPolicyTests` | A presentation over an optional goes through `Binding.isPresent`, never a hand-built `get: { x != nil }` binding. | Use `.isPresent($optional)` or `.isPresent({ … }, dismiss: { … })`. | Sources/BlueBubblesApp/AGENTS.md, "A dialog presented over an optional is `.isPresent($optional)`" |
| `ViewPlumbingPolicyTests` | A view reaches settings through `model.settings`, never the raw `SettingsStore`. | Replace the store read or write with the `model.settings` call. | Sources/BlueBubblesApp/AGENTS.md, "Settings have one door, `model.settings`" |
| `ViewPlumbingPolicyTests` | A view never subscribes to a stream of changes itself: the model follows the store. | Follow on the model and key a `.task(id:)` on `model.settings.version(of:)`. | Sources/BlueBubblesApp/AGENTS.md, "Live state is followed, never polled" |
| `ViewPlumbingPolicyTests` | An object a view owns is built once, on its first read: never `State(initialValue:)` or `State(wrappedValue:)`, which build a new one on every pass of the parent and keep the first. | Declare it `@BuiltOnce` and assign `_x = BuiltOnce(wrappedValue: model.pages.x())`; a page model is built by `PageModels`. | Sources/BlueBubblesApp/AGENTS.md, "A page that sequences server calls has a page model in `Models/`" |
| `ViewPlumbingPolicyTests` | A view is handed what it reads explicitly; the app model is never put in, or read from, the SwiftUI environment beside being passed. | Pass the model, or the narrower value the view reads, as a parameter. | Sources/BlueBubblesApp/AGENTS.md, "Views take what they read" |
| `ViewPlumbingPolicyTests` | Nothing commits or writes a setting in `.onDisappear`, where a refusal cannot be shown. | Keep the edit with `model.settings.keepDraft` and commit where the failure can be shown. | Sources/BlueBubblesApp/AGENTS.md, "Nothing writes a setting on the way out" |
| `WhereToAddPolicyTests` | Each path in a "Where do I add…?" table, the root AGENTS.md's or a nested one's, exists, and each symbol a row places in a file or directory is spelled there. | Update the row to the path where the thing lives now. If a symbol moved to a sibling file, name that file, or the family as `Name+<Part>.swift`. | AGENTS.md, "Where do I add…?" |
| `WorkflowPolicyTests` | The Swift workflows pin every action to a commit SHA from the allowlist, declare a read-only top-level `permissions:`, run on pull requests and releases only, persist no checkout credential, keep secrets in the release workflow and pass event text through `env:`. | Run `python3 Tools/ci/workflow-policy.py` and apply the fix each line names. | docs/agents/workflow.md, "The workflow policy" |

<!-- END GENERATED: policy-scanners -->

Every one reads through `SourceScanner` in `Tests/BBTestCore`, which makes the three
decisions such a test depends on, once:

- **What a comment is** comes from a lexer, not a `//` prefix. A trailing `// …` and a `/* … */`
  block are comments; `//` inside a string literal, raw or multi-line, is code. `SourceLine.code`
  is a line with its comments removed and its strings kept, because several rules are about
  string literals; `SourceLine.comment` is the comment text, for `DocumentationStyleTests`, which
  reads whole-line comments only.
- **What is read** is every file under the named roots, skipping hidden directories (`.build`,
  `.git`), `node_modules` and `.claude/worktrees`, so an agent's copy of the tree is never
  scanned a second time.
- **A scan that finds too little throws.** Each call has a floor, at least one file, because a
  policy test that reads an empty tree passes, and a moved directory is how a tree goes empty.

Offenders are reported as `path:line: text`, with the path relative to the repository root, so
an editor can jump to each. Every scanner reports through a `PolicyRule`: the failure opens with
the rule, then `Fix:` and `Rule:` naming the document and heading where it is written, then the
offenders. A `home` names a heading or bold lead-in that exists in that file. Three tests keep their own comment rule on purpose and say so in place:
`TestDataPolicyTests` reads whole files, comments included, because an address is forbidden in a
comment too; `AmericanSpellingPolicyTests` reads whole files for the same reason, since most of
what it governs is prose; and `ToolScriptTests` strips `#` lines, because it reads shell.

`CommentReferencePolicyTests` turns the same scanner on the comments and documents themselves.
Every inline code span in a whole-line Swift comment, and in the prose of every governed
document, that is shaped like a symbol has to resolve: a bare name is spelled in code or names a
file or directory; a dotted path names a type spelled in code, and a member of a type this
repository declares is spelled too; a call names a function; a name with a source extension is a
file in the tree. A name ending in `Tests` is reported in its own words, because "enforced by
`XTests`" is the claim that keeps every other rule in `AGENTS.md` honest, and the scan's first
run found stale pointers across dozens of files, among them tests named as enforcing a rule
under a name no test had. What it deliberately does not check, and why, is in its header:
acronyms, vendor-prefixed framework names, members of Apple's types, non-source file kinds, and
the `external` list of names from other codebases, each with whose it is. The consequence for a
writer is rule 7 of `docs/WRITING.md`: a former or foreign name goes in plain prose.

`SourceWalkPolicyTests` holds the line: a test outside the test-support targets that calls
`.enumerator(`, `contentsOfDirectory(` or `subpathsOfDirectory(` fails the build, unless what it
walks is not source (a temporary directory, the recorded fixture corpus) and its exemption says so.
`SourcePathPolicyTests` does the same for paths: a statement outside the test-support targets that starts
from `#filePath` (or a value bound from it) and calls `deletingLastPathComponent` fails the build,
because a ladder of hops is right only until the file or the package moves. `Repository` is the
one place that climbs, and it checks where it landed.

---

## Banned patterns

A shape no line under `Sources/` or `Helper/` may take is a SwiftLint rule in `.swiftlint.yml`,
and it fails `swift build`, so it shows in the editor and on the first build rather than after a
full `swift test`. Two kinds, each an error:

- **SwiftLint's own rules, which read the syntax tree rather than the text** (`force_try`,
  `force_cast`, `deployment_target`). Their messages are SwiftLint's; the rule, the fix and the
  heading each one is written under are comments above it in the configuration.
- **A regular expression each** (`custom_rules`), reading code with comments and string
  contents removed unless the rule is about a literal. Each message is the rule, then `Fix:`,
  then `Rule:` naming where it is written, the frame a `PolicyRule` gives.

Every rule, generated from `.swiftlint.yml` by `swift run bb-docs emit`: the paths it reads,
its message split into what it bans, the fix and where it is written, and the paths its
`excluded` list exempts (each with its reason in the configuration):

<!-- BEGIN GENERATED: banned-patterns (swift run bb-docs emit) -->

| Rule | Reads | Bans | Fix | Written in | Exempt |
|---|---|---|---|---|---|
| `force_try` | `Sources`, `Helper` | No `try!`: a thrown error is a crash of the server or, in the helper, of Messages. | Use `try` and let the caller handle it, or `do`/`catch` and say what failed. |  |  |
| `force_cast` | `Sources`, `Helper` | No `as!`: a cast that fails is a crash. | Use `as?` with a `guard` that throws or answers the failure. |  |  |
| `deployment_target` | `Sources`, `Helper` | The floor is macOS 14, so nothing guards a release at or below it. | Delete the guard; write a newer one as `if #available(macOS N, *)`. | AGENTS.md, "The deployment floor is macOS 14 (Sonoma)". |  |
| `no_fatal_error` (fatalError) | `Sources`, `Helper` | No `fatalError(`: the server and the helper report a fault, they do not stop. | Throw a `BBError`, or use `preconditionFailure` for a programming error and say why it is unreachable where you disable `no_precondition_failure`. | docs/TESTING.md, "Banned patterns". |  |
| `foundation_lock` (Foundation lock) | `Sources`, `Helper` | Shared mutable state is a `Locked` (an `OSAllocatedUnfairLock` in the helper), never `NSLock`, `NSRecursiveLock` or a raw `os_unfair_lock` beside a `var`. | Hold the state in `Locked<State>` and reach it inside `withLock`. | docs/agents/performance.md, "Locks". |  |
| `unsafe_isolation` (Unsafe isolation) | `Sources`, `Helper` | No `nonisolated(unsafe)`: it is a lock that has not been written yet. | Hold the value in `Locked<State>`, or an `OSAllocatedUnfairLock` in the helper. | docs/agents/performance.md, "Locks". |  |
| `unified_logging` (Unified logging) | `Sources`, `Helper` | No `NSLog` or `os_log`: the server logs through swift-log, so redaction and levels apply, and the helper logs through `HelperLog`. | Log through the type's `Logger`, or `HelperLog` in the helper. | AGENTS.md, "Never log a secret, and never log a person". |  |
| `helper_logging` (Helper logging) | `Helper/` | The injected helper logs through `HelperLog` and nothing else, so every line is held to the helper's redaction rule. | Log through `BlueBubblesHelper.log` or `BlueBubblesFaceTimeHelper.log`. | Helper/AGENTS.md, "Startup and logging". | `Helper/HelperShared/HelperLog.swift` |
| `no_print` (print) | `Sources`, `Helper` | No `print(` outside the command-line executables: a library's output goes through its logger, where the redaction rule and the level apply. | Log through the type's `Logger`. | AGENTS.md, "Never log a secret, and never log a person". | `Sources/BlueBubblesServer/`, `Sources/OpenAPITool/`, `Sources/ParityTool/`, `Sources/AppcastTool/` |
| `no_any_view` (AnyView) | `Sources/BlueBubblesApp(Core)?/` | No `AnyView`: a slot takes a generic parameter with a `@ViewBuilder` initializer. | Give the view a generic parameter and an `EmptyView` default, as `SettingsSection(_:subtitle:content:trailing:)` does. | Sources/BlueBubblesApp/AGENTS.md, "Views". |  |
| `view_timer` (View timer) | `Sources/BlueBubblesApp/Views/` | A view never polls: no `Timer` and no periodic `TimelineView`. | Follow the server's stream through a child model, and add the stream on the server if it does not exist. | Sources/BlueBubblesApp/AGENTS.md, "Live state is followed, never polled". |  |
| `web_view` (Web view) | `Sources`, `Helper` | The API reference window is the only page in the app that embeds a web view. | Render the content natively, or go through the reference window's relay shape. | Sources/BlueBubblesApp/AGENTS.md, "The reference window is the only page in this app that can ask for a request". | `Sources/BlueBubblesApp/Views/APIDocsView.swift` |
| `helper_dispatch_default` (Helper dispatch default) | `Helper/BlueBubblesHelper/HelperDispatch`, `Helper/BlueBubblesFaceTimeHelper/FaceTimeDispatch.swift`, `Helper/BBPrivateAPIContract/HelperAction.swift` | The helper dispatch switches and the action budgets have no `default:`, so a command added to the contract does not compile until each end handles it. | Handle the case by name. | Helper/AGENTS.md, "Order of work". |  |
| `swizzling` (Swizzling) | `Sources`, `Helper` | The helper swizzles nothing: it observes IMCore through notifications and delegates, so a moved selector costs one event rather than Messages. | Observe the event through the observation ladder instead. | docs/agents/private-api.md, "Inbound events: the observation ladder". |  |
| `completion_block` (Completion block) | `Helper/` | A completion block handed to IMCore or TelephonyUtilities is declared in one place: a block declaring more parameters than the callee passes reads a stray register as an object and kills the host app. | Call `CompletionBridge.start` or `CompletionBridge.call` with the `CompletionShape` the callee passes, `.none` when nothing it passes is read. | Helper/AGENTS.md, "Bridging a completion block". | `Helper/HelperShared/CompletionBridge.swift` |
| `helper_bit_cast` (Bit cast) | `Helper/` | `unsafeBitCast` in the helper is a completion block's cast, and that is `CompletionBridge`'s alone: a cast written beside a hand-declared block is how a block of the wrong arity reaches Messages. | Call `CompletionBridge.start` or `CompletionBridge.call` with the `CompletionShape` the callee passes. | Helper/AGENTS.md, "Bridging a completion block". | `Helper/HelperShared/CompletionBridge.swift` |
| `peer_pid` (Peer pid) | `Sources`, `Helper` | Peer identity comes from `LOCAL_PEERTOKEN`, never `LOCAL_PEERPID`, whose pid can be recycled between the read and the check. | Read the audit token with `LOCAL_PEERTOKEN`. | Helper/AGENTS.md, "The sandbox decides where the socket goes". |  |
| `network_transport` (Network transport) | `Helper/`, `Sources/BBPrivateAPI/` | The helper transport is one Unix-domain socket inside the app's container; a network socket cannot identify its peer. | Use the existing socket transport. | Helper/AGENTS.md, "Transport". |  |
| `blocking_main_thread_hop` (Blocking main-thread hop) | `Sources`, `Helper` | `performSelector(onMainThread:…waitUntilDone: true)` parks a cooperative-pool thread for the length of the call. | Post with `waitUntilDone: false` and bridge the answer with a continuation. | docs/agents/performance.md, "Async boundaries that have already bitten". |  |
| `operating_system_version_check` (Version check) | `Sources`, `Helper` | A version is asked with `#available`, never `isOperatingSystemAtLeast`, and nothing guards a release below the macOS 14 floor. | Write `if #available(macOS N, *)`, or delete a guard at or below macOS 14. | AGENTS.md, "The deployment floor is macOS 14 (Sonoma)". |  |
| `chat_guid_parsing` (Chat GUID parsing) | `Sources`, `Helper` | A chat GUID is parsed by `ChatGUID` alone: never by its prefix, never split on `;`, because macOS 26 rewrote every prefix to `any`. | Use `ChatGUID(_:)`, `ChatGUID.sameChat(_:_:)` or `chat.service_name`. | AGENTS.md, "Chat GUIDs are not stable and not comparable.". | `Sources/BBCore/ChatGUID.swift` |
| `hand_paired_sql_arguments` (Hand-paired SQL arguments) | `Sources/BBIMessage/`, `Sources/BBAudit/AuditRepository.swift` | A statement with more than one bound value is a GRDB `SQL` literal, each value interpolated where its placeholder is: never text with an argument list assembled beside it, where a value out of order binds to another condition and returns plausible wrong rows. | Write the value into an `SQL` literal by interpolation, `SQL.list(_:)` for an `IN` list, and fetch it with `SQLRequest(literal:)` or `db.execute(literal:)`. | docs/agents/database.md, "A statement and its values are one `SQL` value". |  |
| `user_defaults` (UserDefaults) | `Sources`, `Helper` | State lives in `app.db` through the settings store, never in `UserDefaults`, which the CLI and a `--config` run cannot see. | Declare a setting (the `add-a-setting` skill) and read it through its door. | AGENTS.md, "Where do I add…?". |  |
| `detached_task` (Detached task) | `Sources`, `Helper` | No `Task.detached`: it drops the priority, the task-local audit context and any owner that could cancel it. | Use an `OwnedTask` (or `onOwnThread` for blocking work). | docs/agents/performance.md, "Timeouts, waits, retries and long-running tasks each have one door". |  |
| `dispatch_semaphore` (Semaphore) | `Sources`, `Helper` | No `DispatchSemaphore`: a wait on one parks a thread the cooperative pool needs. | Use `awaitContinuation` or `OnceContinuation`. | docs/agents/performance.md, "Timeouts, waits, retries and long-running tasks each have one door". |  |
| `no_precondition_failure` (preconditionFailure) | `Sources`, `Helper` | A `preconditionFailure` is a programming error the build cannot reach; anything data or a person can cause throws. | Throw a `BBError`, or disable this rule at the site with the reason the failure is unreachable. | docs/TESTING.md, "Banned patterns". |  |
| `thread_sleep` (Thread sleep) | `Sources`, `Helper` | No `Thread.sleep` or `usleep`: either blocks a thread the cooperative pool needs. | Use `Task.sleep` through `poll` or `retrying` with a `RetrySchedule`. | docs/agents/performance.md, "Timeouts, waits, retries and long-running tasks each have one door". |  |
| `offset_identity` (Offset identity) | `Sources/BlueBubblesApp(Core)?/` | Rows are identified by the model's id, never by offset. | Identify the row by a stable id, or by the element when it is `Hashable`. | Sources/BlueBubblesApp/AGENTS.md, "Views". |  |
| `audit_record_in_view` (Audit record in a view) | `Sources/BlueBubblesApp/Views/` | A view does not build an audit record: the record is made where the fact is known, behind a door that names the action. | Call a verb on the facade (`model.security.recordExport`) that builds the record. | AGENTS.md, "Where do I add…?". |  |
| `capability_vending_repository` (Capability vending a repository) | `Sources/BBInterfaces/Capabilities.swift`, `Sources/BBHandlers/HandlerCapabilities.swift`, `Sources/BlueBubblesServerCore/Composition/Services/ServiceCapabilities.swift` | A capability vends an interface, never a repository: a holder of the repository reads rows and decides for itself what the interface built for it decides. | Put the operation on an interface and vend that. | Sources/BBInterfaces/AGENTS.md, "Capabilities live here (unless only a handler composes them)". |  |
| `named_health_reason_spelled_out` (Named health reason spelled out) | `Sources`, `Helper` | A reason `ServiceHealth.Reason` names is written as its case: a string literal is `.custom`, so one spelled like a routine reason is not routine, and a screen repeats registry bookkeeping at a person. | Write the case (`.notStarted`, `.notConnected`, `.disabledByConfiguration`, `.switchedOff`, `.dependencySwitchedOff`). | docs/agents/architecture.md, "Health is read on demand and published on report". |  |
| `public_declaration` (Public declaration) | `Sources`, `Helper` | A declaration another target in this package uses is `package`; `public` is only what a separate package links (`Tools/send-probe`) and a helper's C entry point. | Write `package`. If a package outside this one really links it, make it `public` in a file that holds that surface, and add that file to this rule's `excluded` list with what links it. | docs/agents/architecture.md, "`package` shares a declaration; `public` is what leaves the package". | `Sources/BBAppleScript/AppleScriptMessageSender.swift`, `Sources/BBAppleScript/AppleScriptRunner.swift`, `Sources/BBAppleScript/AddressFormatter.swift`, `Sources/BBAppleScript/MessagesScripts.swift`, `Sources/BBCore/ChatGUID.swift`, `Helper/BlueBubblesHelper/HelperMain.swift`, `Helper/BlueBubblesFaceTimeHelper/FaceTimeHelperMain.swift` |

<!-- END GENERATED: banned-patterns -->

**An exception says why, in one of two places.** A file or directory exempt for one reason is an
`excluded` path on the rule, with the reason in a `#` comment on its line. One site is
`// swiftlint:disable:next <rule> - <reason>` on the line above it; SwiftLint reads the text
after ` - ` as a comment, so the reason does not have to be a rule name. Nothing wider: no
file-wide `disable`, no `enable`. SwiftLint's own `superfluous_disable_command`, an error
here, fails a disable that suppresses nothing, and `SwiftLintConfigPolicyTests` fails the rest:
a disable with no reason or naming no enabled rule, an excluded path with no reason or that
excuses nothing.

**How it runs.** `Plugins/BannedPatterns` is a build-tool plugin attached to `BBCore` alone,
which every server and app product builds, and it lints the whole of what `.swiftlint.yml`
includes in one SwiftLint process before each build, with SwiftLint's cache in the plugin's
work directory. The binary is SwiftLint's prebuilt release (`SwiftLintBinary` from the
SwiftLintPlugins package, an artifact bundle with a checksum), so nothing is compiled for it
and no product links it. The injected helpers do not link `BBCore`, so their arm64e build does
not run the lint; their sources are linted by every build that does. `only_rules` keeps
SwiftLint to these rules: style is `swift format`'s.

SwiftLint's own plugin lints only the target it is attached to, so covering the tree with it
means one SwiftLint process per target on every build, where the one plugin on `BBCore` runs
one process for the whole tree and leaves the products byte-for-byte the same. That is why
this repository has its own.

To lint without building, or to see every violation at once:

```bash
swift build --target BBCore    # runs the plugin and nothing else worth waiting for
"$(find .build/artifacts -path '*macos/swiftlint' | head -1)" lint --quiet
```

## Counted patterns

`CodePatternPolicyTests` is one table of counted shapes over `Sources/` and `Helper/`, the rules
SwiftLint cannot hold because they say "at most N" rather than "none". It is read in ONE pass:
a file is skipped for a row unless the row's needle appears in it (a byte search), and only a
line holding the needle meets the row's regular expression. Each row names its scope, its
allowlist (every entry with its reason, and an entry that matches nothing fails), and its
ceiling.

A ceiling fails only when the count rises above it. A site removed passes; lower the ceiling
to the count when you are in the file anyway. The rows, generated from
`CodePatternPolicyTests` by `swift run bb-docs emit`:

<!-- BEGIN GENERATED: counted-patterns (swift run bb-docs emit) -->

| Row | Reads | Ceiling | Rule | Fix | Allowed |
|---|---|---|---|---|---|
| unexplained try? | `Sources/`, `Helper/` | 141 | A `try?` says where the failure goes, in a comment on its line or the three above it; the unexplained ones may only become fewer. | Propagate the error, or say in a comment where the failure is reported or why the value is only a glance. When the count falls, lower the ceiling. |  |
| unowned task outside the app | `Sources/`, `Helper/` | 40 | Work that outlives its caller belongs to an owner that can cancel it; the bare `Task {` outside the app may only become fewer. | Use an `OwnedTask`, `SingleFlightTask` or `DrainLane`, or await the work. When the count falls, lower the ceiling. | `Sources/BlueBubblesApp/`: a view's button and a model's hop to the main actor |
| unchecked Sendable | `Sources/`, `Helper/` | 8 | `@unchecked Sendable` turns the compiler's check off; the count may only fall. | Hold the mutable state in `Locked` (an `OSAllocatedUnfairLock` in the helper) and drop the annotation. When the count falls, lower the ceiling. |  |
| dispatch queue | `Sources/`, `Helper/` | 13 | A `DispatchQueue` is a second concurrency model beside the cooperative pool; the count may only fall. | Use an actor, `onOwnThread` for blocking work, or `Locked` for shared state. When the count falls, lower the ceiling. |  |
| shared singleton | `Sources/`, `Helper/` | 5 | A `static let shared` is a dependency nothing injects; the count may only fall. | Build the value in the composition root and hand it to what uses it. When the count falls, lower the ceiling. |  |
| lock outside Locked | `Sources/` | 18 | Shared state on the server is a `Locked`, whose state is reachable only inside `withLock`; a direct `OSAllocatedUnfairLock` may only become rarer. | Use `Locked<State>`. When the count falls, lower the ceiling. | `Sources/BBCore/Locked.swift`: the one wrapper |
| sleep outside the doors | `Sources/`, `Helper/` | 30 | A wait goes through a BBCore door (`withTimeout`, `poll`, `retrying`, a `DrainLane` debounce); a bare sleep outside them may only become rarer. | Use the door for the shape: a deadline, a retry schedule or a debounce. When the count falls, lower the ceiling. | `Helper/HelperShared/ResumeOnce.swift`: the helper's deadline, which cannot link BBCore; `Sources/BBCore/`: the doors themselves: `withTimeout`, `poll`, `OwnedTask` and the rest |
| hand-rolled loop | `Sources/`, `Helper/` | 11 | A loop that runs until canceled is `poll` or `retrying` with a `RetrySchedule`; the hand-written `while !Task.isCancelled` loops may only become fewer. | Use `poll` or `retrying` (`BBCore/Polling.swift`). When the count falls, lower the ceiling. | `Sources/BBCore/OwnedTask.swift`: the door's own loop |
| task group racing a sleep | `Sources/`, `Helper/` | 1 | A deadline is `withTimeout`; a task group racing a sleep may only become rarer. | Use `withTimeout(_:operation:)`. When the count falls, lower the ceiling. | `Sources/BBCore/Timeout.swift`: `withTimeout`, the door |
| raw continuation | `Sources/`, `Helper/` | 4 | A wait with a deadline, or one whose resumer may fire twice or never, is `awaitContinuation`; a raw continuation is only for a callback that resumes exactly once, and those may only become fewer. | Use `awaitContinuation(timeout:timeoutError:register:abandon:)`. When the count falls, lower the ceiling. | `Helper/HelperShared/ResumeOnce.swift`: the helper's latch, which cannot link BBCore; `Sources/BBCore/`: `awaitContinuation`, `OnceContinuation` and the primitives under them |
| display string as identity | `Sources/`, `Helper/` | 22 | A case is identity and its title is a computed property; the enums whose raw value is the words a person reads may only become fewer. | Give the enum a `title` property and let the raw value go (or make it the wire value it is, and allowlist the file with the contract). When the count falls, lower the ceiling. | `Helper/BBPrivateAPIContract/WireKey.swift`: keys IMCore writes, spelled as it does; `Sources/BBCore/ChatGUID.swift`: the services Messages names, as it names them; `Sources/BBHTTPAPI/ResponseEnvelope.swift`: the v1 envelope's `message` and `error.type`, which clients branch on; `Sources/BBHTTPAPI/RouteModel.swift`: HTTP methods, which are the wire; `Sources/BBParity/Corpus.swift`: HTTP methods in a recorded fixture; `Sources/BBSystem/FindMy.swift`: the FindMy cache's file names on disk |
| chat GUID equality | `Sources/`, `Helper/` | 3 | Chat GUIDs are never compared with `==`; the comparisons left may only become fewer. | Use `ChatGUID.sameChat(_:_:)`. When the count falls, lower the ceiling. |  |
| debug-only code | `Sources/`, `Helper/` | 6 | A `#if DEBUG` is behavior a release build never runs and CI never tests; the count may only fall. | Gate the behavior on a setting or a route requirement instead. When the count falls, lower the ceiling. |  |
| swallowed IMCore failure | `Helper/` | 25 | A `try?` on an `IMCoreRuntime` call folds "this macOS lacks the selector" into the same nil as "the property is nil"; the ones left are effects and refusals reported elsewhere, and may only become fewer. | Read through `IMCoreRuntime.readObject` / `readString` / `readBool` and the rest, which record a missing selector; pass `absence: .expected` or `.expectedBefore(macOS:)` where absence is the answer. When the count falls, lower the ceiling. |  |

<!-- END GENERATED: counted-patterns -->

A ban that fits one line is a SwiftLint rule; a ceiling that fits one line is a row here, not a
new suite: it costs one needle search per file rather than another walk.

## Function complexity

`FunctionComplexityPolicyTests` measures every `func`, `init` and `subscript` body under
`Sources/` and `Helper/`, and holds each measure to a limit:

| Measure | Limit | What it counts |
|---|---|---|
| lines | 60 | lines of the body that hold code; comments and blank lines are left out |
| decisions | 15 | one, plus each `if`, `guard`, `for`, `while`, `catch`, `&&` and `\|\|` |
| nesting | 5 | the deepest brace inside the body, closures included |
| parameters | 6 | parameters a function takes; an `init` is not counted |
| flags | 0 | parameters that are a `Bool` with a default; an `init` is not counted |

A change that is patched in rather than designed in usually lands as one more branch in a
function that already works, or as one more `Bool` with a default so the existing callers keep
compiling. No line of it breaks a line rule; what changes is the function. A flag is a second
function, or an enum naming each behavior so every caller says which one it wants. A function
at a limit is split along the seams it already has.

A switch `case` is not a decision. A flat switch reads easily, and adding a case is how a
dispatcher is meant to grow; a long one is still caught by its lines and its nesting.

A function over a limit today is recorded in `Tools/complexity/baseline.json`, and the record
is a ceiling for that function alone: it fails when the function grows past it. A function
that shrinks, drops under the limit or is deleted passes with its record unchanged;
`BB_LOWER_COMPLEXITY_BASELINE=1` lowers the records when you want the slack back. A count of
offenders would let a long function get longer with nothing failing, and the longest function
is where the next patch goes.

Every record also says what kind of exception it is, because code that is long by nature and
code waiting to be split look the same in the file and call for opposite things:

```json
"Helper/BlueBubblesHelper/HelperDispatch.swift": {
  "HelperDispatch.route(for:on:)": {
    "kind": "whole",
    "measures": { "lines": 194 },
    "reason": "the helper's action table: one case per action, read top to bottom"
  }
}
```

| `kind` | Means | Its `reason` says | Used for |
|---|---|---|---|
| `whole` | Long by nature, and stays so | why splitting would scatter it | dispatch tables and state machines; declarative data such as the OpenAPI builders; route registration lists; byte-level parsers and decoders; numeric kernels; anything a rule forbids editing, such as a released migration step |
| `debt` | Should be split | where the seam is | a linear procedure doing several jobs in sequence; a parameter list that is really two or three values traveling together; a function that has grown flags |

The `reason` is one sentence about that function, written by a person who read it and its file's
header. A record with no `kind`, a `kind` other than these two, or an empty `reason` fails. A
function that grows past its record is told which kind it is: debt is split, and a `whole`
record is raised only by hand, with why it should grow.

```bash
BB_LOWER_COMPLEXITY_BASELINE=1 swift test --filter FunctionComplexityPolicyTests
```

lowers every record to its measure and removes the ones now under the limit, keeping each
record's `kind` and `reason`. It never adds a function or raises a record: that is a hand edit,
made with the reason in the change, and `ExceptionBudgetTests` counts it. A renamed function's
record is renamed by hand. With no baseline file at all it records every function over a limit
as `debt` with an empty reason, which fails until each one is classified: nothing writes a
reason for you.

## The exception budget

Every way out of a rule is counted in one place. `ExceptionBudgetTests` holds a ledger for each
exception list in the tree, each with its count:

- every allowlist, `exempt` and `knowingly…` list in the policy suites and the module suites;
- the parity harness's `acceptedDifferences`;
- the counted-pattern ceilings, summed;
- the function-complexity records, as their excess over the limits, summed;
- SwiftLint's disable comments and excluded paths;
- the Periphery baseline, the routes without a fixture, the header dumps pending, and the
  package graph's `LAYER_EXCEPTIONS`.

A ledger's number is a ceiling. An exception added fails the build until the ledger's number
is raised, so every new exception is a line in one file that a reviewer reads, rather than an
entry in one of forty lists nobody reads together. An exception removed passes: an improvement
never turns the build red, and the ledgers stop being where parallel changes collide. The
slack it leaves can be spent again in the same ledger until someone lowers the number, so
lower it when you are in the file anyway.

Raising a number is allowed. It is a decision, and the change that makes it says why the rule
cannot hold for that case. Do not raise a number to get past a red check you have not
understood: fix the code.

A list the file does not know about would escape it, so the suite looks for them: in every test
target, a `static` collection whose name says it lists exceptions, and every `allowed:` or
`exempt:` argument, must be counted by a ledger or listed in `notExceptions` with what it lists
instead. A list named for what it permits (`rawConnectionOwners`) is not found that way; add its
ledger by hand when you write it.

## Tests that bind a port: one harness, port 0, an awaited stop

A suite that asserts what the server puts on the wire runs the real listener and router
through `TestHTTPServer.run` (`Tests/BBTestHTTP/TestHTTPServer.swift`). It takes
what suites actually vary (the handler registry, extra route groups, `HTTPAPIConfiguration`,
the authentication stage and access control, the Private API stage, the activity hook, a
Socket.IO stack and TLS material) and owns the lifecycle, which is not a parameter:

```swift
try await TestHTTPServer.run(
  registry: TestHTTPServer.registry(id) { _ in .data(nil) },
  groups: [group],
  authentication: .password("hunter2hunter2")
) { port in
  let reply = try await TestHTTPServer.send(port: port, path: "/api/v1/edge/ok")
  #expect(reply.status == 200)
}
```

**The listener is stopped, and the stop awaited, before `run` returns or rethrows.** Thirteen
suites used to stop it with `defer { Task { await listener.stop() } }`. `defer` cannot await,
so that spawns a task nobody waits for: the test ends, the next one starts, the old listener
may still be up, and a stop that fails is never seen. `ListenerStopPolicyTests` fails the build
on the shape anywhere under `Tests/`. The replay suite's `ReplayServer.run` is the same door
for the shipping-registry server.

It lives in `BBTestHTTP`, a support target of its own, not in `BBTestSupport`, because
`BBTestSupport` is linked by targets that have no HTTP stack, and not in `CompositionTests`,
because every suite that started a listener would follow it there whether or not it needed the
composition root.
`ReplayServer` builds a whole `AppContext` around its listener and keeps its own `run`.

**Every listener binds port 0 and reads `HTTPListener.port` back**: never a random high port,
and never a retry loop around one.

Guessing a port is a birthday problem against the rest of the run, and it produced real
intermittent failures: `PeerAddressTests` and `SignalOwnershipTests` reporting "Port N is
already in use" perhaps once in a few hundred runs, which is often enough to be seen and rare
enough to be re-run and ignored. Three suites had grown retry loops, which lower the odds
without removing them; one of those loops fell through **without calling its assertion body**
when every attempt failed, so a fully-collided run passed green having tested nothing.

The kernel does not hand out a port it has already given away, so there is nothing left to
collide and nothing to retry. `HTTPListener.port` reports the assigned port rather than the
requested one, which is what makes this work, and is the truthful answer anyway.

The one test that needs a *specific* port, `SignalOwnershipTests.stopWorksWithoutSignals`,
binds 0, reads the assigned port, stops, and rebinds that exact port to prove it was released.
That is stronger than the guess it replaced: a guessed port that was never free would have
failed the first bind and never reached the claim under test.

---

## Waiting for asynchronous work

**A test waits for a condition, never for a guessed interval.** `waitUntil` and `waitFor`
(`Tests/BBTestCore/Waiting.swift`) poll on BBCore's `poll` and, at the deadline, throw
`WaitTimedOut` naming what never happened:

```swift
try await waitUntil("the block to be persisted") {
  try await persisted(database).blocked.count == 1
}
let output = try await waitFor("both lines of output") {
  let output = await daemon.recentOutput
  return output.count >= 2 ? output : nil
}
```

A wait that falls through at its deadline without failing is a test that asserts nothing on the
run where it matters, so the helpers throw rather than return a `Bool`. A suite-specific helper
that waits on something with real logic of its own (a syslog receiver counting messages, a
recorder holding a write at a gate) keeps its name and calls these inside. The first element of
a stream within a deadline is `withTimeout` (`BBCore/Timeout.swift`), not a task group racing a
sleep.

**Where the code under test sleeps, inject a clock instead of waiting it out.** A type that
sleeps between units of work takes `clock: any Clock<Duration> = ContinuousClock()`, as `poll`
and `retrying` take `clock:`; `PermissionsService`, `ChangeDetector`, `FCMSender`,
`AuditRecorder` and `NetworkPathObserver` do. The test passes a `TestClock` (`Tests/BBTestCore/TestClock.swift`):
stepped by default, where a sleep parks until `advance(by:)` and `waitForSleepers` returns once
the code has reached its next wait, or `TestClock(skipsSleeps: true)`, where every sleep returns
at once. Either way `waits` records the schedule the code followed, so the cadence is asserted
rather than timed. "Nothing more arrives" needs no quiet window either: advance the clock past
every deadline that could still be pending and check, as `NetworkPathObserverTests` does. A
wall-clock sleep stays only where the code under test does not take a clock.

**A negative assertion waits for a quiescence point, never for a quiet window.** "Nothing was
restarted" checked after a 50 ms sleep passes on a slow machine without proving anything: the
restart may simply not have happened yet. Ask the code when it is done instead.
`ServiceRegistry.settled()` returns once no start, stop, restart or supervised attempt is
running or queued in any service's lane; `AuditRecorder.drain()` is a barrier down the
recorder's inbox. Where the code offers no such point and handles its events in order, send a
second event that does have an effect and wait for that: once it is seen, the first has been
handled, as `ProxyStartRetryTests` does for a tool event that must restart nothing.

`TestSleepCeilingPolicyTests` counts the `Task.sleep(` calls left in test code against a
ceiling that only comes down. Some are not guesses (a fake that models a slow operation, a
timeout's own test), so it is a ceiling rather than a ban; remove one and lower the number.

---

## No check depends on the machine that runs it

**A test or a rule passes or fails because of the code, never because of the Mac it runs on**
(2026-12-15). One contributor's is Apple silicon on the newest macOS, another's an
Intel Mac on Sonoma, and the gate's runner may be neither. A check that compares a measurement of
THIS machine with a number (a test's wall time, the suite's total, a speed, a count read off
the host) moves when the machine changes, and reads as the code having changed: a slower Mac
fails a suite nobody touched, and a faster one hides a test that got slower. So:

- **No time is asserted as fast.** A deadline in a test is a hang guard, generous enough that
  only a hang reaches it, and it says so. Whether code is fast enough is a measurement for a
  person to read (`swift test --no-parallel --filter <Suite>`), not a pass/fail.
- **Nothing is read off the host as the expected value.** The macOS release, the installed
  frameworks, the real `chat.db`, the keychain, the locale and the time zone are inputs a test
  pins or is handed, never ones it inherits. A test that has to touch the real Mac is opt-in
  behind an environment variable (`BB_LIVE_SEND_GUID`, `BB_LIVE_CHATDB_PLANS`,
  `BB_LIVE_KEYCHAIN`, which the gate sets because its runner's login keychain is unlocked).
  A formatted number or duration is compared with what the formatter makes of a known value,
  or formatted for a named locale (`counted(_:_:locale:)`), never written out as US English.
  A value the shell can override (`BLUEBUBBLES_HELPER_SOCKET`) is read from an environment the
  test passes.
- **A bound is set at what the bug would have to wait.** A deadline that a regression waits
  out in full (a five-second `close_notify`, a thirty-second script, a minute's backoff) is
  the bound, so the bug cannot come in under it on any Mac and a correct run has all of it.
  Where the bug's cost is too close to a correct run's, the test makes it longer (a held sink,
  a longer backoff) rather than tightening the bound. "Did not wait" is proved by a delivery
  that cannot finish until the test releases it, not by a stopwatch.
- **Python runs on the floor every contributor has.** `PythonTool` runs `/usr/bin/python3`,
  the 3.9 a Mac's developer tools install, never the first `python3` on the PATH, and
  `PythonFloorTests` parses every script under `Tools/` and `Packaging/` against the 3.9
  grammar, so a newer Python here neither hides a 3.10 feature nor changes the answer.
- **A slow test is found by what makes it slow,** which is environment-independent:
  `TestSleepCeilingPolicyTests` counts the sleeps, and a negative assertion waits for a
  quiescence point rather than a quiet window (above).

---

## Test data: never real addresses

`Tests/SourcePolicyTests/TestDataPolicyTests.swift` fails the build on a phone number that could
ring a handset or an email that could reach a mailbox, anywhere under `Sources`, `Tests`, `Helper`,
`Tools`, `docs` or `.agents`. This is enforced, not requested.

**Chat GUIDs and message bodies are policy but are not enforced.** The blocker for GUIDs is measured: the recorded corpus is named after the requests it
captured, so real group identifiers are spelled into dozens of fixture filenames, and the recorder
scrubs addresses without scrubbing those. Re-recording with scrubbed identifiers comes first.

Fixtures come from generators. `python3 Tools/chatdb-fixtures/generate.py` produces deterministic,
byte-identical databases so they never appear as diff noise. `Tools/send-probe` takes the chat GUID
on the command line specifically so no real address is ever committed.
