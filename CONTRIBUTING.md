# Contributing to the Swift server

This guide takes you from a fresh Mac to a running server. It is written to be followed
top to bottom without needing to ask anyone a question: if you hit something it does not
cover, that is a bug in this document, and fixing it is a welcome contribution.

**Contents**

1. [Prerequisites](#1-prerequisites)
2. [Clone and bootstrap](#2-clone-and-bootstrap)
3. [macOS permissions](#3-macos-permissions)
4. [SIP and the Private API](#4-sip-and-the-private-api)
5. [Choosing a delivery setup](#5-choosing-a-delivery-setup)
6. [Running in development](#6-running-in-development)
7. [Testing](#7-testing)
8. [Architecture orientation](#8-architecture-orientation)
9. [Building an app bundle](#9-building-an-app-bundle)
10. [CI](#10-ci)
11. [Troubleshooting](#11-troubleshooting)

---


## Licensing: this repository is not Apache 2.0

The Swift server is licensed differently from the legacy Electron server, and the difference
matters before you write any code.

| | License | Commercial use |
|---|---|---|
| Swift server (this repository) | [PolyForm Noncommercial 1.0.0](LICENSE.md) | Non-commercial use free; commercial use by agreement |
| Legacy Electron server (git history) | Apache 2.0 | Unrestricted |

Nothing about the legacy Electron server changed. Its Apache 2.0 grant is irrevocable and we
have not touched it. See [`COMMERCIAL.md`](COMMERCIAL.md) for what the Swift server's terms
mean in practice.

**Pull requests to this repository require a signed Contributor License Agreement.** Read
[`CLA.md`](CLA.md) before you start. The short version:

- You keep the copyright in your work: the CLA is a license grant, not an assignment.
- You grant us the right to sublicense your contribution, which is what lets us offer paid
  commercial licenses. Without it we could not lawfully include your code in one.
- In exchange we are **bound** to keep your contribution available under the project's
  public license. We cannot take your work proprietary-only.

A bot will ask you to sign on your first pull request; it takes one comment and covers
everything you contribute afterwards. If your employer owns your work, they sign
[`CLA-ENTITY.md`](CLA-ENTITY.md) instead.

One thing this does *not* apply to is code you did not write. If you are upstreaming someone
else's patch or vendoring a third-party library, say so in the pull request and identify the
license: do not sign for work that is not yours.


## Test data: never real addresses

No phone number, email address, chat GUID, or message body from anyone's real `chat.db` goes
into this repository: not in a test, not in a fixture, not in a comment. The database is the
user's message history, and a committed sample is permanent.

Use the ranges reserved for exactly this:

| Kind | Use | Why |
|---|---|---|
| Email | `someone@example.com` | RFC 2606 reserves `example.com`; it can never be a real mailbox |
| Phone | `+12025550143` | `NPA-555-0100` through `NPA-555-0199` are reserved for fiction |
| Group GUID | `chat000000000000000001` | Obviously synthetic, and short enough to read |

A test that genuinely needs a live conversation takes it from the environment and skips when
it is absent, rather than hardcoding one:

```swift
@Suite("Live send", .enabled(if: liveGUID != nil))
```

```bash
BB_LIVE_SEND_GUID='iMessage;-;someone@example.com' swift test --filter LiveSend
```

That keeps the repository clean while leaving the end-to-end check reproducible for whoever
has a real account to point it at.

### Addresses are enforced; GUIDs and message bodies are not

`Tests/SourcePolicyTests/TestDataPolicyTests.swift` reads every `.swift`, `.mjs`, `.py`,
`.json` and `.md` under `Sources`, `Tests`, `Helper`, `Tools`, `docs` and `.agents`, plus the
markdown at the top level, and fails if it finds an address that could reach anybody. **The
documentation is scanned on the same terms as the code**, because a prose document is where
an address hides best: it reads as a worked example rather than as data. A `*.local.md` is
the one exemption — globally git-ignored, so it cannot be committed, and it is where a
maintainer's own live test addresses belong. It exists because the rule above had drifted anyway: a
real Gmail address was serving as a worked example in two source files and two tests, another
was in the FaceTime helper, and a phone number with a live area code was in a wire-shape
test. None of that is catchable at review time: an address in a comment looks like
documentation, and a reviewer cannot tell whose it is.

The check asks whether a value **can route**, which is slightly broader than the table above:

| Safe | Why |
|---|---|
| `+12025550143` | `NPA-555-0100`–`0199`, reserved for fiction. **Use this for anything new** |
| `+15555550100` | Area code 555 is unassignable, so nothing behind it routes. This is what the conformance recorder substitutes, which is why the recorded corpus passes unrewritten |
| `+447700900123`, `+442079460958` | Ofcom's reserved drama ranges, for non-NANP cases |
| `someone@example.com` | RFC 2606 |

Exemptions live in that file, each with its reason, and are only for identifiers of a
**service** rather than a person: `gmail.com` where `ContactAccount.infer` keys on it to
recognize a Google account, Google's `iam.gserviceaccount.com`, and this project's own
published contact address in the license files. If you need a new one, add it there with the
reason rather than loosening the rule.


## 1. Prerequisites

| Requirement | Version | Why |
|---|---|---|
| macOS | 14 (Sonoma) or later | The deployment floor. Building on an older release will not work |
| Xcode | **26 or later** | Supplies the macOS 26 SDK, which declares the glass API the app calls |
| Swift | **6.2** | Pinned in [`.swift-version`](.swift-version) |
| Command Line Tools | Matching Xcode | `xcode-select --install` |
| Node | 20+ | Only for the conformance recorder and the existing Electron server |
| Python | 3.10+ | Only for the chat.db fixture generator |

**The Swift version is not arbitrary.** The app calls `glassEffect`, which only the macOS 26
SDK declares, so it needs Xcode 26 (Swift 6.2) to compile at all; GRDB 7's own floor (Swift
6.1) sits below that. The requirement propagates to every contributor and to the CI runner
image. With an older toolchain the first error names a SwiftUI modifier that "does not exist",
which does not obviously point at the cause. See [`DEPENDENCIES.md`](DEPENDENCIES.md).

Verify before going further:

```sh
sw_vers -productVersion            # expect 14.0 or higher
xcodebuild -version                # expect Xcode 26.0 or higher
swift --version                    # expect "Swift version 6.2" or higher
cat .swift-version                 # the pin the above must match
```

If `swift --version` disagrees with `.swift-version`, point `xcode-select` at the right
Xcode and re-check:

```sh
sudo xcode-select --switch /Applications/Xcode.app
```

## 2. Clone and bootstrap

```sh
git clone https://github.com/BlueBubblesApp/bluebubbles-server.git
cd bluebubbles-server/swift
swift build
```

The first build resolves five packages (swift-log, swift-crypto, swift-argument-parser,
GRDB, Hummingbird) and takes a few minutes. Subsequent builds are incremental.

```sh
swift test        # runs the unit suites and the parity harness
```

To work in Xcode, open the package directly: there is no `.xcodeproj` to generate:

```sh
xed .
```

`Package.resolved` is committed. If you need to move a dependency, change the constraint in
`Package.swift`, run `swift package update`, and record the reason in `DEPENDENCIES.md` in
the same commit; not afterwards.

## 3. macOS permissions

The server needs several permissions, and the two required ones fail **silently** when
absent: no error, just nothing happening. That is why the app has a permissions screen
that checks them up front rather than letting you discover the problem later.

| Permission | Needed for | Symptom when missing |
|---|---|---|
| **Full Disk Access** | Reading `~/Library/Messages/chat.db` | No messages ever arrive. The server starts fine and looks healthy |
| **Automation → Messages** | The AppleScript send path, used when SIP is on | Sends fail or hang with no useful error |
| **Contacts** | Showing names instead of phone numbers | Contacts appear as raw addresses |
| **Notifications** | Native alerts for server problems | No banners; in-app notifications still work |

**Accessibility is not required**, unlike the Electron server. It existed only for the
UI-automation scripts, which this rewrite drops.

Full Disk Access has two steps people commonly get half-right:

1. Add the binary in System Settings → Privacy & Security → Full Disk Access.
2. **Relaunch if it still says Denied.** macOS may not apply the grant to a running process.
   When the Permissions page shows it granted, the server has already picked it up.

## 4. SIP and the Private API

The Private API enables reactions, edit/unsend, typing indicators, and group management. It
works by injecting a library into Messages.app, which requires **System Integrity Protection
to be disabled**.

**The server runs fine without it.** This is a supported configuration, not a degraded one:

| Capability | With Private API | Without (SIP on) |
|---|---|---|
| Send text, send attachments, start chats | Private API | **AppleScript** |
| Read messages, chats, handles, attachments | Direct DB | **Identical** |
| Socket / webhook / ntfy / FCM events | Full | **Full** |
| Reactions, edit, unsend, typing, mark read, group management | Private API | Unavailable |

Disabling SIP weakens a real security boundary on your machine. For development you usually
do not need it: only work on the Private API does.

**Why injection rather than talking to IMCore directly?** Because it is the *cheaper* ask.
A standalone process can reach IMCore: Beeper's [Barcelona](https://github.com/beeper/barcelona)
does, but only with **AMFI disabled on top of SIP**, plus a machine-wide XPC policy
downgrade. AMFI-off turns off code-signing enforcement for every process on the machine.
Injecting into Messages.app needs SIP alone, because the injected code inherits
Messages.app's entitlements.

To disable: reboot into Recovery (hold ⌘R at startup, or the power button on Apple
silicon), open Terminal, run `csrutil disable`, reboot. Re-enable later with
`csrutil enable` from the same place.

### Building the helper: it MUST be arm64e

**This is the thing that wastes an afternoon.** On Apple Silicon, Messages.app and
FaceTime.app run their **arm64e** slice. `swift build` produces **arm64**. dyld will not map
a mismatched slice, so the helper never loads:

```
The Messages Private API helper cannot be injected
architectureMismatch(dylib: ["arm64"], parent: ["x86_64", "arm64e"])
```

Build the helpers for that slice explicitly:

```bash
swift build --arch arm64e --product BlueBubblesHelper
swift build --arch arm64e --product BlueBubblesFaceTimeHelper
```

Then point the server at them with a launch flag. These are flags, not settings, and only a
debug build reads them: a release build injects the copy in its own bundle, the release
command-line program refuses to start when given one, and nothing stores them, so no
config file, stored value or imported archive can name the code that runs inside Messages.

```bash
swift run BlueBubblesApp \
  --set enable_private_api=true \
  --private-api-helper "$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib" \
  --facetime-helper "$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesFaceTimeHelper.dylib"
```

**`--arch arm64e` repoints `.build/debug`.** It is a symlink, and an arch-specific build
moves it to `.build/arm64e-apple-macosx/debug`, so `.build/debug/BlueBubblesApp` silently
becomes the arm64e app, or disappears. Once you have built a helper this way, refer to the
server by its full path rather than through the symlink:

```bash
.build/arm64-apple-macosx/debug/BlueBubblesApp
```

Confirm what you actually built before debugging anything else:

```bash
lipo -archs .build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib   # arm64e
```

A packaged build does not have this problem: `Packaging/build-app.sh` produces the universal
dylib that ships in `Contents/Frameworks`. It is only the development loop that has to ask.

## 5. Choosing a delivery setup

There is no single expected configuration, and **Google FCM is optional**. Pick whichever
matches what you are working on:

| Setup | Needs | Good for |
|---|---|---|
| **Socket only** | Nothing | Most development. Desktop clients use this anyway |
| **Webhooks / ntfy** | A URL to POST to | Event fan-out work without Firebase |
| **Full FCM** | A Firebase project | Push notification work specifically |

A socket-only server is a first-class configuration: it starts clean, completes setup with
no Firebase step, and does not warn about the absent ones.

### Setting up FCM

Only needed if you are working on push. **Firebase → Notifications** in the app, where there
are three ways in:

- **Create a project for me.** Signs in through your browser (Google refuses sign-in from an
  embedded web view, so it opens your real browser) and creates a project with locked-down
  rules from the moment it exists. Takes a few minutes; the progress list is the provisioning
  step it is on.
- **Import an existing project.** Pick the service account key and the `google-services.json`.
  Order does not matter: each file is identified by parsing it, not by its name, and both
  land in the Keychain, with the originals deleted.
- **Upgrading from the Electron server.** Its plaintext `FCM/server.json` and `FCM/client.json`
  are migrated into the Keychain on first start and the plaintext copies removed. You get an
  alert saying so.

**"Send Test Notification" is the only thing that proves it worked.** Credentials that parse,
a project that exists and a token that mints all look identical to a broken setup until a
message reaches a device, which needs at least one client registered, so connect the app to
your server first.

The **local callback port 8641 is not adjustable**: `http://localhost:8641/oauth/callback` is
the redirect URI registered against the OAuth client in Google's console, and Google rejects
any redirect that does not match exactly. If something else on your machine holds that port,
sign-in fails with "port unavailable" and the fix is to free the port, not to change it here.

### Do not add a Google contacts sync

The current server has one, and it is a workaround rather than a feature.
`node-mac-contacts` enumerates address-book **containers**:
`containersMatchingPredicate:nil`, then one query per container, and CardDAV accounts do not
reliably appear in that list on macOS, so Google contacts were invisible to it. Fetching them
from Google's People API was how that got worked around.

`ContactsIngestor` does not have the problem. It runs an unfiltered `CNContactFetchRequest`
with `unifyResults = true`, which enumerates the whole store: every account configured in
Contacts.app, CardDAV included. **If a contact is visible in Contacts.app, it is visible to
this server**, so a Google account synced into Contacts needs no special handling, and
`ContactSource` has no Google case. `OAuthFlowTests` asserts no contacts scope is ever
requested, which is the guard against this coming back.

If Google contacts appear to be missing, the cause is upstream of us: the account is not added
to Contacts.app, or its "Contacts" toggle is off in System Settings → Internet Accounts.

## 6. Running in development

Two ways to run it, and **they are not interchangeable**: which one you need depends on what
you are working on.

### The CLI, for server work

```bash
swift run bluebubbles-server --headless --set socket_port=1234 --set password=dev-password
```

Fastest loop, no windows, and everything server-side works: the HTTP API, the socket, chat.db
reads, webhooks, tunnels. `--set key=value` overrides any setting for that run and is
**never persisted**: it layers over the stored value, so your real configuration is safe to
develop against. `--config PATH` reads a YAML file (default `~/bluebubbles.yml`) for anything
you want to keep between runs.

```bash
swift run bluebubbles-server --headless --set log_level=debug   # more output
swift run bluebubbles-server clear-blocklist                   # recover from a lockout
```

### The app bundle, for anything permission-shaped

**macOS grants permissions to a BUNDLE, never to a loose binary.** `swift run` gets a process
with no bundle identifier and no code signature, so TCC has nothing to attribute a grant to: it
never prompts, `authorizationStatus` answers `denied`, and no amount of clicking in System
Settings fixes it. Contacts, Full Disk Access, Automation and notifications are **all**
untestable this way.

```bash
Tools/dev-bundle.sh --run
```

That assembles `.build/dev/BlueBubbles.app` from the current debug build, ad-hoc signs it, and
launches it. Two rules:

- **Launch with `open` (which `--run` does), not by executing the binary from a shell.** A
  shell-spawned process is attributed to your TERMINAL, so it sees the terminal's permissions
  rather than the bundle's.
- **A rebuild invalidates any grant you gave it.** Ad-hoc signatures have no stable identity,
  so TCC's recorded requirement stops matching. The symptom is confusing: `TCC.db` still says
  allowed while the app resolves to denied. Fix:

  ```bash
  tccutil reset AddressBook com.BlueBubbles.BlueBubbles-Server
  ```

  To avoid it entirely, sign with a stable self-signed identity:
  `DEV_SIGNING_IDENTITY="My Dev Cert" Tools/dev-bundle.sh`. Releases never have this problem:
  Developer ID is stable, so a real user's grant survives updates.

### `.env`

Every script under `Tools/` and `Packaging/` loads `.env` from the **current directory** if
one is there, so the identity above can live in a file instead of on every command line:

```
DEV_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)"
BB_VM_SHARE="$HOME/Virtual Machines/shares"
```

Three things are worth knowing, because each has already cost someone an afternoon:

- **Quote a value containing spaces, parentheses or a colon.** Unquoted, zsh reads
  `(TEAMID)` as a glob, aborts the assignment and leaves the variable **empty** — and
  `dev-bundle.sh` treats empty as "sign ad-hoc", so the build succeeds and every TCC grant
  is invalidated. Check the `==> Signing with identity:` line it prints.
- **The environment wins over the file.** `DEV_SIGNING_IDENTITY="…" Tools/dev-bundle.sh`
  still overrides a `.env`, and the loader says which names it kept.
- **`$HOME` and `${HOME}` expand** in unquoted and double-quoted values, not in
  single-quoted ones, exactly as in a shell. `$(…)` and backticks are left as written and
  never executed: the loader expands variable references by hand rather than with `eval`.

`.env` is git-ignored. The loader is `Tools/dotenv.sh`, and `ToolScriptTests` fails the build
if a script under `Tools/` or `Packaging/` does not load it.

### Testing the Private API

The helper must match the slice Messages runs, which on Apple Silicon is **arm64e**, not
arm64, and a plain `swift build` produces arm64:

```bash
swift build --arch arm64e --product BlueBubblesHelper
```

dyld does not report declining a mismatched library. Messages simply starts without it, so
verify the injection rather than assuming it:

```bash
vmmap "$(pgrep -x Messages)" | grep BlueBubblesHelper
```

`server/info` reporting `helper_connected: true` is the other confirmation, and the one that
proves the socket handshake and peer code-signature check also passed.

**The helper logs to the unified log**, under `com.bluebubbles.helper` (FaceTime's under
`com.bluebubbles.facetimehelper`), so `log stream` and `log show` both find it. Type
`/usr/bin/log`, not `log`: in zsh, `log` is a shell builtin. If a query comes back empty,
check that the helper is mapped (`vmmap`) and connected before suspecting the logging.

**Develop against a fixture database, not your own messages:**

```sh
python3 Tools/chatdb-fixtures/generate.py --out Tests/BBIMessageTests/ChatDBFixtures
```

That writes `chat-sonoma.db`, `chat-sequoia.db`, `chat-tahoe.db` and `chat-golden-gate.db`: deterministic
databases carrying direct and group chats, an attachment, a reaction, a threaded reply, and
an edited message. Regenerating produces byte-identical output, so they never show up as
noise in a diff.

## 7. Testing

```sh
swift test                                   # everything
swift test --filter BBSettingsTests          # one suite
```

An opt-in pre-commit hook runs the checks a commit can afford in about a second (format on
the staged Swift files, the package graph, the generated docs, the workflow policy and the
version agreement), and never a build or `swift test`. Enable it with
`git config core.hooksPath Tools/hooks`, and skip it for one commit with
`git commit --no-verify`. What it runs is under "The pre-commit hook" in
[`docs/agents/workflow.md`](docs/agents/workflow.md#the-pre-commit-hook).

**The parity harness is the important one.** It replays fixtures recorded from the Electron
server and diffs the answers **in both directions**: an added key is reported exactly like a
missing one. That is what mechanically enforces the compatibility contract instead of relying
on everyone remembering it.

**In both directions, but not strictly.** The replay compares with `DiffMode.shape`, which
keeps keys, types and the literal strings that *are* the contract (`status`, `message`,
`error.type`) and drops the rest. It has to: the fixtures were recorded against a Mac holding
real conversations and the replay runs against three synthetic chats, so no count, GUID,
address or body text can agree.

Value-level parity is a different tool and a different input. `bb-parity` asks two **live**
servers the same questions on one Mac and diffs the answers with `DiffMode.strict`, which
compares values too. It reads no fixtures — the recorded corpus proves the Swift server matches
what the Node server said when they were recorded, and `bb-parity` proves it matches what the
Node server says on the day:

```sh
swift run bb-parity \
  --reference http://localhost:1234 --candidate http://localhost:1235
```

Recording fixtures requires a running Electron server on a real Mac:

```sh
# Terminal 1: the Electron server on its usual port
cd electron && npm start

# Terminal 2: the recorder in front of it, from the repository root
node Tools/conformance-recorder/record.mjs --from node --out Fixtures/http
```

`--from` is required and is written into every fixture as `recordedFrom`. Record this
repository's server with `--from swift`; a response that contradicts the flag is not written.

Then point a client (the Flutter app, `curl`, anything) at the recorder's port (1235) in
place of the server's (1234) and exercise it. Every exchange is written as a fixture.

**The corpus is committed**, at `Fixtures/http/`, and that is only safe because the recorder
scrubs on the way in: `--scrub` is on by default and replaces personal data while preserving
the shapes the diff depends on. Nothing downstream re-checks those files, so a corpus recorded
with `--no-scrub` would carry real addresses and message text into git with no test to stop it.
`TestDataPolicyTests` scans `Sources`, `Tests`, `Helper`, `Tools`, `docs` and `.agents` — the
corpus is not among them.

Both tools self-test without a server or a network, and CI runs both:

```sh
node Tools/conformance-recorder/selftest.mjs
python3 Tools/chatdb-fixtures/generate.py --self-test
```

### Replay tiers: what a fixture is allowed to reach

Replaying a recording means **making the call again for real**. The first run of the harness
locked a developer's Mac and restarted Messages, over a remote session, because `mac/lock` and
`mac/imessage/restart` are in the corpus. The guard was a flat deny-list, and it was right
about the danger and too coarse about the cause.

The harness is already sandboxed in two of the three directions: its `app.db` is in memory and
its `chat.db` is a temporary copy. What is not sandboxed is anything leaving the process. And
the Private API is a third case again — the replay publishes a `FailingPrivateAPI` double, a
struct with no socket and no IMCore whose members throw unless a closure or a success-set entry
says otherwise, so a route gated on `requires: .privateAPI` reaches that double and stops.

So how far a fixture reaches is a ladder (`ReplayTier`), set by one environment variable:

| `BB_PARITY_TIER` | Reaches | Fixtures compared |
|---|---|---|
| unset, or `harness` | the in-memory `app.db` and the `chat.db` copy | 61 |
| `stub` | the above, plus the Private API double | 70 |
| `live` | Messages through AppleScript, FindMy, the system | **not built** |
| `never` | nothing admits it, at any tier | — |

```sh
swift test                              # harness tier: what has always been replayed
BB_PARITY_TIER=stub swift test          # plus every Private-API-gated route
```

Four things about it are deliberate, and each prevents a specific failure.

**The default is unchanged.** An unset variable replays exactly what the flat deny-list
replayed. `FixtureReplay.isDestructive` still answers that default-tier question, which is what
`ReplayDenyListTests` and `DenyListedShapeCoverageTests` assert against, so widening the ladder
did not weaken either.

**The classification is derived, and fails closed.** `ReplayTierSelection.routeReach` reads
every route in `RouteCatalog` and places it from the route's own metadata: the method, the
`requires: .privateAPI` gate, and its handler. A route that gains or loses the gate moves tier on
the next build with nothing to remember, a new write starts at `live` until someone names it as
server-local, and a path no route serves is `never`. `ReplayTierSelectionTests` asserts that
every route is classified and that no route that can send is ever admitted.

**A bad value fails the suite rather than falling back.** `BB_PARITY_TIER=live` names a rung
that is not built; anything else is not a rung at all. Either refuses, because a run that
quietly dropped to the default would report a pass over routes it never replayed.

**Every run says what it covered**, since a default run and a `stub` run otherwise look
identical in a log:

```
fixture replay: BB_PARITY_TIER=stub
  compared 70 of 117 v1 fixtures
  0 withheld by the tier
  22 never replayed: they act on this Mac
```

Raising the tier the first time found four v1 contract breaks: `POST` and `DELETE
/chat/:guid/typing`, `DELETE /chat/:guid` and `POST /chat/:guid/leave` all answered the default
`"Success"` where the reference sends its own sentence. None was reachable before, because
`SuccessMessageTests` is forward-only by design and the replay denied every helper-backed route
outright.

**Adding an operation to the double.** A route admitted at `stub` still needs the double to
answer, or it degrades to a refusal. Void operations go in `FailingPrivateAPI.VoidOperation` and
are switched on per run by `ReplayTierSelection.succeedingOperations`. Two rules:

- **Only where the reference recorded a success.** Three of the helper fixtures record a 500
  *from the reference*, and a double that succeeded there would manufacture agreement instead of
  finding a difference.
- **Not for an operation the route waits on.** `notify`, `edit` and `unsend` do not merely call
  the helper: they wait for a column on the row to move. Admitting one through the plain success
  set makes the call return and the wait run to its timeout. Those have closures (`onNotify` and
  friends) so a test can supply the side effect.

Anything the tier admits and still cannot match belongs in `replay-baseline.json` with a
`TIER/` reason, which the ratchet then holds.

→ [`docs/TESTING.md`](docs/TESTING.md) § "The parity harness" for what each suite asserts.

### `Package.swift` must match the imports

`python3 Tools/package-graph/check.py` fails the build if a target declares a dependency it
never imports, or imports a module it never declares. Both are invisible to the compiler: a
dead edge silently widens what a target is *allowed* to import, and an undeclared import
compiles only while some other target happens to pull the module in.

It also fails the build when a target reaches, directly or through any other target, a module
its layer must not: the domain layer reaching the HTTP transport, the HTTP layer reaching
`chat.db`, a leaf such as `BBCore` reaching anything at all. The rules are the `LAYERS` table
in the script, each with its reason, and the failure prints the path so you can see which edge
to cut. A path that has to stay goes in `LAYER_EXCEPTIONS` beside it, with why.

Run it after touching any `import`. `--self-test` exercises the scanner and the layer check.

### The route table fixture

`Tests/CompatibilityTests/RouteTableTests.swift` diffs our route table against the Electron
server's: in both directions, so an **added** route fails exactly like a missing one. That
is what keeps "additive and default-off" honest: the token endpoints have to 404 rather than
401, and a test is the only thing that reliably enforces it.

The fixture is generated from the reference's route registrations rather than hand-written, because a
hand-maintained route list drifts within a week:

```sh
python3 Tools/route-table/extract.py /path/to/node-server
```

Run it whenever the Electron route table changes. If you add a route to
`RouteTable.groups` that does not exist on the Electron server, the test fails and the fix
is to move it to `AdditiveRoutes`, which the composition root mounts explicitly.

Some things can only be tested on a real Mac: Private API, permissions, AppleScript. CI
covers everything else, so a green PR is meaningful but not sufficient before a release.

### The observation probe

`Tools/observation-probe` is a read-only dylib you inject into Messages.app to work out how
each inbound event should be observed; see [`docs/OBSERVATION_LADDER.md`](docs/OBSERVATION_LADDER.md).
It observes only: no swizzles, no mutation, nothing sent. Needs SIP disabled, like the
Private API itself.

```sh
cd Tools/observation-probe && ./run-probe.sh
```

Worth running on every macOS beta even outside the investigation: its rung-3/4 section tells
you whether the selectors the shipping helper swizzles still exist. When one vanishes, the
helper silently stops delivering that event and the only symptom is a user saying typing
indicators stopped working.

## 8. Architecture orientation

Read [`AGENTS.md`](AGENTS.md) first: particularly **the compatibility
contract**, which governs every decision here.

### Working with a coding agent

The instructions are the same for every tool and for people, and there is one copy of each:

| Path | What it holds |
|---|---|
| `AGENTS.md`, at the root and in a module's directory | The rules for the whole tree, and for that module |
| `.agents/skills/` | Checklists for the multi-step jobs |
| `docs/agents/` | One page per subsystem, and the decisions behind it |

Edit those. Two things only point at them, for tools that look elsewhere: each `CLAUDE.md` is a
one-line import, and `.claude/skills/` is links. A new `AGENTS.md` or skill needs its pointer,
and `DocumentationDriftTests` fails without it. `.codex/config.toml` raises Codex's limit on how
much of the `AGENTS.md` files it reads. If your tool finds none of this by itself, point it at
the root `AGENTS.md`.

### The one rule

Client compatibility outranks everything else, including security hardening. A
default-configured server must present the same route table, the same response envelopes and
the same event payloads as the server it replaces. Anything that would require a client to
behave differently ships behind a setting or is deferred.

`Tests/CompatibilityTests` enforces this by diffing recorded fixtures **in both directions**: a
missing key is the break, and an added key fails until it is declared in `acceptedDifferences`
(`Sources/BBParity/ResponseDiff.swift`).

### Repository layout

Every target under `Sources/` has a row, saying what it is for, in the module table of
[`docs/agents/architecture.md`](docs/agents/architecture.md#modules); a test fails the build
on a target without one. The helper's targets are described in
[`Helper/AGENTS.md`](Helper/AGENTS.md).

| Path | What it is |
|---|---|
| `Sources/` | The server, the app, the CLI and the tools, one directory per target |
| `Helper/` | The contract shared by the server and the injected helper, and the helpers injected into Messages.app and FaceTime.app |
| `Tools/` | Conformance recorder, chat.db fixture generator, Private API header tooling |
| `Tests/` | The suites, including the compatibility harness described above |
| `Fixtures/` | The recorded request/response corpus the parity tests diff against |
| `Packaging/` | Build, sign, notarize and disk-image scripts, and `VERSION` |
| `Artwork/` | Brand artwork. `Artwork/Icons/` holds every icon size and its editable sources |
| `docs/` | Subsystem references, the API spec, and the macOS header dumps |

The legacy Electron/TypeScript server was removed from this branch once its frozen v1
contract was captured in `Fixtures/` and `Tests/CompatibilityTests/Fixtures/`; its full source
history remains in git. Its v1 wire is the frozen contract; its code is not.

### Where do I add…?

The table lives in one place: [`AGENTS.md` § "Where do I add…?"](AGENTS.md#where-do-i-add),
which `WhereToAddPolicyTests` holds to the tree.

### Never construct `Process`: use `Subprocess`

`BBCore/Subprocess.swift` is the only place that runs a child process to completion. A module
that builds its own `Process()` re-decides the same four things: whether to drain the pipe
before waiting (getting it wrong deadlocks past 64 KB), whether to detach stdin (`unzip`
prompts when an archive contains a name that already exists), whether to have a timeout at
all, and whether the blocking wait happens on a cooperative-pool thread.

`Subprocess.run` is async and takes a **required** timeout: no default, deliberately, so
the decision is made once per call site rather than forgotten. There is no blocking form.
`launch` starts something and does not wait. A tool it runs has to be part of a stock macOS:
the `xcode-select` stubs (`sdef`, `lipo`, `git`) offer a person a developer-tools install
instead of running, `sdef` needs a full Xcode on top of that, and `StockToolPolicyTests` checks
each one.

`BBProxy/DaemonProcess` is the exception and stays one: supervising a long-running tunnel
needs streaming output, readiness signals, its own process group and a termination handler,
none of which belong in a run-to-completion helper.

### External programs are declared, never fetched by hand

Four connection methods run someone else's binary: ngrok, cloudflared, zrok, Tailscale, and
none of them contains any downloading code. Each declares a `ManagedToolDescriptor` in its
manifest (`BuiltInTools`) and asks `AppContext.tools` for a path; `BBTooling` does the rest.
Three sources are expressible: a GitHub release, a rolling URL, and a MacPorts archive, and
the third exists because Tailscale publishes no standalone macOS daemon: `BBTooling` reads
MacPorts' package server directly, without `port`, and checks each archive's signature against
MacPorts' key, which ships inside the app.

That split is not tidiness either. A downloader compiled into a service is behavior its
manifest cannot show, and the manifest is where a service says what it will run, which is what
the user is shown before enabling it. If you find yourself adding a `URLSession` call to fetch a
binary, the declaration is missing something; add it there.

Four rules the code enforces and you should not work around:

- **The default install is the recommended version, not the newest.** Each tool descriptor
  declares the version it was tested against (`RecommendedBuild`), and that is what installs. A newer vendor
  build is shown, never pushed, and never notified about: the only notification is the
  recommendation itself moving, because that one means somebody tested it. Bumping a pin is a
  release step; a stale one falls back to the current release and says so on the page.
- **Never update a tool automatically.** The tool is usually the tunnel; the tunnel is the only
  route to the machine; the user is not at the machine. Check, report, offer.
- **Verify before adopting.** Checksum where published, Developer ID signature where the vendor
  signs, and pin the signing team after the first install. The `current` symlink moves last, so
  a failed install leaves the working one alone.
- **Keep the offline path.** A user configuring a tunnel may have no working connection:
  frequently that is why, so a binary they already have must remain usable.

### Controllers are thin; the interfaces layer is where logic lives

`BBInterfaces` holds one interface per domain: the message family (`MessageReader`,
`MessageSender`, `MessageEditor`, `SendLaterInterface`, `PollInterface`,
`AppBalloonInterface`), `ChatInterface`, `HandleInterface`, `AttachmentInterface`,
`AdminInterface`, `ScheduleInterface` and the rest, vended together as `ServerInterfaces` and
reached through `AppContext.interfaces()`. `ContactInterface` is the exception: it needs no
Full Disk Access, so the composition root builds one instance outside that bundle
(`ContactInterfaceProviding`). A controller parses its
request, calls one of them, and returns: anything resembling a decision belongs one level
down.

That is not tidiness. The same methods serve the HTTP routes, the legacy socket commands and
the SwiftUI app, and sharing them is what makes a message channel per operation between the
UI and the server unnecessary. An Electron UI needs one because it has no other way to reach
the business logic, so every operation needs a hand-written channel on both sides. Logic
written into a controller is logic the app cannot call, and it comes back as one more
channel.

A concrete test of whether you have it right: could the SwiftUI settings window call this
without going through HTTP? If not, it is in the wrong place.

**The read methods return rows, not JSON.** `message.query` hands back
`[MessageProjection]` (a row plus whatever relations the query asked for) and the
controller calls `interfaces.message.serialize(_:query:)` to get the wire form. Chats,
handles and attachments work the same way.

The controller CALLS the serializer; it never writes one. A projection lives beside the type
it projects, as a `static` on the interface or a `json` on the record, and an interface's
operations return typed values, never pre-serialized `JSONValue`. Returning JSON meant the app
could not use the layer: it would either parse the server's own JSON back by string key
(`metadata?["mimeType"]?.stringValue`, which is unchecked and silently becomes nil if a key is
renamed), or someone would add a typed twin next to the real method, and the layer would end up
speaking two vocabularies.

Absent-vs-null is not your problem when you do this. Whether a field appears at all is
decided by `SchemaProfile` inside the serializer, not by whether a value is nil, so moving
the serializer call does not change the bytes. The parity fixtures prove it either way.

### Two ways to run the server, and they are not interchangeable

`BlueBubblesApp` is the SwiftUI app that ships in the bundle. `bluebubbles-server` is a CLI
that links no AppKit. Both are built, and the CLI ships **inside** `BlueBubbles.app` so it is
covered by the same signature and notarization ticket.

`--headless` on the app sets `NSApplication.setActivationPolicy(.accessory)`, which means
"no Dock icon, no app switcher entry" with the menu bar intact (`.prohibited` would hide every
way the app can present itself). It does **not** mean "no GUI session".
`App` goes through `NSApplicationMain`, which needs a WindowServer connection: launched
detached from a login session the app binary exits before it logs anything, while
`BlueBubbles.app/Contents/MacOS/bluebubbles-server` serves requests normally from the same
bundle.

So: a launch **agent** in a user session can run either. A launch **daemon**, a headless Mac,
or CI must use the CLI.

### The settings screen is generated: do not write a view for a setting

Declaring a `Setting` with a `presentation:` and adding it to `Settings.renderable` is the
whole job. `SettingRow` renders every control type from the descriptor, including validation
errors and the "set on the command line, not editable here" state.

`Settings.renderable` is hand-written because Swift cannot enumerate a type's static members.
`RenderableSettingsTests` is what keeps it honest: it fails when a setting declares a
presentation and is missing from the list, which is the omission the generated screen exists
to prevent. It has already caught two settings whose keys were never added to
`Settings.allKeys` either.

### Adding an IMCore method

Contract first: the method on its role in `BBPrivateAPIContract/PrivateAPI.swift`, the request
as a case on `MessagesHelperRequest` with its encoding and decoding in `Requests.swift`, then
the dispatch case and the `IMCoreBridge` body. `HelperRequestRoundTripTests` fails until the new
action has a case there. The `implement-imcore-method` skill walks the order.

**Always go through `IMCoreRuntime`.** IMCore ships no headers, and the shipping ObjC helper
gets around that with a hand-maintained header dump per macOS release: where a moved selector
is a link error, and a link error is a helper that never loads. dyld reports *nothing* when it
declines an insert, so that failure is invisible: Messages just starts without the Private API.
Looking selectors up at runtime instead degrades one feature loudly rather than all of them
silently.

`IMCoreRuntime` refuses three calls that would otherwise crash **Messages itself**, not just
the helper. All three were found by its own tests, and all three look fine at the call site:

| Mistake | What happens |
|---|---|
| Sending a selector the object does not have | ObjC exception → the user's Messages terminates |
| Right selector, wrong argument count: `responds(to:)` says yes for `sortedArrayUsingSelector:`, and calling it with none passes garbage as a `SEL` | abort |
| Right selector and arity, non-object return: `perform` reads `count`'s `NSUInteger` as a pointer, so an array of 2 becomes address `0x2` | segfault |
| Calling IMCore off the main queue | `dispatch_assert_queue()` traps: **uncatchable**, Messages dies |

So: object arguments and object returns via `send`, which refuses a selector declaring
anything else; `BOOL` via `bool`, integers via `integer`, doubles via `double`, `BOOL`
arguments via `callBool`; and anything else (three or more arguments, a completion block, a
mixed signature) via `invoke`. Every scalar door is `invoke` underneath, which goes through
`NSInvocation` inside the exception barrier and writes each argument by its declared type. A `BOOL` passed through `perform`
arrives as the boxed `NSNumber`'s pointer, and every non-null pointer is truthy: a typing
indicator that can only ever turn *on*. A `double` read through `perform` is worse: a
latitude of 37.33 becomes an address in the low four billion.

**Completion blocks are handled for you.** `BBInvoke` copies any block argument before the
invocation retains it, so a call site just passes
`unsafeBitCast(block, to: AnyObject.self)` like any other object. The reason is the ordinary
Objective-C rule: a block stored beyond the caller's scope must be copied, and IMCore's
completions are stored and fired later, but note the measured caveat: **Swift does not
produce stack blocks**, so this was never a live crash in this codebase. It is discipline at
an `unsafeBitCast` boundary. `BlockArgumentTests` labels which of its cases are
characterization rather than regression guards, and says why.

None of the IMCore call sites can be tested without Messages.app and SIP disabled.
`IMCoreRuntimeTests` covers everything underneath them, which is where the crashes live.

### Find the selectors first, and commit what you found

`Tools/private-api/dump-headers.sh` reads the Objective-C **runtime** on the machine you run it on
and writes `docs/headers/macos-<version>/`. Run it before porting anything new, add the class
names you need to its list, and commit the output: the diff between two versions' directories
is the answer to "what did Apple move this time".

Do **not** work from the Objective-C helper's `FM*.h` / `IM*.h` files. They are `ktool` dumps
of an iOS 16 SDK and they have drifted: they describe `FMFSessionDataManager`, which does not
exist on macOS 26, and omit `IMFindMyHandle`, which does. A probe written against them
concluded FindMy was unreachable from inside Messages, which was wrong and cost a release.

Two lessons from that, both cheap to apply:

- **A missing class means the capability MOVED, not that it is gone.** Look for the wrapper
  Apple introduced: `IMFMFSession` had been sitting in IMCore the whole time.
- **Do not probe for a notification name with `dlsym`.** IMCore builds these from `@"…"`
  literals rather than exporting symbols, so a symbol lookup reports absent for a
  notification that fires constantly. Search `__TEXT,__cstring` instead.

### Testing the FaceTime helper against a real FaceTime.app

The FaceTime helper is a SEPARATE dylib (`BlueBubblesFaceTimeHelper`) injected into
FaceTime.app, because TelephonyUtilities' call machinery is registered by FaceTime.app and
traps in any other host. It connects to its own socket, `private-api.sock` inside
FaceTime.app's container, as the Messages helper does inside Messages'; the server binds one
listener per app and routes FaceTime actions to whichever helper connected on FaceTime's.

Because the server binds FaceTime's listener whether or not it injected FaceTime, you do
**not** need the server to inject it to test end to end: inject it manually and the running
server will route FaceTime REST calls to it:

```bash
# arm64e, like Messages: a plain arm64 dylib maps nowhere and FaceTime starts without it.
swift build --arch arm64e --product BlueBubblesFaceTimeHelper

# 1. Run the server with the Private API on and the FaceTime feature flag enabled.
swift run bluebubbles-server --headless \
    --set enable_private_api=true \
    --set feature_facetime_enhanced=true \
    --private-api-helper "$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib"

# 2. In another shell, inject the FaceTime helper into FaceTime.app by relaunching it with
#    the dylib inserted. (SIP off + library validation disabled, same as Messages.)
osascript -e 'quit app "FaceTime"'; sleep 1
DYLD_INSERT_LIBRARIES="$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesFaceTimeHelper.dylib" \
    /System/Applications/FaceTime.app/Contents/MacOS/FaceTime &
```

Confirm it loaded and reached the private APIs:

```bash
vmmap "$(pgrep -x FaceTime)" | grep FaceTimeHelper                 # dylib mapped?
/usr/bin/log stream --predicate 'subsystem == "com.bluebubbles.facetimehelper"'  # what it says
curl -s "http://localhost:1234/api/v1/server/info?password=…" | jq .data.detected_helpers
# ^ com.apple.FaceTime should be in the connected processes

# The proof that the TU private APIs are reachable via the dyld: mint a link.
curl -s -X POST "http://localhost:1234/api/v1/facetime/link?password=…" | jq .
```

A successful `link` response means the injected helper stood up a registered
`TUConversationManagerXPCClient` inside FaceTime.app and called
`generateLinkWithInvitedMemberHandles:…`: i.e. the private APIs work through the dyld. If the
helper is not injected, the same call reports "the com.apple.FaceTime helper is not connected"
rather than misrouting to Messages.

Server-managed injection + FaceTime.app supervision (keeping it alive against
`NSSupportsAutomaticTermination`) is a separate piece: until it lands, inject manually as
above.

### Testing the Private API against a real Messages

Needs SIP disabled. Everything else in the server works without it.

```bash
# Messages runs its arm64e slice on Apple Silicon. A plain arm64 dylib maps nowhere and
# dyld reports NOTHING: Messages just starts without the helper.
swift build --arch arm64e --product BlueBubblesHelper

swift run bluebubbles-server --headless \
    --set enable_private_api=true \
    --private-api-helper "$PWD/.build/arm64e-apple-macosx/debug/libBlueBubblesHelper.dylib"
```

The server quits and relaunches Messages to inject. Confirm it worked:

```bash
vmmap $(pgrep -x Messages) | grep BlueBubblesHelper          # mapped?
/usr/bin/log stream --predicate 'subsystem == "com.bluebubbles.helper"'  # what the helper says
curl -s "http://localhost:1234/api/v1/server/info?password=…" # helper_connected
```

**Messages is sandboxed, and that decides the transport.** The helper cannot reach a Unix
socket outside Messages' container, so the server binds one inside it, and the helper connects
to nothing else: there is no loopback TCP fallback, because a loopback listener accepts any
local process. The reasoning and the peer check are in
[`docs/agents/private-api.md`](docs/agents/private-api.md).

**IMCore calls must be on the main thread, and this is enforced by the type system rather
than by remembering.** `IMCoreBridge` and `HelperDispatch.perform` are `@MainActor`, so the
compiler puts every IMCore call on the main actor. Do not remove those annotations to make a
call site simpler: IMCore asserts its queue with `dispatch_assert_queue()`, and the failure
is `EXC_BREAKPOINT`, not an exception: `@try/@catch` cannot catch it and Messages dies. A send
from a task thread delivered the message and *then* crashed Messages.

The Objective-C helper never hit this because its socket library was built with
`delegateQueue:dispatch_get_main_queue()`: it got main-thread execution for free and never
had to state it. Swift concurrency runs tasks wherever the pool puts them, so we state it.

Do **not** reach for `DispatchQueue.main.sync` instead. That was the first attempt: it blocks
a helper thread on every call, and it deadlocks under `swift test`, because a test host runs
the test executor on the main thread and nothing drains the main queue. `await` on a
`@MainActor` type suspends rather than blocking, which is why it works in both places.

Two more consequences worth keeping in mind when working on the helper:

- **Foundation's directory APIs lie inside the sandbox.** `NSHomeDirectory()` and
  `FileManager.urls(for: .applicationSupportDirectory)` return container-relative paths.
  Anything the server and helper both need to agree on goes through `SocketLocation`, which
  uses `getpwuid`.
- **`NSLog` is useless here.** From an injected dylib it reaches stderr and nothing else, and
  a GUI app launched by `open` has no readable stderr, so a broken helper is
  indistinguishable from an absent one. Log through `HelperLog`, which reaches the unified
  log.

**Use a test conversation.** Typing indicators and read receipts are visible to the other
party, and the corpus that drives them is addressed by chat GUID: it is very easy to point
one at a real conversation by accident.

### Two rules that are easy to get wrong

**Logging never notifies.** `logger.error(...)` writes a log and nothing else. A
user-visible notification is an explicit `alerts.raise(...)`. The Electron server conflates
these, which is why every internal error becomes a notification carrying only a string.

**Removing a field from a v1 response is the break; adding one is drift.** The parity diff
reports an extra field, so an addition you meant goes in `acceptedDifferences`
(`Sources/BBParity/ResponseDiff.swift`) with a line saying what it is, and it becomes a contract
the moment a client reads it. See rule 1 in `AGENTS.md`.

**Route order is behavior, not style.** Routes register in declaration order and the first
match wins, so `:guid` catch-alls come last within a group and `PUT /contact/:id` precedes
`GET /contact/external/:externalId`. Reordering the table for tidiness silently routes
requests to the wrong handler: a 200 with the wrong body, not a 404, which is why it can go
unnoticed for a long time. `RouteOrderingTests` pins the cases that have actually bitten.

**Path parameters come from the router, not from the path.** `pathParameters` is populated
from Hummingbird's own match in `HTTPAPIBuilder.buildRouter`. Do not re-derive it by splitting
`request.path` against the template: that is a second implementation of matching the router
already did, and the one case where the two disagree is a route that reads the wrong segment
and returns a 200. This was broken for real: the dictionary was declared, threaded through,
and never filled, so every `:guid` and `:id` route answered `400 missing path parameter`. It
compiled, the server reported every route mounted, and no test caught it. `PathParameterTests`
now runs a real listener against it.

**Percent-decode once.** `requirePathParameter` decodes; the dispatcher does not. A chat GUID
is `iMessage;-;+15555550101` (semicolons, a plus, usually an `@`) so a handler reading
`pathParameters` raw looks up the encoded form and finds nothing. Decoding in both places
turns a literal `%2F` in an address into a path separator.

**A view never calls HTTP.** A view reaches the server through `AppModel` and its facades,
which call the same interfaces the HTTP controllers call, in the same process; the rules are
in [`Sources/BlueBubblesApp/AGENTS.md`](Sources/BlueBubblesApp/AGENTS.md). Routing a view
through `URLSession` to the server's own port would reintroduce a serialization boundary
inside one program. It would also fail whenever the listener is down,
which is when the UI is most needed.

**A sink must never be able to delay message detection.** `EventBus.emit` returns only once
every sink has finished or timed out, and nothing buffers on the caller's behalf, so anything
that must not stall, the message poller above all, emits from a detached task. A slow webhook is
then a slow webhook rather than a stalled detector. If you find yourself wanting the poller to
await delivery, you are about to make a badly-behaved endpoint able to stop the server noticing
messages.

**Socket frames are compared byte-for-byte against reference vectors.** A malformed frame
does not fail loudly: the client ignores it and messages just stop arriving, which surfaces
weeks later as "the server broke". `Tests/BBSocketIOTests` pins the encoder against
socket.io-parser and engine.io-parser output. Regenerate with:

```sh
cd Tools/protocol-vectors && npm install && node generate.mjs
```

**Rate limiting must never blame the tunnel.** Nearly every install sits behind Cloudflare,
ngrok, or zrok, so the socket peer address is the tunnel's egress and identical for every
client. Counting a failure against it locks out the entire user base at once: a far worse
outcome than the brute-forcing it defends against. `X-Forwarded-For` is honored only from a
configured trusted proxy, the active tunnel address is permanently unblockable, and an
unattributable request falls back to global throttling instead of a block.
`AccessControlTests` covers each of these; treat a failure there as an outage, not a nit.

## 9. Building an app bundle

`Packaging/build-app.sh` produces a universal (`arm64` + `x86_64`) `BlueBubbles.app` with no
credentials required, so anyone can build a local bundle:

```bash
Packaging/build-app.sh && open .build/package/BlueBubbles.app
```

For day-to-day local development on a single architecture, `Tools/dev-bundle.sh --run` is
faster.

### What is in the bundle, and why

| Item | Why |
|---|---|
| `MacOS/BlueBubbles` | The SwiftUI app |
| `Helpers/bluebubbles-server.app/Contents/MacOS/bluebubbles-server` | The CLI, for launch daemons and headless Macs, in its own nested bundle so its resources and signature stay isolated |
| `Frameworks/libBlueBubblesHelper.dylib`, `libBlueBubblesFaceTimeHelper.dylib` | Injected into Messages and FaceTime (`arm64e` + `x86_64`) |
| `Resources/*.bundle` | **SwiftPM resource bundles.** Easy to forget and fatal to omit: `build-app.sh` fails if it copies none, and skips `*Tests.bundle` so fixtures do not ship |

### Version

`Packaging/VERSION` is the single source of truth. `build-app.sh` stamps it into
`CFBundleShortVersionString` and `ServerVersion.current` reads it back out of the bundle.
`CFBundleVersion` is the commit count.

### Entitlements

`Packaging/BlueBubbles.entitlements`, hardened runtime, **not sandboxed**: the App Sandbox
cannot read `~/Library/Messages/chat.db`, which is the point of the application. Full Disk
Access is what actually gates that.

| Entitlement | Why |
|---|---|
| `cs.disable-library-validation` | **Required for the Private API.** Without it dyld declines the inserted library silently |
| `automation.apple-events` | The AppleScript send path. Without it, sends fail with -1743 |
| `personal-information.addressbook` | Contact names and avatars |
| `files.user-selected.read-write` | Attachments and imports chosen in an open panel |

`cs.allow-unsigned-executable-memory` and `cs.allow-jit` are deliberately absent: Swift is
compiled ahead of time and needs neither.

### Signing order

Every bundle this repository signs goes through `bb_sign_app` in `Tools/app-signing.sh`,
inside-out: the two helper dylibs, the embedded Swift back-deployment libraries, Sparkle's
pieces (without this app's entitlements, and keeping `Downloader.xpc`'s own), the nested CLI
bundle, and finally the app. Never sign with `codesign --deep`. Local builds signed ad-hoc
drop `keychain-access-groups` and fall back to the legacy keychain cleanly.

## 10. CI

| Workflow | Trigger | Does |
|---|---|---|
| [`swift-pr.yml`](.github/workflows/swift-pr.yml) | PRs into `master` or `development`, the merge queue, by hand | Calls [`swift-gate.yml`](.github/workflows/swift-gate.yml): build, test, lint, tooling self-tests, static macOS 14 check |
| [`swift-compat.yml`](.github/workflows/swift-compat.yml) | On demand and before releases | Runs the compatibility kit on macOS 15 and Intel |

**PR builds need no secrets**, so pull requests from forks run the full suite unsigned on
`macos-26` using the Xcode declared in `.github/actions/select-xcode/action.yml`.

## 11. Troubleshooting

| Symptom | Likely cause |
|---|---|
| Build fails with odd Swift errors | Toolchain mismatch. Compare `swift --version` against `.swift-version` |
| No messages arrive; server looks healthy | Full Disk Access missing, or macOS is holding the grant until a relaunch |
| Sends fail or hang, no useful error | Automation → Messages not granted |
| Private API never connects | SIP still enabled, or a stale injected library. Check the helper connection status |
| Port already in use | Another server instance, or the Electron one on the same port |
| Tunnel rate limited | Cloudflare and ngrok both throttle. Wait, or switch providers |
| No notifications with no push provider | Expected. Socket-only installs deliver over the socket |
| Clients suddenly cannot authenticate | Rate limiter blocked them. Check the Security page; recover with `bluebubbles-server clear-blocklist` |
| Parity test fails on a field you added | Working as intended: an addition to a v1 response is reported until it is accepted. If you meant it, add it to `acceptedDifferences` (`Sources/BBParity/ResponseDiff.swift`) saying what it is |
| App starts, serves a few requests, then dies with "unable to find bundle" | A SwiftPM resource bundle was not copied into `Contents/Resources`. `build-app.sh` handles this; a hand-assembled bundle will not |
| `--headless` on the app does nothing when run from a launch daemon | Expected. `App` needs a WindowServer session; use `BlueBubbles.app/Contents/Helpers/bluebubbles-server.app/Contents/MacOS/bluebubbles-server` instead |
| Gatekeeper says the app is damaged | Not notarized, or notarized but not stapled. Stapling is what lets Gatekeeper verify offline |
| Check for Updates… shows no Sparkle window on a local build | Expected. `SUPublicEDKey` is blank so the updater never started; the menu ran the plain feed check instead and its answer is in the bell. The log says `Updater not started` at launch |
| A scheduled update showed a card on Home and an alert but no banner | The Notifications permission is not granted. The banner is the auxiliary surface; the card and the bell are the definitive ones |
| Sparkle reports it could not reach its installer | A Sparkle XPC service was signed with this app's entitlements and killed at launch. `sign-app.sh` signs Sparkle's pieces without them; a hand-signed bundle must too |
| A new setting does not appear in the app | It is not in `Settings.renderable`. `RenderableSettingsTests` catches this |
