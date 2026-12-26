# The Private API

The dylib injected into Messages.app and FaceTime.app, and how the server talks to it. This is
the highest-risk subsystem here: a mistake crashes **the user's Messages**, not just us.

Directory-local rules: [`Helper/AGENTS.md`](../../Helper/AGENTS.md).
Deep references: [`docs/PRIVATE_API_SURFACE.md`](../PRIVATE_API_SURFACE.md),
[`docs/OBSERVATION_LADDER.md`](../OBSERVATION_LADDER.md),
[`docs/MACOS_COMPATIBILITY.md`](../MACOS_COMPATIBILITY.md).

---

## Why there is a process boundary at all

The Private API drives iMessage by calling **IMCore**. IMCore talks to `imagent`, and `imagent`
refuses XPC connections from processes lacking Apple-private `com.apple.imagent.*` entitlements,
which are only issuable to Apple-signed binaries. **Messages.app has them. BlueBubbles.app cannot
get them, at any signing tier.** On Tahoe `imagent` rejects unentitled callers outright.

So the code touching IMCore must execute **inside** the Messages.app process. That is what
`DYLD_INSERT_LIBRARIES` injection accomplishes, and why the Private API requires SIP disabled.
SIP is read one protection at a time (`SIPConfiguration`). The start gate refuses only a Mac with
all five on, because which subset injection needs has not been measured and people run subsets that
work for them. A partial configuration starts, and the Private API pages recommend disabling the
rest and name what is left, until the helper is answering.

**Linking IMCore into the server would compile and then fail at runtime** with entitlement errors
the moment it reached `imagent`. The shape is fixed: *server process ↔ injected code inside
Messages.app.* There is an IPC hop in any language.

Running standalone instead (what Barcelona does) requires **AMFI disabled on top of SIP** plus a
machine-wide XPC policy downgrade: code-signing enforcement off for *every* process, strictly
worse than SIP-off. Injection costs SIP alone, because injected code inherits Messages.app's
entitlements.

---

## The sandbox, and where the socket must live

**Messages.app and FaceTime.app are sandboxed** (`com.apple.security.app-sandbox`, containers at
`~/Library/Containers/<bundle id>`). A sandboxed app **cannot interact with anything outside its
own container**: that is what a container is for.

This was originally misread as "the sandbox refuses Unix sockets", and the server fell back to a
loopback TCP bridge, which works and **cannot identify its peer**. Measured by injecting a probe
into Messages, the refusal is about **location**, not about Unix sockets:

| Socket location | Result |
|---|---|
| `~/Library/Application Support/BlueBubbles/` | `EPERM` |
| `/tmp` (control) | `EPERM` |
| `<Messages container>/Data/private-api.sock` | **CONNECTED** |
| `<Messages container>/Data/Library/Caches/…` | **CONNECTED** |

The two failures are the control: they prove the probe was genuinely exercising the sandbox.

### The rules that fall out

- **The socket lives inside the target app's own container.** `SocketLocation.privateAPISocket(for:)`
  in [`Helper/BBPrivateAPIContract/SocketLocation.swift`](../../Helper/BBPrivateAPIContract/SocketLocation.swift)
  resolves it. Never put it in Application Support, `/tmp`, or `/Users/Shared`.
- **ONE SOCKET PER APP.** The restriction is **symmetric**, measured with both helpers injected:
  a socket in Messages' container has Messages connect and FaceTime never appear; a socket in
  FaceTime's container has FaceTime connect and Messages register then drop. Per-process routing
  over a single shared socket **cannot work**: whichever app did not own the container was
  silently absent and every untargeted action was answered by the wrong helper with
  `unknown action`. The server binds one socket per app.
- **Never use `NSHomeDirectory()` for a path both sides compute.** It is **container-relative
  inside the sandboxed app** and absolute outside it, so the two sides derive different paths.
  Both go through `getpwuid` (`SocketLocation.realHomeDirectory`), which is not redirected. That
  exact bug once had the helper connecting to a path that did not exist, retrying forever,
  reporting nothing.
- **`sun_path` is 104 bytes and truncates silently.** The container path is long: a default
  install has ~25 bytes of headroom, and a long user name or a network home eats it. Server and
  helper would then bind and connect to different paths with nothing reporting a problem. The
  length is checked explicitly and refused with a sentence. Keep that check.
- **Do not `chmod` the container directory.** It is Apple's. The socket file is `0600`; the
  container's own permissions are left alone, and the sandbox is what actually protects the path.
- **The server writes into another app's container, which requires Full Disk Access.** It already
  needs FDA for `chat.db`, so this is not a new prompt, but the Private API now depends on it
  where it did not before.

### The helper does nothing outside its own app

A dylib constructor runs wherever the dylib is loaded, and that is not only Messages or
FaceTime: `DYLD_INSERT_LIBRARIES` is inherited by every process the relaunched app spawns,
and the package test bundle links the Messages helper, so its constructor ran in SwiftPM's
discovery helper and in the test runner. Each connected to the live server's socket and was
refused with `-67050`, one warning per `swift test`. `HelperHostGuard.shouldRun` is checked
first thing in both constructors: the helper starts only when `Bundle.main.bundleIdentifier`
is its intended app, or when `BLUEBUBBLES_HELPER_SOCKET` is set, which is a test or a
development server that has pointed it somewhere of its own on purpose.

## Peer verification: audit token, never pid

`getsockopt(LOCAL_PEERPID)` looks sufficient and is not: a pid can be recycled between reading
it and asking the Security framework about it, so a check that passes may describe a process that
already exited. A plain TOCTOU race, and the usual way this is got wrong.

Use `LOCAL_PEERTOKEN`, which yields an `audit_token_t` carrying the pid **generation**;
`kSecGuestAttributeAudit` accepts it whole. Verified: 32 bytes, word 5 the pid, word 7 the
generation. Then `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` against a designated
requirement naming `com.apple.MobileSMS` or `com.apple.FaceTime`.

Measurement artifact worth knowing: **`getsockopt(LOCAL_PEERTOKEN)` returns `ENOTCONN` if the
peer has already closed.** Peer identity must be read from a *live* connection, so a probe that
connects, writes and closes proves reachability and nothing else.

### Why not loopback TCP

A loopback listener accepts **any local process**. One that broadcasts outbound actions to every
connected client and matches replies by transaction id lets a rogue process drive the Private API,
read message content in flight, and forge replies.
**Across users, too**, since loopback has no user-based access control.

There is **one transport with one framing** (4-byte length prefix). Adding a second (a TCP
fallback, a routing layer, newline framing) reopens that hole.

And **one vocabulary over it**, typed on both ends: `MessagesHelperAction` and
`FaceTimeHelperAction` in `BBPrivateAPIContract`, with each helper's dispatch switching over
its own enum with no `default`. A command added to the contract does not compile until its
helper handles it. Two enums rather than one because the vocabularies are disjoint, which also
lets the transport pick the target helper from a request's type instead of an argument every
FaceTime call site had to remember.

**Each action is one type**, a `HelperRequest` in `MessagesHelper` or `FaceTimeHelper`
(`Requests.swift`): its action, its budget, its fields' encoding beside their decoding, and its
`Reply` type, whose codec sits beside it too (`Replies.swift`, `WireCodecs.swift`). The client
calls `PrivateAPITransport.perform(_:)` with a request and gets the decoded reply back; each
dispatch line names the request type and makes the bridge call, and `HelperRoute` decodes the
request and encodes the reply. So a request field and a reply field each have one spelling,
one type and one rule for absence, and neither side writes either by hand. A new action is an
enum case, a type, a dispatch line, a client method and a round-trip case; nothing mirrors the
action enum, so there is no switch to forget.

The fields are typed by `WireKey` (also in the contract), every key on the wire: request
fields, reply fields, event fields and the frame envelope. `HelperEventName` does the same for
event names, and `HelperEvent` is the one switch from a name to its payload type in each
direction. `HelperVocabularyTests` scans the files on either side of the socket and fails on a
literal key, a dispatch that reads `request.data` or builds a reply, or a client method that
builds a payload or reads a reply field.

**One value model on both sides.** The helper builds every payload as a `WireObject`, a
`WireJSON` object behind a typed front, and both ends encode with `JSONEncoder` and decode with
`JSONDecoder`. A nil is dropped rather than written as null, and a non-finite `Double` is dropped
the same way, at construction: `JSONSerialization`, which the helper used before, raised an
Objective-C exception for a NaN that nothing in Swift could catch, on Messages' main thread.

`HelperRequestRoundTripTests` sends every action through the real socket to the real dispatch
over a recording bridge, and asserts both that the request arrives as sent and that the client
returns exactly what the bridge answered. `HelperProtocolFingerprintTests` pins every action,
request and reply type, budget, key, event and envelope shape to `HelperProtocol.version`.

### Why not XPC

**The injected dylib cannot be an XPC listener.** `NSXPCListener(machServiceName:)` requires the
name in a launchd `MachServices` array, and the dylib runs inside Messages.app, whose launchd job
belongs to Apple. Only the server could host it, and the server has no launchd job at all: it
starts as a login item, not an agent, so there is no `MachServices` array to put a name in. (When
a launch agent WAS offered the objection was weaker but still fatal: it would have coupled the
Private API to an optional registration and invited launchd to on-demand-launch a second server
instance.) The macOS-14 API-vintage objection no longer applies; reason 1 stands alone.

Transport sits behind the `PrivateAPITransport` protocol, so revisiting this is a contained change.

---

## Version floors and guards

**The helper supports macOS 14 (Sonoma) and newer only**, matching the package's own floor.
Nothing below it needs a branch, a header, or a guard: reference material written for older releases is not a specification, and a check reading
"if macOS ≥ 11 do X else Y" collapses to X.

**Guards are still required at the other end of the range.** macOS 26 introduces IMCore surface
Sonoma lacks and removes surface Sonoma has. Guard with `if #available(macOS 26, *)` **plus** a
runtime `NSClassFromString` / `respondsToSelector` check, because a class can also disappear
*within* a major version.

**A vanished symbol must degrade to a reported unavailability, not a crash**:
`PrivateAPIError.unavailableOnThisOS`, reported distinctly from a method that simply has no
implementation.

Why the findings are recorded **per macOS version**, from the header dumps: a class or selector
can exist on one release and not the next, and a single-column "does this work" table hides
exactly that. **A nil from `NSClassFromString` inside a sandboxed host means "not loaded here",
not "gone"**: `FMFSessionDataManager`, which backs `new-findmy-location`, returns nil inside
Messages.app because `FMF.framework` is not loaded there, and
`docs/headers/macos-26.6.2/FMFSessionDataManager.h` shows it present. Check `docs/headers/`
before concluding a class is absent.

---

## Calling IMCore: always through `IMCoreRuntime`

IMCore ships no headers. Linking against a hand-maintained header dump makes a moved selector a
**link error**, and a link error is a helper that never loads. **dyld reports nothing when it
declines an insert**: Messages simply starts without it, so that failure is invisible and one
moved selector silently costs every Private API feature at once. Runtime lookup degrades one
feature loudly instead.

`IMCoreRuntime` refuses two call shapes that would otherwise crash **Messages itself**. Both were
found by its own tests and both look fine at the call site:

| Mistake | What happens |
|---|---|
| Sending a selector the object does not have | ObjC exception → the user's Messages terminates |
| Right selector, wrong argument count: `responds(to:)` says yes for `sortedArrayUsingSelector:`, and calling it with none passes garbage as a `SEL` | abort |

Tests: `Tests/HelperTests/IMCoreRuntimeTests.swift`, `IMCoreSelectorTests.swift`.

**Every pinned selector carries the releases it is on.** `PinnedIMCoreNames.swift` gives each
one that is not on every supported release a range (`.absentBefore(macOS:)` for a name that
arrived, `.absentFrom(macOS:)` for one that left, read off `docs/headers/`), and
`IMCoreSelectorTests` asserts presence inside the range and absence outside it on whatever
macOS runs the tests, so a ladder rung's claim is checked on every release instead of failing
on the ones below it. The ranges describe the copy the host app loads, which is what the dumps
read; the test host loads the native IMCore, and the two have agreed for every pinned name a
native run has checked. `PinnedIMCoreRangeTests` evaluates the table for 14, 15, 26 and 27
and holds it to what the compat kit's Sonoma and Sequoia runs measured.

### Optional reads record what is missing

Most reads fill one field of a reply, and a field that cannot be read falls back to its
default (`false`, nil, an empty list) rather than failing the request. Written as
`try? IMCoreRuntime.bool(…) ?? false`, that folded "the property is nil" and "this macOS has
no such selector" into one value, so a getter Apple renames produced plausible wrong data with
nothing logged. Such a read goes through `IMCoreRuntime.readObject`, `readString`, `readBool`,
`readInteger`, `readDouble`, `readObjects` or `readSharedInstance` instead. Each answers a
value, a genuine nil, or nil with the miss RECORDED in `IMCoreRuntime.missingSelectors`, once
per class and selector. It records rather than throws: a throw would turn one moved flag into
a failed request, which is worse for the client than the default it relied on.

What counts as a miss is `IMCoreLookupError.isAbsentFromThisOS`: a missing class or selector,
or one present in a different shape. A raise is a refusal from an API that is there and is not
recorded. Where absence is the answer, the read says so: `absence: .expected` for a ladder
rung whose newer rung is read unexcused or an object of several possible classes, and
`absence: .expectedBefore(macOS: 26)` for a getter that arrived in that release, which is
recorded again from that release on.

The list rides the `ping` and every `heartbeat` reply as `missingSelectors`
(`HelperMissingSelectorReport`). `SocketTransport` logs each entry once, at warning, naming the
class and selector; `PrivateAPIRuntime.State.missingSelectors` carries it to the app, whose
Private API status card names them. `CodePatternPolicyTests` counts the `try? IMCoreRuntime`
lines left in `Helper/` (effects whose outcome is unread, and failures reported another way),
and that count may only fall.

---

## Inbound events: the observation ladder

Outbound actions are ordinary method calls. **Inbound events are the hard part**, and swizzling is
a last resort rather than the default approach.

Resolve each event to the **highest rung that actually works**:

| Rung | Approach | Status |
|---|---|---|
| 1 | Observe an IMCore-posted `NSNotification` | **Try first for every event.** In-process, non-invasive, survives selector churn |
| 2 | Register as an additional `IMDaemonListener` | The protocol carries these events; whether a *second* listener can register in a process that already has one is unverified |
| 3 | Swizzle a message-layer method | A fallback. **Mark it as such in code, with the rung-1 and rung-2 attempts that failed** |
| 4 | Swizzle a UI-layer method | Last resort, and **treated as a defect to be replaced**, not a solution |

**There is no rung at all for the outgoing send sound, and the reason is worth keeping.** The
sound is not played by Messages.app: it is played by **imagent**, in
`+[IMDSoundUtilities playMessageSentSoundIfNeeded:]` (IMDaemonCore), which this helper — being
injected into Messages.app — can never reach. Three hooks were built and measured against live
sends before that was established: `IMDaemonController` (a plain `NSObject` with no
`forwardInvocation:`, so an added method is never reached), the `IMDistributingProxy` its
`remoteDaemon` really is, and `-[SMSApplicationSoundHelper playSendSoundForMessage:]` in
ChatKit. All three intercepted zero requests while the Mac audibly played the sound each time.
`-[IMDaemonAnyProtocol playSendSoundForMessageGUID:callerOrigin:]` is a decoy: it names the
sound and the message and is declared identically on 14.6.1, 15.6.1 and 26.5.2, and this send
path never sends it.

What settled it was the system log, not the header dump:

```
imagent [com.apple.Messages:IMDSoundUtilities] read value: [YES] FROM playSoundsKey com.apple.MobileSMS
imagent [com.apple.Messages:IMDSoundUtilities] Play message sent sound type: SMS, for message: <guid>
```

The two levers inside imagent are both wrong for us. `+_isPlaySoundEnabled` reads
`PlaySoundsKey` in `com.apple.MobileSMS` — the Mac-wide Messages "play sound effects"
preference, not something that can be scoped to one send, and a server that wrote it around
each send would leave a person's sounds off for good the first time it crashed mid-send.
`+_soundTypeForMessage:` returns "no sound" for a scheduled-message edit, an SMS downgrade, a
sound already played, and an **auto-reply** — and `isAutoReply` is a real property, stored in
`chat.db` and carried on the v1 wire, so setting it would mute the sound by lying to every
client about what the message is. Somebody who does not want a server Mac chirping turns
Messages ▸ Settings ▸ General ▸ Play sound effects off, which is the same switch imagent reads.

The macOS 26 typing indicator would sit on rung 4
(`CKConversationListStandardCell.setShowTypingIndicator:`), walking
`cell → conversation → chat → guid` through `NSSelectorFromString` inside a `@try`, firing only
while that list cell exists. Observing the UI to recover a signal the message layer stopped
emitting is a fidelity and robustness downgrade. **It is a known defect to replace, not a
pattern to copy.**

**WOULD, not does: rung 4 is not implemented.** It is not a live fallback. There is no swizzling anywhere in `Helper/` —
`method_exchangeImplementations`, `class_replaceMethod`, `class_addMethod`,
`method_setImplementation` and `imp_implementationWithBlock` return zero hits between them —
and `IMCoreBridge` says so in place. Typing observation is rungs 1 to 3 only, which matters
because rung 2 is where an injected handler receives message items, and the registration
handshake reports which rung attached. If typing is missing on a release, that is the ladder
running out, not this fallback failing.

A SwiftLint rule in `.swiftlint.yml` refuses every one of those calls, so rungs 3 and 4 are
a decision to make with the owner rather than code to add: a swizzle would need a runtime shim (an
`@objc` replacement on an `NSObject` subclass with a saved IMP) and a `respondsToSelector` guard
that degrades to "this event stops firing", because a crash in one takes the user's Messages.app
with it.

Run the observation probe on every macOS beta: its rung-3/4 section tells you whether the
selectors a swizzle would hook still exist, and its rung-1/2 section whether the notifications
and listener methods the helper does use are still there. When one vanishes, the event stops
silently and the only symptom is a user saying typing indicators stopped working.

```bash
cd Tools/observation-probe && ./run-probe.sh
```

---

## Barcelona as a reference

[Barcelona](https://github.com/beeper/barcelona) is **Apache-2.0, the same license as
BlueBubbles**, so its source can be used directly with attribution. The hard part of any IMCore
work is knowing which classes and selectors to call, and Barcelona is a working answer already in
Swift.

Three caveats:

1. **Take the IMCore layer, not the architecture.** It runs standalone on an AMFI-disabled
   machine. We want its call sites running *inside* the injected helper.
2. **Expect drift.** It targets the Big Sur / Monterey era. Treat it as a map, not a drop-in,
   especially on Ventura and later.
3. **Vendor selectively, don't depend.** It carries Matrix-bridge concerns irrelevant here. Copy
   what is needed with an Apache-2.0 `NOTICE` entry rather than depending on the whole framework.

---

## The socket protocol

The frame limit, the request and reply envelopes and the protocol version are
`HelperProtocol`, in `BBPrivateAPIContract`, so the server and both helpers read one
definition. Four rules sit on top of it.

- **"Connected" is per helper, and only a registered helper counts.** Ask
  `isConnected(to: HelperHost.messages)` or `isConnected(to: HelperHost.faceTime)`. The one
  any-helper flag, `PrivateAPIRuntime.State.isConnected`, is for a screen summarizing the Private
  API as a whole, and no gate reads it. An open socket that has not sent its `ping`, or whose `ping` was refused, is
  connected to nothing. The Messages roles, the `requires: .privateAPI` route gate,
  `server/info`'s `helper_connected`, the send-backend choice and chat creation all ask about the
  Messages helper. One flag for both once opened every Messages route, and picked the Private
  API for a send, while only FaceTime's helper was there.
- **A switch that is off hands out no client.** `PrivateAPIGatedService` runs when either
  switch is on, and publishes the client with the helpers whose switch is on.
  `AppContext.privateAPIClient()` answers nil unless `enable_private_api` is on, so a
  FaceTime-only configuration sends through AppleScript even while a Messages helper injected
  earlier is still registered; FaceTime reaches the client through
  `AppContext.faceTimeHelperClient()`.
- **A helper from another build is refused at registration.** The `ping` carries
  `protocolVersion`, and the transport registers only `HelperProtocol.version`. Any other
  value, or none, closes the connection unregistered and announces `helperRefused`, which the
  runtime raises as an alert naming both versions. Bump the version whenever an envelope, the
  frame format or what a reply must carry changes; the server reads only the current
  spellings, which is safe only because of this check.
- **A helper that stops answering is noticed once.** Every helper answers `heartbeat` on its
  main actor, and `SocketTransport` sends each registered one a heartbeat every thirty seconds
  with a read's budget to answer (`HelperLiveness`). A helper whose main thread has stopped
  keeps its socket open, so without this each request waited out its own budget to find out.
  One that misses its probe drops out of `connectedProcesses` (so `isConnected(to:)` is false,
  routes refuse at once and a send picks AppleScript) and routing skips it; any reply from it
  restores it. Nothing is announced: the runtime re-injects on a disconnect, and a busy helper
  needs leaving alone.
- **The helper reports what it could not read.** Both helpers' `ping` and `heartbeat` reply
  carry `missingSelectors`: see "Optional reads record what is missing" above.
- **The helper reports what it can do.** The Messages helper's `ping` carries `capabilities`,
  which of the contract's `HelperCapability`s resolved in its own process
  (`HelperCapabilityProbe`: name lookups only, nothing called). The evidence is spelled once,
  in the contract, and the capability catalog takes it from there, so the helper and the
  drift test measure the same thing. A gate asks `PrivateAPICapability.isAvailable`, which
  reads the report first and the catalog's version table only when there is none. The
  capabilities route and the app's features cards both decide from it through one
  `CapabilityConditions`, so a row the API calls `not_resolved_by_helper` is drawn on the
  card as missing from this Mac's Messages, never with a checkmark.
- **Each action has a budget, declared on its request type** (`HelperRequest.budget`):
  `read` (15 s) for state the helper already holds, `query` (60 s) for a read that waits on
  Apple's daemons, `change` (120 s) for anything that changes state. `perform(_:)` uses it. A server-side timeout tells the helper nothing, so a budget decides only how long a
  caller waits; a send keeps the long one because a retry after a spurious timeout is a
  duplicate.

**Only the helper says Messages refused.** `rejectedByMessages` is transient, so a client
retries it. The helper says what else it found at the site that found it: `notFound` (no chat,
message, transfer, file or handle by that identifier) and `invalidRequest` (a malformed chat
GUID, a part index past the end, a mute in the past) are the caller's, never transient and
never retried, and `unavailableOnThisOS` is a selector this macOS lacks, and `unconfirmed` is a send that was made
and whose message Messages did not name. A failure the server
finds itself is `notConnected` (no helper, so the request never left), `connectionLost` (the
helper went away with the request outstanding), `timedOut`, `transportUnavailable` (no socket
could be stood up), `protocolMismatch` (a request or reply the protocol cannot carry, which is
never retried), or a local `BBError` such as `AttachmentStagingError`. All of them reach a v1
client as the same 500 `iMessage Error` through `throughMessages`, as they always did; only the
retry advice, the log level and the sentence differ. After `timedOut`, `connectionLost`
and `unconfirmed` Messages may have done it all the same (`leavesOutcomeUnknown`), which `throughMessages` reports
as `InterfaceError.messagesUnconfirmed`, so a caller that retries can tell them from a refusal.
`MessagesRefusalPolicyTests` fails the build on the case constructed in `BBPrivateAPI`.

---

## Building and verifying

**It must be arm64e.** Messages runs its arm64e slice on Apple Silicon and a plain arm64 dylib
maps nowhere. dyld declines the insert SILENTLY: the app launches, nothing is logged, and the
Private API is just absent, so this is asserted rather than trusted:

```bash
swift build --arch arm64e --product BlueBubblesHelper
lipo -archs .build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib   # want: arm64e
lipo -archs /System/Applications/Messages.app/Contents/MacOS/Messages     # x86_64 arm64e
vmmap "$(pgrep -x Messages)" | grep BlueBubblesHelper
```

**Both packaging scripts build the helpers separately from everything else, and both check the
result with `lipo` before copying**, through the one shared implementation, `bb_build_injected`
in `Tools/helper-build.sh`. `Packaging/build-app.sh` builds them `arm64e + x86_64`
(the app and the CLI stay `arm64 + x86_64`); `Tools/dev-bundle.sh` builds the single slice this
Mac's Messages runs. That second build is load-bearing: a helper taken from the ordinary
`swift build` output is `arm64` and can never load. Both scripts copy BOTH dylibs:
`PrivateAPIGatedService` looks for `libBlueBubblesFaceTimeHelper.dylib` in
`Contents/Frameworks/` by name, and a bundle without it has no FaceTime routes at all.

### Only the bundled helper is injected

**A release build injects the dylib in its own bundle, and nothing can name another.** The
helper runs inside Messages with Messages' access, so whatever names it chooses code. That
is why it is not a setting: a setting can be written by the config file in the home
directory, a row in `app.db` or an imported archive, and anyone who can write one of those
could point Messages at a helper of their own.

A debug build run from `.build` has no bundle, so it is told where its arm64e helper is by a
launch flag, `--private-api-helper <path>` (and `--facetime-helper <path>`), read by
`HelperOverride`. Nothing stores or exports a flag. `HelperOverride.isHonored` is compiled
true under `#if DEBUG` only, so nothing at run time can turn it on; when it is false,
`resolveHelperPath` returns the bundled path before the arguments are read. The release
command-line program refuses to start when given either flag, and the release app, which
cannot refuse its arguments, ignores them and logs a warning. `InjectedHelperChoiceTests`
holds each case and the shape of the switch.

`server/info` reporting `helper_connected: true` is the stronger confirmation: it also proves the
socket handshake, the peer code-signature check and the protocol version check passed, for the
Messages helper.

**The helper's log is in the unified log**, under `com.bluebubbles.helper`; call
`/usr/bin/log`, because zsh has a `log` builtin.
→ [`Helper/AGENTS.md`](../../Helper/AGENTS.md)

---

## Multi-user

Fast user switching means two logged-in accounts, two Messages processes, two helpers, two
servers. **Isolated by construction**: the socket path comes from `getpwuid`, and the app
database, settings, Keychain items, certificates and uploads are all under the user's home.
Injection targets `NSWorkspace.runningApplications`, which is session-scoped. Nothing lives in
`/tmp` or `/Users/Shared`. Keep it that way.

The one genuinely shared resource is the **HTTP port**: `socket_port` defaults to 1234 and binds
`0.0.0.0`, so the second account cannot bind. Unavoidable; the job is to say so clearly rather
than surface `errno 48`.

**Readiness must come from the bind, not from a connect probe.** Connecting to the port cannot
distinguish "I bound it" from "somebody else has it": a second account's server fails to bind,
connects to the *first* account's listener, and reports itself as listening while serving nothing.
`BindingSignal` is driven by Hummingbird's `onServerRunning` callback.
