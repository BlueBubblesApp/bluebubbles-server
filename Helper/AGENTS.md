# Helper

The dylib injected into Messages.app (and FaceTime.app), plus the typed contract it shares with
the server. This is the highest-risk code in the repository: a mistake here crashes **the user's
Messages**, not just us.

**Full rules: [`../docs/agents/private-api.md`](../docs/agents/private-api.md).** Use the
`implement-imcore-method` skill when implementing a stub or chasing a selector.

Selector-level reference: [`../docs/PRIVATE_API_SURFACE.md`](../docs/PRIVATE_API_SURFACE.md),
[`../docs/OBSERVATION_LADDER.md`](../docs/OBSERVATION_LADDER.md),
[`../docs/MACOS_COMPATIBILITY.md`](../docs/MACOS_COMPATIBILITY.md).

## Allocation

**Construct with `IMCoreRuntime.create(_:_:_:)` — class, initializer and arguments in ONE
call.** It delegates to `BBAllocateAndInitialize` in the Objective-C shim. There is no way to
get an uninitialized allocation from Swift, and that is deliberate.

Both halves of the convention have been got wrong here, in opposite directions:

- `+alloc` returns +1, and `perform(alloc)?.takeUnretainedValue()` left it unconsumed while
  ARC added a retain of its own: one permanently over-retained IMCore object per message,
  tapback, sticker, attachment and poll sent, accumulating inside the USER'S MESSAGES.
- `-init…` **consumes** the receiver's +1 — it may return the same object, release the
  receiver and return a different one, or return nil. Fixing the first bug by handing the
  allocation to Swift and initializing it in a second call therefore left Swift holding a
  reference to an object the initializer had already disposed of. Every
  `POST /api/v1/message/attachment` hit it in `-[CKComposition initWithText:subject:]` and
  killed Messages with `EXC_ARM_PAC_FAIL` inside `swift_unknownObjectRelease`. Text sends
  survived the same pattern only because something else happened to hold a reference.

The pattern gets copied, so both had spread. Both halves
now live in a file compiled with ARC, where the ownership is the compiler's to track, and
`AllocationPolicyTests` fails the build on a call that splits them again or names a vended
allocator.

Picking between two initializers (a version ladder) asks the CLASS:
`IMCoreRuntime.instancesRespond(_:to:)`, never an instance that does not exist yet.

## The sandbox decides where the socket goes

Messages and FaceTime are sandboxed and **cannot interact with anything outside their own
container**. Three rules follow, and each one cost a debugging session:

- **The socket lives inside the target app's container.** `SocketLocation.privateAPISocket(for:)`
  resolves it. Application Support and `/tmp` both return `EPERM`; measured.
- **One socket per app.** The restriction is *symmetric*: a socket in Messages' container has
  FaceTime never appear, and vice versa. Routing two apps over one socket cannot work: the app
  that does not own the container is silently absent and every untargeted action is answered by
  the wrong helper with `unknown action`.
- **Never use `NSHomeDirectory()` for a path both sides compute.** It is container-relative inside
  the sandboxed app and absolute outside it, so server and helper derive different paths. Both go
  through `getpwuid` (`SocketLocation.realHomeDirectory`).

`sun_path` is 104 bytes and truncates **silently**: a long user name or a network home eats the
~25 bytes of headroom a default install has. The explicit length check exists for that; keep it.

Peer identity comes from **`LOCAL_PEERTOKEN`, never `LOCAL_PEERPID`**: a pid can be recycled
between the read and the Security-framework call, which is a plain TOCTOU race. The audit token
carries the pid generation and `kSecGuestAttributeAudit` takes it whole.

## It must be arm64e

Messages runs its arm64e slice on Apple Silicon, and a plain arm64 dylib maps nowhere. Build
the helpers only through `bb_build_injected`, never a `swift build` of your own (from the root):

```bash
source Tools/helper-build.sh && bb_build_injected --slices host
```

`lipo -archs` reports `x86_64 arm64e` for both Messages.app and FaceTime.app, so the two dylibs
are built `arm64e + x86_64` while the app and the CLI stay `arm64 + x86_64`. That second build
has one implementation, `bb_build_injected` in `Tools/helper-build.sh`, which asserts the slices
with `lipo` before anything is copied, and which `Packaging/build-app.sh`, `Tools/dev-bundle.sh`
and the observation probe (`Tools/observation-probe/run-probe.sh`) all call; `ToolScriptTests`
fails the build on a helper build or a dylib slice check anywhere else. The
`--private-api-helper` launch flag (`HelperOverride`) names an arm64e build when a DEBUG
server runs from `.build`; a release build never reads it and injects only the helper in its
own bundle. There is no setting for it.

**dyld reports nothing when it declines an insert.** Messages just starts without the helper, so
verify rather than assume:

```bash
vmmap "$(pgrep -x Messages)" | grep BlueBubblesHelper
```

`server/info` reporting `helper_connected: true` is the other confirmation, and the stronger one:
it also proves the socket handshake, the peer code-signature check and the protocol version
check passed. It speaks for the Messages helper only; FaceTime's shows on Home.

**The helper's log is in the unified log.** It logs through `HelperLog` at the default level,
under `com.bluebubbles.helper` (FaceTime's under `com.bluebubbles.facetimehelper`), and both
`log stream` and `log show` find it by subsystem, or by process `Messages` and category
`helper`: measured on macOS 27.0.1 with the helper injected, from "helper loaded" to
"Connected to the BlueBubbles server over the Unix socket". Call `/usr/bin/log`: in zsh, `log`
is a shell builtin, and a bare `log stream` fails with "too many arguments" or, redirected,
writes nothing, which is the likely reason an attempt on 26.5.2 concluded the helper logged
nothing at all. The FaceTime helper's lines arrive the same way (`docs/headers/FACETIME.md`).
If a query comes back empty, check that the helper is mapped (`vmmap`) and connected
(`helper_connected` in `server/info`) before suspecting the logging.

## Always go through `IMCoreRuntime`

Never call IMCore directly. IMCore ships no headers, and linking against a hand-maintained header
dump makes a moved selector a link error, which is a helper that never loads, silently, costing
every Private API feature at once. Runtime lookup degrades one feature loudly instead.

`IMCoreRuntime` refuses two call shapes that would otherwise **crash Messages itself**. Both were
found by its own tests and both look fine at the call site:

| Mistake | What happens |
|---|---|
| Sending a selector the object does not have | ObjC exception → the user's Messages terminates |
| Right selector, wrong argument count (`responds(to:)` says yes for `sortedArrayUsingSelector:`; calling it with none passes garbage as a `SEL`) | abort |

See `Tests/HelperTests/IMCoreRuntimeTests.swift` and `IMCoreSelectorTests.swift`.

**Two doors, and every call goes through one of them inside the exception barrier.** `send`
is `perform`, inside `IMCoreRuntime.guarding`, and takes OBJECT arguments only: it refuses a
selector whose declared argument or return is not an object (`nonObjectArgument`,
`nonObjectReturn`), because `perform` would pass a Swift `Bool` as an `NSNumber` pointer and
read a scalar return as an address. Everything else is `invoke` (and `create`), whose shim
writes each argument by its declared type inside a `@try/@catch`. Every scalar read or write
(`bool`, `integer`, `double`, `number`, `callBool`) is one path over `invoke`, with the return
encoding checked first; there are no typed IMP casts. A C function looked up by name is called
inside `guarding` too. `IMCoreRuntimeBarrierPolicyTests` fails the build on a dispatch outside
one.

**A read whose failure is a default goes through an optional read, never `try?`.**
`IMCoreRuntime.readObject`, `readString`, `readBool` and their siblings answer nil for a
missing selector the way `try?` did, and record it in `IMCoreRuntime.missingSelectors`, which
rides the `ping` and every `heartbeat` reply to the server, its log and the app's Private API
card. A `try?` there made a getter Apple renamed read as plausible wrong data, silently. Say
`absence: .expected` (a ladder rung, a polymorphic object) or `.expectedBefore(macOS:)` (a
getter that arrived in that release) where absence is the answer. The release is the one the
dumps say it arrived in, and the selector is pinned with the same number in
`Tests/HelperTests/PinnedIMCoreNames.swift` (`.absentBefore(macOS:)`), which
`IMCoreSelectorTests` holds on whatever release runs it; `PinnedIMCoreRangeTests` fails an
`expectedBefore` read whose selector is unpinned or pinned with another number. A `@property` line in a dump names
the property, not the getter: `TUCall`'s `callerIDBlocked` is read as `isCallerIDBlocked`.
`CodePatternPolicyTests`
counts the `try? IMCoreRuntime` lines left, which are effects and failures reported another
way; the count may only fall.

**Never look a selector up yourself.** Name selectors as strings and ask `IMCoreRuntime`:
`responds(_:to:)`, `instancesRespond(_:to:)` for an initializer, and for a version ladder
`requireResponding(_:among:)` (or `firstResponding` where running out is a legitimate answer,
such as an optional refresh). A ladder that runs out throws `IMCoreLookupError.selectorMissing`
naming every rung, and that is the ONE answer for a selector this macOS lacks: both helper
boundaries (`IMCoreBridge.translating` and each dispatcher's `perform`) report it as
`unavailableOnThisOS` through `IMCoreLookupError.privateAPIError(method:)`, which keeps a raised
exception a refusal rather than calling it a missing API. Hand-written ladders had
said `rejectedByMessages` (which reads as "try again") or nothing at all.
`SelectorLookupPolicyTests` fails the build on `NSSelectorFromString`, `responds(to:)` or
`class_getInstanceMethod` outside `IMCoreRuntime.swift`, and on a `for … where
IMCoreRuntime.responds(…)` ladder.

## Sending

Every send path ends in `IMCoreBridge.sent(_:to:assignedGUID:sending:)`, which reads the GUID
off the message the path itself sent (an `IMMessage` built here carries one from
`IMMessageBuilder.newGUID`), never off `chat.lastSentMessage`, which is the previous message
until ours lands. A tapback never holds its message on 27, where `-[IMTapbackSender send]`
answers the GUID as a string, so `IMTapbacks.send` hands `sent` the GUID. `sent` refuses an
empty GUID rather than answering one, and every reply is threaded by
`IMThreads.Reply.thread(_:)`, which sets the thread identifier with `try`: a reply that cannot be
threaded is refused, never sent as an ordinary message the client believes is a reply. Do not
write either step out again on a new path.

A message's parts are reached through `IMChatHistory.chatItems(of:)`, never by sending
`_imMessageItem` and `_newChatItems` by hand: it is the one place that knows a one-part message
answers with a bare item and a multipart one with an array.

## Bridging a completion block

Every completion-based IMCore or TelephonyUtilities call, in both helpers, goes through
`HelperShared/CompletionBridge`: `CompletionBridge.start(_:_:leading:shape:finishing:)` invokes
synchronously and throws what the invoke throws, and `CompletionBridge.call` waits as well and
folds a failed invoke into the reply. `CompletionShape` is the block's declared arity, and it
errs towards FEWER parameters: declaring more than the callee passes reads an uninitialized
register as an object and kills the host app. The reply comes back through `ResumeOnce` as a
value, and every wait is bounded; nothing writes a shared box from the daemon's queue. A block
is declared nowhere else: two SwiftLint rules in `.swiftlint.yml` refuse `@convention(block)`
and `unsafeBitCast(` under `Helper/` outside it, at build time.

`ResumeOnce` is the latch under it, never a `withCheckedContinuation` with a hand-rolled lock
and flag: IMCore fires some completions twice (a second `resume` traps), some never, and some
before the wait starts, and it handles all three. An Objective-C object carried across an
isolation boundary (a completion's result, a notification's object) travels in
`IMCoreObject`, the one immutable box, never a private `@unchecked Sendable` of its own.

Shared mutable state is an `OSAllocatedUnfairLock<State>` (`IMCoreRuntime.classCache`,
`HelperSocketClient.connection`, `HelperEventEmitter`, the one event slot both helpers use),
never `NSLock` plus a `var` and never `nonisolated(unsafe)`. There are no
`nonisolated(unsafe)` statics left; a new one is a lock that has not been written yet.

## Startup and logging

Both helpers start through `HelperShared/HelperStartup`: the once-per-process latch, the host
guard, the socket client, an `onLoad` hook on the load path and an `onLaunch` hook deferred to
`didFinishLaunching`. Anything that reaches IMCore or TelephonyUtilities goes in `onLaunch`;
`LoadPathPolicyTests` scans for it. `HelperHostGuard.shouldRun` decides whether a helper starts
(and honors the test socket override); `HelperHostGuard.isRunning(in:)` is the hard check in
front of a call that would abort outside its app, and has no override.

Log through `HelperLog` (`BlueBubblesHelper.log`, `BlueBubblesFaceTimeHelper.log`). Every line
is `.public`, so **a helper log line never interpolates an address, message content, a person's
name or a file path**: a path inside the user's home directory names them. Log a count, a kind,
or an error's domain and code instead. `LogRedactionPolicyTests` tokenizes every interpolation
in a helper log call and fails the build on one.

## Order of work

**Contract first, implementation second.** Add to `BBPrivateAPIContract`, then implement in
`BlueBubblesHelper`. Command NAMES live in the contract too, as `MessagesHelperAction` and
`FaceTimeHelperAction`: two enums because there are two helpers in two processes with two
sockets and their vocabularies do not overlap. Each dispatch switches over its own with no
`default`, so **a command added to the contract does not compile until its helper handles it**.

**An action is one type.** Each is a `HelperRequest` (`BBPrivateAPIContract/HelperRequest.swift`)
in `MessagesHelper` or `FaceTimeHelper` (`Requests.swift`): its `action`, its `budget`, its
fields' encoding (`wire`, what the server writes) beside their decoding (`init(wire:)`, what a
helper reads), and its `Reply` type, whose codec is in `Replies.swift` or `WireCodecs.swift`.
`PrivateAPIClient` builds a request and calls `perform(_:)`, which sends it to the helper its
type names within its budget and decodes the reply; each dispatch line names the request type
and makes the bridge call, and `HelperRoute` decodes the one and encodes the other. Neither
side reads or writes a field or a reply by hand, so neither can be dropped, renamed or
defaulted on one side alone: `HelperVocabularyTests` fails the build on a dispatch that reads
`request.data` or builds a reply, or a client method that builds a payload or reads a reply
field. A required field a payload lacks is `protocolMismatch` naming it.

A new action is: a case in the action enum; its request type (with its reply type, if it is
new); one line in its dispatch switch; the role method on `PrivateAPIClient`; and a case in
`HelperRequestRoundTripTests`, whose coverage check fails without one and which checks both
that the request arrives as sent and that the reply returns as answered. Then bump
`HelperProtocol.version`: `HelperProtocolFingerprintTests` pins every action, key and shape to
it, and fails until the new digest is recorded under the new version.

**Events are typed the same way.** A helper emits a `HelperEvent` case and the server decodes
the frame back into one (`HelperEvents.swift`); each name's payload is one contract type.

**Each helper conforms to its own half of the contract.** `IMCoreBridge` is
`MessagesHelperSurface`: every role but FaceTime's, with no FaceTime member that could only
throw. `FaceTimeHelperBridge` is `FaceTimeControl`, a thin conformance over `FaceTimeBridge`'s
flows. Neither conforms to `PrivateAPIConnection`: connection state is the server's to know.

**The dispatch is a switch of one-liners.** `HelperDispatch.route(for:on:)` is the exhaustive
`switch` over `MessagesHelperAction`, one `HelperRoute` per case naming the request type and the
bridge call; `FaceTimeDispatch.route(for:on:)` is the same over `FaceTimeHelperAction`. Both
are generic over their bridge, which is what lets `HelperRequestRoundTripTests` stand a
recording bridge behind the real socket; the helpers pass `IMCoreBridge.shared` and
`FaceTimeHelperBridge.shared`. A line that does more than wrap the call's result in its reply
type belongs in the bridge: a body written inline in the switch is the 516-line function this
replaced growing back.

## Where do I add…?

| To add | Go to |
|---|---|
| A Private API call | `Helper/BBPrivateAPIContract` first: a case on `MessagesHelperAction` or `FaceTimeHelperAction`; its request type in `MessagesHelper` or `FaceTimeHelper` (`Requests.swift`) with its action, budget, `Reply` and encoding beside decoding; a new reply type in `Replies.swift`; any new field as a case on `WireKey` (never a string literal on either side; a test fails the build on one); the contract method **on the ROLE protocol it belongs to** (`MessageSending`, `ChatMuting`, `FaceTimeControl`, …; `PrivateAPI` composes the role protocols and declares nothing itself). Then one line in the dispatch switch, the client method, a case in `HelperRequestRoundTripTests`, and a `HelperProtocol.version` bump with its fingerprint. Each dispatch is exhaustive over its enum, so the helper side will not compile until you handle it. Go through `IMCoreRuntime`, never IMCore directly |

## Naming

The helper speaks IMCore's vocabulary, and IMCore's names are Apple's: `isMuted`,
`filterCategory`, `horizontalAccuracy` stay exactly as Apple spells them. `PrivateAPIClient`
translating `isMuted` off the wire into `is_muted` in an HTTP response **is the seam working
correctly**. Do not restyle either side.

## Transport

One transport: a Unix-domain socket **inside the target app's own container**, peer verified by
audit token against that app's code signature. A loopback TCP alternative cannot identify its
peer (any local process could connect and drive the Private API) so do not add one.

`PrivateAPITransport` remains a protocol because it is the seam test doubles substitute at
(`Tests/BBPrivateAPITests/StubHelperTransport.swift`). The real socket with a recording bridge
behind it is `HelperRequestRoundTripTests`.

The frame limit, both envelopes and the protocol version are `HelperProtocol`, in the contract,
and the server refuses a helper reporting any other version. Change a request's fields or what
a reply carries and you bump the version (`HelperProtocolFingerprintTests` fails until you do);
a new action declares its `budget` on its request type.

Every helper answers `heartbeat` on its main actor, and the server probes each one on a
schedule (`HelperLiveness`): a helper that does not answer stops counting as connected until
it does. The Messages helper's registration also reports which `HelperCapability`s resolved in
its process (`HelperCapabilityProbe`); the server gates version-dependent features on that
report before the catalog's version table. See "The socket protocol"
in [`../docs/agents/private-api.md`](../docs/agents/private-api.md#the-socket-protocol).

## Finding selectors

Run the observation probe on every macOS beta: its rung-3/4 section tells you whether the
selectors a swizzle WOULD hook still exist. The helper swizzles nothing (`.swiftlint.yml`
refuses it), but a vanished notification or listener selector stops an event the same silent
way, and the only symptom is a user saying typing indicators stopped working.

```bash
cd ../Tools/observation-probe && ./run-probe.sh
```

**Commit what you find.** Header dumps live in `../docs/headers/<macos-version>/`.
