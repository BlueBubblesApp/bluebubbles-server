# Decisions: structure and layering

Why the modules, the error and alert paths, the JSON types and the outbound transport are shaped
the way they are, and where the plugin model is headed. The module graph itself is
[`architecture.md`](../architecture.md).

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## Structural decisions

**Logging never produces a user-visible item.** Alerts are raised explicitly, and every error is
deliberately classified as log-only or log-and-raise. Coupling the two (where writing an error log
also creates an alert) turns every diagnostic line into a notification and makes the notification
list worthless.

**Optional subsystems are absent, not disabled.** Push with no credentials and token auth under
the default mode are never constructed and their routes are never registered. There is no primary
delivery route: socket-only, webhook-only and full-FCM installs are all first-class, and none of
them should warn about the sinks it lacks. `postChecks` and the setup walkthrough have a
"no push provider" path.

**`Process` is never constructed directly.** Nine modules each independently re-decided four
things: whether to drain the pipe before waiting (wrong = deadlock past 64 KB), whether to detach
stdin (`unzip` prompts on a name collision), whether to have a timeout at all (three did not),
and whether the blocking wait lands on a cooperative-pool thread. `BBCore/Subprocess.swift` has a
**required** timeout argument so the decision is made per call site rather than forgotten.
`BBProxy/DaemonProcess` is the exception and stays one: supervising a tunnel needs streaming
output, readiness signals, its own process group and a termination handler.

**The settings screen is generated.** Declaring a `Setting` with a `presentation:` and adding it
to `Settings.renderable` is the whole job. `SettingRow` renders every control type, including
validation errors and the "set on the command line, not editable here" state. `renderable` is
hand-written only because Swift cannot enumerate a type's static members;
`RenderableSettingsTests` keeps it honest.

**Change detection is event-driven, with a cheap backup, not a poll with a watcher bolted on.**
kqueue on `chat.db` and its WAL is the primary signal. Every `db_poll_interval` (30 seconds,
and no less) `PRAGMA data_version` says whether anything was committed, and only then does the
table get queried. The obvious alternative: a one-second timer that always queries, with file
events for latency, is what the first cut did, and it is the scheduled polling that locks CPU
on the old hardware this targets. The backup exists because FSEvents have been seen to stop on
idle Macs, and it answers that without touching the file or the table. Do not shorten the
backup interval to make it the primary; fix the watcher instead. Three more things that look
obviously correct and are not: announcing everything in the window on the first tick (that is
the restart re-announcing the last half hour), announcing every unseen row as new (that is an
iCloud backfill as thousands of notifications), and fetching full rows to compare timestamps
(that was most of a tick's cost). See [`database.md`](../database.md#change-detection).

**Handlers are thin; interfaces hold the logic.** The same methods serve HTTP, the legacy socket
commands, and the SwiftUI app. Logic in a handler is logic the app cannot call, and the only way
to reach it then is a hand-written IPC channel on both sides: one per operation, indefinitely.

**Never call IMCore directly: go through `IMCoreRuntime`.** IMCore ships no headers; the ObjC
helper works around that with a hand-maintained header dump per macOS release, where a moved
selector is a link error and a link error is a helper that never loads. dyld reports *nothing*
when it declines an insert. Runtime lookup degrades one feature loudly instead of all of them
silently.

## Two JSON value types, two chat identifier types: on purpose

`BBCore.JSONValue` is the client wire contract; `BBPrivateAPIContract.WireJSON` is the
helper protocol's dynamic half. They stay separate so the Private API transport is not tied to
the read path, and because only one of them is frozen: `JSONValue` keeps `int` and `int64`
apart since what it renders is the JSON shipped clients parse, where `1` and `1.0` are
different bytes and the parity harness holds us to the ones already in the field. `WireJSON`
carries a `Double` and writes whole numbers back as integers, which is the one place the two
could disagree on the wire.

There were briefly **three**. The helper had its own copy, a WireValue on `HelperProtocol`: the
same six cases and the same coercions, written separately because it lives in another target.
It was deleted and `WireJSON` moved into `BBPrivateAPIContract`, which both ends already
depend on. Two spellings of one wire format is a drift waiting to happen; two DIFFERENT wire
formats, which is what `JSONValue` and `WireJSON` are, is not. Likewise `BBCore.ChatGUID` (comparison of `chat.db` values) and
`BBPrivateAPIContract.ChatIdentifier` (the opaque handle the helper takes) are different
things with different rules, and were renamed apart rather than merged.

The audit log had another copy, AuditValue: `JSONValue` without `int64`, with its own
`Codable` and its own spelling of `••••`. It existed only because `JSONValue` sat in
BBSerialization, above BBAudit. `JSONValue` moved down into BBCore and the audit log uses it:
its `Codable` is the audit log's codec, decoding a whole number as `.int` because that is the
order the stored rows were written to be read in, and `JSONValue.redacted` is derived from
`DiagnosticValue.secret` so a withheld secret has one spelling (`SharedUtilityPolicyTests`
fails the build on a second). `AuditEncodingStabilityTests` pins the stored, exported and
forwarded bytes. `OrderedJSON` (key order kept, for the committed OpenAPI document) and
`AttributeValue` (typedstream attributes, which carry `Data`, URLs and unmodeled classes)
stay separate, for the reasons in their headers.

The same argument places what is built FROM a `JSONValue`. `JSONObjectBuilder`, the
JavaScript-style coercions (`isTruthy`, `parsedInteger`) and `Page` are in BBCore beside it,
and the response envelope (`ResponseEnvelope`, `ErrorType`) is in BBHTTPAPI, because
BBSerialization sits on the `chat.db` repositories and a module that only builds JSON should not
link them: through the builder, `AppcastTool` linked GRDB and the message repositories, and
through the envelope, the route table reached `chat.db`. `Tools/package-graph/check.py`
refuses both paths (`appcast-tool-opens-no-database`, `http-below-domain`).

## Alerts egress through the log, and nowhere else

The alerting system was built for somebody sitting in front of the machine: a drawer, a dock
badge, `app.db`, and `GET /alert`. Every one of those is pull-only over the local listener,
which is the thing that is down whenever there is anything worth alerting about. On an
unattended install the drawer is unobserved rather than absent (the app runs with its status
item under both the launch agent and `--headless`), which is the same outcome and a different
mechanism: nobody learns anything because nobody is looking.

**Push was considered and rejected.** An `.error` alert routed through the sinks that already
exist (`NotificationSink`: ntfy and FCM) would bypass the listener and the tunnel entirely, which is the
property wanted. FCM is out on its own: it is what Android clients run on, and every data
message wakes the app, so alerting over it spends a user's battery on the server's problems.
That leaves ntfy, which only a small fraction of installs configure — so the "solution" would
be egress for a minority and nothing at all for everybody else, at the cost of a new policy
type, a new gate, and a second delivery path to keep correct. Not worth it.

**So: the log, and be honest about what that is.** `AlertCenter.raise` writes a line on both
paths, at a level derived from severity. That is not out-of-band egress and does not notify
anybody; a headless user still has to go and look, or send a bundle in. What it buys is that
when they do, the condition is in it — which, for a coalescing alert, it previously was not:
the only log call sat past the dedupe branch's early return, so a row reading "occurred 47
times" was backed by one line written at the first occurrence.

**The body stays out**, and that is the constraint that shapes the whole thing. `ProxyService`
interpolates the server's public URL into a body and `AccessControl` interpolates a blocked IP,
both of which AGENTS.md says are never logged. `Redaction.url` blanks credentials and keeps the
host, so it does not help, and nothing finds an address inside free prose. Title, source, code
and occurrence count are enough to name a condition; the body is still on the alert.

## The dock badge counts unread alerts, not messages (2026-12-15)

The badge `Show Dock Badge` (`dock_badge`) turns on is the number of unread alerts, the same
count as the toolbar bell. It is the server's badge, about the server: a message count would
repeat what Messages.app already badges on the same Dock, and would tell the person nothing
about whether the server needs them.

## Reset erases the configuration and keeps the log (2026-12-16)

Reset BlueBubbles (Advanced → Maintenance) removes the support directory and every Keychain
item under this installation's service, then relaunches into setup: `InstallationReset`. The
Keychain goes first and by service rather than by a list of keys, so a locked Keychain fails
the reset before anything is deleted and a secret a later version adds cannot survive one. The
log is kept because a reset is what somebody tries just before asking for help. The directory
must hold an `app.db` and be neither the home folder nor the root, because
`BB_SUPPORT_DIRECTORY` can point anywhere. Launch at login is not touched directly: its service
reconciles with the setting's default on the next start, registering or unregistering to match.

## An alert of warning severity or worse is also a notification, with its buttons (2026-12-15)

The drawer is seen only by someone looking at the window, and the server lives in the menu
bar, so an alert raised while the app was in the background reached nobody but the Dock badge.
The app now posts a macOS notification for every alert of warning severity or worse, and for
an assistant's send, which was already one. Other information (an index finished, an update
found, which the updater announces itself) stays in the drawer: a notification for each would
teach people to dismiss them. Each alert is posted once, when it is first raised while the app
is attached; a repeat coalesces onto the same alert and is not announced again, and the alerts
the drawer is seeded with at launch are history. An alert the server withdraws takes its
notification with it.

The notification carries the alert's buttons, and a press runs the drawer's own code
(`AppModel.perform(_:on:)`). A button that changes the server with nobody looking (Unblock,
Restart Server, Relaunch) asks for the Mac to be unlocked first, so a notification on a locked
screen cannot re-admit an address or drop every client; one that opens a page brings the app
forward; Retry and Open Link run where they are. A button whose action the alert no longer
has opens the drawer instead of acting. Both notification sources answer through one
delegate, `NotificationResponder`, because an app has one. The policy is
`AlertNotification`.

## An exhaustive walk is only exhaustive if something says so

`ChatFailureTests` opened by claiming it walked ALL chat operations rather than sampling, and
that the value was in the coverage being total. It was a literal array — complete by
coincidence — and its own comment admitted "a new chat operation added without a line here is
the gap this cannot close". That is exactly the shape AGENTS.md says ships with a source
scanner: a rule the compiler cannot check.

It was not hypothetical. Writing the scanner is what showed that the companion suite,
`SendFailureTests`, made no exhaustiveness claim at all and spot-checked four of thirteen
message operations. Nine could have been missed with nothing failing. They are covered now,
and all thirteen do translate — the gap was in the testing, not the code.

**The predicate is the wrapper, and that is the whole reason this can be exact.** The wrapper
IS the translation, so "reaches Messages and must translate" and "calls it" are the same set by
construction rather than a heuristic that drifts. It is `withMessages` or `throughMessages`
since the helper moved behind `MessagesDoor`, where an unwrapped call does not compile.

The assertion is exact in three directions, each with its own mutation test: a new operation
with no test fails; covering an exempt operation without deleting its line fails; and an
exemption naming an operation that no longer exists fails. The last two are what stop the
declared-gap list from becoming permanent.

**Operations are keyed by TYPE and name, never name alone.** The first version keyed on the
bare name and reported `FaceTimeInterface.leave` as covered, because `ChatInterface.leave` is.
One collision out of fifty-nine, and it granted a free pass to exactly the kind of operation
the scan exists to find. Each walk now declares the interface it exercises and its table is
read in that scope; the owning type comes from the nearest enclosing declaration, because the
file name does not give it (`ChatInterface`'s operations live in `ChatInterface+Administration`,
and a walk over the message family names the member each operation belongs to).

**The declared-gap list is now twelve, and the reason it shrank is worth recording.** This note
first claimed FaceTime and FindMy "need two harnesses that do not exist yet". That was wrong in
both directions: `FindMyRuntime` has a no-argument `public init`, and a `FaceTimeCoordinator`
harness already existed in `HandOffIdentityTests` — an in-memory `AppDatabase`, a
`SettingsStore` over it, and `privateAPI: { nil }`. Eleven FaceTime operations went from
declared to walked in one file, and all eleven already translated correctly; the gap was
entirely in the testing. A cost estimate written from memory rather than from the code is how
a list like this ossifies.

**Three more entries were never gaps at all.** `HandleInterface`'s two lookups and
`AttachmentInterface.resolvePath` were fully tested, in a former InterfaceFailureTests.swift — a file
this scan had simply never been pointed at. So they were reported as uncovered while passing,
which is wrong in both directions at once: a real gap looks the same as a bookkeeping error.

That is a defect in the scan's shape, not an oversight, and it has its own assertion now: every
`*FailureTests.swift` in the directory must appear in `walks`. A walk that exists and is not
listed is invisible to every other check in the file, so the listing is checked against the
directory rather than against memory. Fixing it also meant splitting that file — the scan
attributes a table to the interface its suite declares, and one file cannot declare two.

FindMy's gates turned out to be a reason to write MORE test, not less. `IntervalGate.lastPassed`
starts nil, so the first attempt is unconditionally allowed and the translation half needs
nothing but a fresh runtime per operation. The gate earns its own assertions instead: a REFUSED
call must not report a Messages failure, because Messages was never asked. A walk driving only
the allowed path would pass just as happily with the gate wired to refuse everything, and every
FindMy refresh in the product would quietly stop reaching Apple — the same shape as the empty
profile that hid nine message operations. There is a mutation test for exactly that.

Polls needed the one SOURCE change in this set: the polls interface's `osMajorVersion`, injected
rather than read from `ProcessInfo` at the point of use, for the same reason
`SchemaProfile.detect` takes it as a parameter. A gate consulting the process directly can only
be tested for whichever answer the host happens to give — so the documented refusal below macOS
26 was unreachable on this Tahoe machine, and the walk itself would have failed on a Sonoma
runner. Both answers are reachable from either now. It is deliberately NOT on `SchemaProfile`,
which refuses to hold an OS version because a restored database can disagree with the running
system; this is the opposite question, what the running system can DO.

And the obstacle that was NOT predicted: two of the three poll operations never touch that gate
directly. `votePoll` and `addPollOption` go through `poll(guid:)`, which resolves a real poll
out of `chat.db` — a balloon row with a decodable `payload_data` archive and a thread walk over
what is associated with it. No fixture had one, so both would have refused before reaching
Messages and the walk would have asserted a translation that never ran.

That is the third time in this set that the obstacle was a path never entered rather than the
thing the note named: the empty profile hid nine message operations, the interval gate could
have hidden two FindMy ones, and a missing poll row would have hidden two here. The pattern is
worth more than any of the individual findings — when a walk passes, the question to ask is not
"did the assertion hold" but "did the code under it run at all".

`sendAppMessage` was the last, and it was left over for a real reason: five things can throw
before it reaches Messages — an unbuildable payload URL, a missing helper, an empty bundle id,
the Polls refusal, an unparseable session id, an encode failure. Every one is a 400 or a
`.helperUnavailable` that must NOT become a Messages failure, because Messages was never asked,
so the walk has to pick past all five to reach the translation and each is now pinned as the
400 it is.

**The list is empty, and how it emptied is the finding.** It started at twenty-three. Every
entry came off for a different reason than the one written beside it: two harnesses that
already existed, a file the scan had never been pointed at, a gate whose first attempt is
always allowed, a version that only needed injecting, a fixture row nobody had written. Not one
was retired by the effort its note estimated — the estimates were wrong five times running, and
were the only part of each note that was.

The list stays in the code rather than being deleted. Its three assertions are what make a
future addition cost a sentence and a named obstacle rather than nothing, and what make it fail
the moment the gap is actually closed. What it must never again hold is a guess about how hard
something would be.

## A module is placed by what it would make its users link

Every edge in `Package.swift` is paid for by every target above it, so a type lives in the
lowest module that can hold it without dragging in something its users do not need. The
direction is held by the `LAYERS` table in `Tools/package-graph/check.py`, against the
transitive closure, so a module that quietly grows an edge fails for every rule that edge
breaks, with the path printed. The placements this rule decided:

- **`SystemInfo` is its own leaf, `BBHostInfo`, on `BBCore` alone.** `BBProxy` and
  `BBBuiltIns` need a LAN address from it and nothing else from `BBSystem`, which also holds
  certificates (swift-certificates), the call log (GRDB) and the FindMy cache. It is not in
  BBCore because it shells out to `sntp` and reads another process's plist, which is not what
  every target should carry. (The certificates and Genmoji have since left `BBSystem` too;
  see below.) `NetworkPath` stays in `BBSystem` beside `NetworkPathObserver`,
  which is its only producer: moving it would drop no edge.
- **The SIP permission identifier is in `BBServiceKit`** beside the other four a built-in
  manifest names. It was the one `BBBuiltIns` still took from `BBSystem`, and it reached the
  file that names it only through an `import` in a different file of the same module.
- **`Blurhash` and the media converters are in `BBMedia`**, which is what the module table
  already said, and `BBMedia` no longer links `BBSystem`. `FileTypes`, the UTType lookup that
  shared their file, is in `BBCore` instead: a handler names the `Content-Type` of a file it
  serves with it, and a handler that linked the converters to do so would be reaching
  infrastructure (`HandlerBoundaryPolicyTests`).
- **`LaunchAgentContract` is in `BBSystem`** beside `LaunchAtLogin`, which consumes it; every
  other user (the composition root, the app) already links `BBSystem`. It was in `BBCore`,
  where nothing else needs it.
- **The certificates and Genmoji have leaves of their own (2026-11-28)**, `BBCertificates`
  and `BBGenmoji`. The listener needed `CertificateStore.Material` and nothing else from
  `BBSystem`, and reaching it there linked the call log, FindMy and Image Playground into
  `BBHTTPServer`; `listener-below-domain` now refuses `BBSystem`. Only the Genmoji interface and
  the root use Genmoji, and every other user of `BBSystem` linked the sheet's AppKit host. The
  Keychain certificate store stays in the root, because it needs `SecretStore`.
- **The attachment facts are below both of their readers (2026-11-28)**, in `BBMediaFacts`:
  `AttachmentMetadata`, `ImageTraits`, the `MediaProbe` header reads and `AttachmentDelivery`.
  `BBMedia` took them from `BBSerialization`, which put the chat.db readers, GRDB and the
  typedstream shim under the converters; moving them into `BBMedia` instead would have put the
  upload store and the converters under the serializers, and through them under the event
  bus and the socket transport. The row-keyed reader (`AttachmentMetadataReader`) and the wire
  object stay with the serializers. `media-reads-files-not-rows` holds the direction.
- **`IntrospectedSchema` is in `BBPersistence` (2026-11-28)**, beside `ReadOnlyDatabase`. It
  named nothing from `BBIMessage`, and `CallHistoryRepository`, which `BBSystem` holds and which
  cannot reach `BBIMessage`, kept a second introspection and column filter of its own without
  the identifier quoting `select` applies.
- **What stays in BBCore, deliberately (2026-11-28).** `MCPGrant` is read by `BBAuth` and
  `BBMCP`, which may not import each other and share nothing lower. `AuditContext` and
  `AuditActor` are set by the HTTP layer and the registry and read by the settings store and
  `BBAudit`, which share only the service foundation, and a task-local actor is not that
  layer's concern. `ApplicationSupport` is read by fifteen modules, `BBHostInfo` among them,
  which may reach only BBCore.
- **`ChatDatabaseLocation` is in `BBPersistence` (2026-11-28)**, beside `ReadOnlyDatabase`. Its
  two readers, the composition root and the permission probe in `BBSystem`, both link that
  module already; in BBCore it was carried by every target for their sake.
- **An alert identity lives in the lowest module every raiser links (2026-11-28).** The six
  BBCore still held each turned out to have one: `export` in `BBExport`, `store` in
  `BBAppStore`, `webhooks` in `BBEvents`, `settings` in `BBSettings` (the CLI's recovery
  commands link it), `accessControl` in `BBAuth`, and `scheduledMessages` in `BBInterfaces`,
  which the composition root's scheduled-message service links. BBCore keeps only the
  identities modules with nothing else in common raise.
- **The chat.db row types are a leaf of their own (2026-11-28)**, `BBIMessageModel`: the rows,
  `SchemaColumn`, the decoded `attributedBody`, `StoredStickerPlacement` and `MessageFilter`.
  The MCP endpoint reads rows and builds a filter, and taking them from `BBIMessage` handed it
  every chat.db reader and GRDB as names it could import, so the rule that it reads only
  through the interfaces was a grep. Now `mcp-reads-through-the-interfaces` refuses the edge.
  It is the one DIRECT rule in the table, because `BBInterfaces` must reach the readers and the
  closure cannot refuse what the endpoint's own foundation needs; the drift check turns a
  refused edge into a refused import. Filling a row from cells stays in `BBIMessage`
  (`RowMapping.swift`), through package-visible memberwise initializers, so a row still cannot
  be built from parts outside this package. `SchemaProfile` stays in `BBIMessage`, since it
  holds an `IntrospectedSchema` from `BBPersistence`; that is why `BBSerialization`, whose
  initializer names it, still links the readers, and why the `socket-below-domain` exception
  stands. The payload codecs (`AppMessagePayload`, `PollPayload`, `GamePigeonCodec`) and
  `MessageSearchTerm` stay too: only the domain layer and the readers use them.
- **The memory sampler is test support** (`Tests/BBTestCore`). The server reports
  `MemoryFootprint.current`; only the budget tests measure a workload, and the peak sampler's
  thread has no place in a shipping binary.

Left where they are, deliberately. `CallHistoryRepository` stays in `BBSystem`: it reads a
third database with its own schema profile, and its consumers (the FaceTime interface, the
composition root) have no common module below the domain layer, which does not hold
repositories. The FindMy types stay for the same reason: the domain layer, the app and the
root all read them. `FaceTimeLinkLedger` lives in `BBFaceTime`, its only consumer, so that
module has no `BBSystem` edge.
**Superseded in part (2026-11-28) by [The serializers link no reader](#the-serializers-link-no-reader-2026-11-28).**
`BBEvents` still depends on `BBSerialization` for the three wire-key enums, which puts
`chat.db` under the socket transport; that path is the one `LAYER_EXCEPTIONS` entry, and
moving the key enums below the serializers ends it.

## The serializers link no reader (2026-11-28)

Supersedes the last paragraph of
[A module is placed by what it would make its users link](#a-module-is-placed-by-what-it-would-make-its-users-link).

`MessageSerializer.init` kept a `SchemaProfile` parameter it no longer read, once a row carried
the schema variant its statement selected; that parameter was the only name `BBSerialization`
took from `BBIMessage`. Without it the serializers link `BBIMessageModel` and no reader, so
`BBEvents` can keep the three key enums beside them and the socket transport still reaches no
`chat.db`. The `socket-below-domain` exception is deleted, and `serializers-are-handed-rows`
in `Tools/package-graph/check.py` refuses the edge back: a serializer is handed rows, and one
that could open a reader would put `chat.db` under the event bus again.

## The app reaches the server through grouped facades

**A view reaches the server through a facade grouped by job, never through a flat member
per capability on `AppModel`.** As first written, `AppModel` carried eighteen flat forwarding
properties, one per server capability, on the model every view holds; it grew by a line per
capability, and one of them, the permissions service, was reachable from thirty-three view files
and called by none. The doors kept their narrow types and moved into the facades in
`ServerAccess.swift`, whose header states the rule.

The views followed on 2026-11-27: `AppModel` was passed into nearly every view as a service
locator, 118 `model: AppModel` parameters across 54 view files reading some 48 members between
them, and a component now takes a child model, a value or a door instead ("Views take what they
read" in [`../app.md`](../app.md#views-take-what-they-read)).

## An alert is raised, not declared

Whether a person hears about a failure is the RAISE SITE's decision, made by calling
`AlertCenter.raise`. It is not a property of the error type. `BBError` used to carry
an is-user-facing flag, and about thirty types set it; its only reader was the alert center's
raise of an error, and the only errors ever handed to that were the settings store's Keychain
failure and the access controller's notices, both of which said `true`. The flag on every other
type decided nothing, and read as though it did: `ToolError` said a failed install "is theirs
to see" while the tool manager raised its own hand-written alert beside it. The one place it
carried logic,
`BearerTokenScheme` telling a client's bad token from the server's unreadable key, now reads
`TokenError.isServerFault`, which says what it means.

So the protocol keeps what describes the FAILURE (`code`, `domain`, `title`, `body`,
`context`) and the two things the derivation needs when an error is raised as itself
(`severity`, `dedupeKey`). Alerts are built from errors only where the error's own sentence is
what a person should read. The other raise sites were not moved onto raising the error itself, on
purpose: each writes wording that is a value on the v2 alert (`title`, `body`, `source`,
`dedupeKey`), and the cause's `body` is written for a log line or an API response. Routing
them through the error would have changed what a client is shown for every one of them.

The source, the domain and the key are typed (`Subsystem`, `AlertKey`) and spelled once, in
`Sources/BBCore/AlertIdentity.swift`. Where one subsystem has two spellings on the wire
(`TLS`, `tls` and `Certificates`; `Updates` and `updates`; `Webhooks`, `webhook` and
`Webhook`), each stays as its own constant with a comment saying where it goes, because a
client filtering by source would see the rename and a stored alert's key would stop
coalescing. A new constant takes the capitalized domain spelling.

**Spelled once does not mean in one file (2026-11-28).** All of them in BBCore meant a new key
rebuilt every target, since every target links BBCore, while most constants have one raiser.
A constant now lives in the identity file of the lowest module every module raising it links
(`AlertIdentity+Proxy.swift` for the connection methods' keys,
`AlertIdentity+ServerCore.swift` for the composition root's), and stays in BBCore only when
its raisers share nothing else. Six whose raisers include `BBExport` or `BBAppStore`
(`export`, `store`, `scheduledMessages`, `webhooks`, `settings`, `accessControl`) were left in
BBCore when the rest moved, because those two modules were being changed in the same round.
No value or name moved with any constant. `AlertIdentityPolicyTests` lists the files, one per module, and
still refuses a value built from a string anywhere else.

## Every outbound request goes through one transport

`HTTPTransport` (`BBHTTPClient`, a leaf over `BBCore`) is the one door out of this machine:
a request carries its own timeout, response-size cap and redirect policy, and
`URLSessionHTTPTransport` is the one implementation, built once by the composition root and
handed to Google, the license issuer, the update feed, the tool downloader, webhooks and ntfy.
Each of them had its own: three on `URLSession.shared`, one on a session per download, and
Google's on AsyncHTTPClient, with five error types and one size cap among them. What is
particular to a client is a field of its request, decided in that client (a webhook refuses a
redirect unless its row allows one; a tool download drops `Authorization` when a redirect
leaves the host; Google caps a body at four megabytes), and what is common is written once.

**AsyncHTTPClient is gone.** Nothing needed it: FCM's v1 API is plain HTTPS, which
`URLSession` speaks over HTTP/2 itself, and the provisioning calls are ordinary REST. The
OAuth callback listener stays on NIO: it is a server, bound to the loopback port Google's
registered redirect URI names, not an outbound client.

`timeout` is an idle deadline, URLSession's own, applied to a send and a download alike, so a
38 MB tool download on a slow connection is not cut off while it is progressing. Google's
calls used a total deadline of thirty seconds before; none of them streams, so the two
coincide in practice. `OutboundHTTPPolicyTests` refuses a session opened anywhere else, with
the API reference relay and the parity judge recorded as the exceptions.

## Direction (not commitments)

**Third-party plugins, when they happen, run out-of-process.** A crashing or malicious plugin must not be able
to take down the server. In-process loading is technically possible:
`disable-library-validation` is already enabled for the helper, which is exactly why it stays
closed by default. Opening it is a security decision to make deliberately, not a convenience.

`EventSink` is today's extension point, and it is the shape to extend from: the built-in sinks
implement it with no private hook, which is the standing proof it is expressive enough. See
[`../../docs/EVENTS.md`](../../EVENTS.md).

## Third-party plugins are wanted, and the manifest surface is frozen until they are built

**Superseded (2026-11-26) by [The manifest takes no speculative capability, and what nothing uses is deleted](#the-manifest-takes-no-speculative-capability-and-what-nothing-uses-is-deleted-2026-11-26).**
The surface is open to what a built-in needs and closed to speculation, and an unused part may be deleted rather than kept.

**Third-party plugins are wanted, and the manifest surface is frozen until they are built.**
Roughly 2,000 lines across `ServiceManifest`, `ManifestValidation`, `ToolRequirement` and
`SettingsScope` describe entitlements, host API versioning, tool signature policy and
per-service settings scoping: for two dozen services compiled into the binary. Nothing loads an external manifest; `ServiceManifest` is not `Codable` and there is no
loader.

That is an informed bet rather than an accident, and it has paid off once: `ProxyServices`
models connection methods as manifest-described services rather than an enum, which is the only
reason a third-party tunnel is expressible at all. But every built-in service pays manifest tax
for a boundary no process boundary yet enforces, so the surface is now **closed to new
capability**: no new entitlement kinds, no new fields for hypothetical plugin needs, no
widening of the tool or migration descriptors. A field a *built-in* needs today is fine. Revisit
when the loader is actually being built.

## The manifest takes no speculative capability, and what nothing uses is deleted (2026-11-26)

Supersedes [Third-party plugins are wanted, and the manifest surface is frozen until they are built](#third-party-plugins-are-wanted-and-the-manifest-surface-is-frozen-until-they-are-built).

**Superseded in part (2026-11-28) by [The third-party plugin boundary is kept, because plugins are planned](#the-third-party-plugin-boundary-is-kept-because-plugins-are-planned-2026-11-28).**
The boundary a plugin loader will be built against is kept on purpose; the rest of this
paragraph stands.

**`BBServiceKit` grows only for a service that ships in this binary.** Nothing loads a
third-party manifest, so a field, an entitlement kind or a descriptor case goes in when a
built-in service needs it to do its job, and never for what a future plugin might want. A part
that nothing exercises may be deleted: the per-service settings migrations, their migrator and
the manifest field that declared them were removed on 2026-11-26 because no service had one,
and git history keeps them for when a loader is built.

**Why the wording changed.** "Frozen" read as "do not touch", which the rule never meant. It
kept an unexercised part alive because removing it looked like a change to a frozen surface,
and it made a built-in's real need an argument about exceptions. Nobody runs this server yet,
so the only compatibility that has to hold is the client-facing HTTP and Socket.IO API; the
manifest is an internal, and every speculative line in it is paid for by the built-ins that
have to satisfy it.

What has not changed: a manifest is data rather than code, built-ins and plugins are meant to
be the same kind of thing, and a plugin, when there is one, runs out-of-process (see the
[direction](#direction-not-commitments)). The rule is stated at the point of use in the header
of `Sources/BBServiceKit/ServiceManifest.swift`.

## The third-party plugin boundary is kept, because plugins are planned (2026-11-28)

Supersedes in part [The manifest takes no speculative capability, and what nothing uses is deleted](#the-manifest-takes-no-speculative-capability-and-what-nothing-uses-is-deleted-2026-11-26).

**The part of the service manifest that exists for a third-party plugin stays, on purpose,
although nothing loads a third-party manifest.** Third-party plugins are planned.
So `ServiceManifest.isBuiltIn`, the reservation of core entitlements for built-ins
(`ManifestProblem.entitlementReservedForBuiltIns` in `ManifestValidation.swift`), and `Codable`
on the manifest's nested types are kept: they are the boundary the loader will be built
against. Deleting them as unexercised would mean re-deriving the trust rules when the loader
is written, which is when they matter most, and the rule "what nothing uses may be deleted"
read as an instruction to do exactly that.

**New speculative capability is still not added.** A field, an entitlement kind or a
descriptor case goes in when a built-in service needs it, never for what a future plugin might
want, and a part that nothing exercises and that is not this boundary may still be deleted.
The difference is between keeping what defines the plugin model and growing it for needs no
plugin has stated. What a loader still needs (`Codable` on `ServiceManifest` itself, a loader
that validates before anything is constructed, a consent flow) is not built.

## Spelling is British, in prose and in identifiers we own

**Superseded (2026-11-26) by [Spelling is American, and a stored or sent value keeps the spelling it shipped with](#spelling-is-american-and-a-stored-or-sent-value-keeps-the-spelling-it-shipped-with-2026-11-26).**
Prose and every identifier we own are now American; only stored and wire values keep the old spelling.

**Prose and the identifiers we own were British; Apple's API names kept theirs.** It was a
deliberate deviation from the Google style guide, on the reasoning that the codebase's
identifiers were British and prose that disagreed with them would read as two voices. Nothing
enforced it, and by the time it was measured most of the tree already said `-ize`.

## Spelling is American, and a stored or sent value keeps the spelling it shipped with (2026-11-26)

Supersedes [Spelling is British, in prose and in identifiers we own](#spelling-is-british-in-prose-and-in-identifiers-we-own).

**American spelling in prose and in every identifier we own; a value that is stored or sent
keeps the spelling it shipped with.** The tree was already
mostly American, so the rule now agrees with the code rather than with a minority of
it. The rename took types (`SettingsCatalog`, `AppBehavior`, `Offense`), members, test names,
file names and documentation in one change.

**A spelling is never a reason to change a contract.** A column, a released migration's
identifier, a stored enum raw value, a diagnostic code documented as stable, a wire key and an
Apple selector all keep their spelling, because what already holds them cannot be renamed with
the code. The Swift name around such a value is renamed and the raw value is written out
beside it (`ScheduledMessageStatus.canceled = "cancelled"`). `docs/NAMING.md` lists them.

**It is held by a scan, not by review.** `AmericanSpellingPolicyTests` bans an explicit list of
British spellings, word by word and inside `camelCase` identifiers, across the code, the tools
and the documentation, with each kept value on an allowlist that fails when it stops matching.
A list rather than a suffix rule, because `-ise` is correct in promise, exercise and otherwise.

## Localization is not a goal (2026-11-28)

**The app and the server are written in English for English readers, and nothing is
localized.** The app's users are mostly in the United States, and the
cost of localizing is paid on every string while no second language ships. So the code uses no
`String(localized:)` and no string catalog, and a sentence a person reads may be assembled from
fragments (a clause interpolated into another, a plural chosen in code) where that reads best.

The wire is separate and unaffected: an envelope `message` or an alert's text is English
whatever happens to the app, and a client that localizes does so on its side.

