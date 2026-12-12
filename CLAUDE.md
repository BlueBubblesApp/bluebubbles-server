# BlueBubbles Server (Swift): agent guide

The BlueBubbles server: a native Swift macOS application and CLI that reads the local iMessage
database, serves an HTTP and Socket.IO API to BlueBubbles clients, and drives Messages.app for
sending.

**This file is a router.** It carries only what every task needs. Everything else is a link:
follow the one that matches the task before you start editing. A rule that governs one module
lives in that module's `CLAUDE.md`, which loads when you touch a file under it.

## Read this first

These rules override anything you would otherwise infer from the code.

1. **Client compatibility outranks everything, including security fixes.** Shipped clients are
   not under our control and cannot be updated in step with the server. The route table, the
   response envelopes and the event payloads a default-configured server presents are a fixed
   contract, enforced mechanically by the parity harness. A fix that would require a client to
   change ships behind a setting, or is deferred. Three statements of what frozen means:

   - **Every field the reference's v1 response carries must be present in ours**, at the same
     path, with the same type. A MISSING field is the break. An extra field is drift: one you
     meant goes in `acceptedDifferences` (`Sources/BBParity/ResponseDiff.swift`) saying what
     it is, and becomes a contract the moment a client reads it.
   - **Frozen means the fields, not the wording.** The envelope's `message` and the error's
     `error.message` may be reworded or made specific to the request. The key they sit under,
     the status code and `error.type` may not: those are what a client branches on.
   - **Values are not wording.** Every content value must match what the reference would send
     for the same data, type and encoding included. The one exception is `id` on the contact
     routes; a second needs the client checked and the divergence written down.

   → [`decisions/compatibility.md`](.claude/docs/decisions/compatibility.md#messages-are-ours-to-word),
   and "Additions to a v1 response are drift until accepted" in the same file.

2. **`chat.db` is Apple's, and it is opened read-only by construction.** Never add a write path.
   Never `SELECT *` against it. → [`.claude/docs/database.md`](.claude/docs/database.md)

3. **Chat GUIDs are not stable and not comparable.** They differ **between servers on the same
   iCloud account**, and macOS 26 rewrote every prefix to the literal `any`. Never compare with
   `==`, never write `c.guid = ?`, never hard-code one, never infer a service from an OBSERVED
   prefix. A REQUESTED `SMS;`/`RCS;` prefix is an instruction (before 26 an address's iMessage
   and SMS chats are two rows): read only that chat, send only on that service, or refuse;
   `iMessage;` may fall back. Resolve with `ChatGUID.matchPlan()`, in SQL only through
   `MessageQueryPlan.chatCondition` (held by `ChatGUIDClausePolicyTests`). → [`imessage.md`](.claude/docs/imessage.md)

4. **A helper is built for the slice of the app it is injected INTO, never the slice this
   server runs.** Messages.app and FaceTime.app run **`arm64e`** on Apple Silicon, and dyld
   silently declines an `arm64` dylib: no crash, no log line, just no Private API. So the
   dylibs come from a SECOND `swift build`, `bb_build_injected` in `Tools/helper-build.sh`,
   which asserts the slices with `lipo`; `ToolScriptTests` fails the build on a helper build
   anywhere else. Never take a helper from a plain `swift build`; never "simplify" the second
   build away. → [`Helper/CLAUDE.md`](Helper/CLAUDE.md#it-must-be-arm64e)

5. **The injected helper runs inside a sandboxed app and cannot reach outside its container.**
   That is why the Private API socket lives inside Messages'/FaceTime's own container, why there
   is **one socket per app**, and why `NSHomeDirectory()` must never be used for a path both sides
   compute. → [`.claude/docs/private-api.md`](.claude/docs/private-api.md)

6. **The deployment floor is macOS 14 (Sonoma), and version guards belong at the *top* of the
   range.** Nothing below Sonoma needs a branch or an `@available`. Guard **newer** surface:
   `if #available(macOS 26, *)` plus a runtime `NSClassFromString` / `respondsToSelector`
   check, since Apple removes API as well as adding it.

7. **Never put real phone numbers, emails or message content in tests or fixtures.**
   `Tests/SourcePolicyTests/TestDataPolicyTests.swift` fails the build if you do.

8. **Say what the reference does only when you have looked, and say it as a fact.** Every
   statement about v1 behavior is a claim about the wire, held by a recorded fixture or a
   parity test. Never point into another repository's source: no TypeScript, Dart or
   Objective-C helper file name, no line number (`ReferenceCitationPolicyTests`). Read its
   validators as well as its routers: they are half the contract. Confident prose with
   nothing behind it is the most expensive failure mode here: `CompatibilityContractTests`
   claimed to replay recorded fixtures and replayed nothing for months. **Check it or find
   out**: the `verify-a-claim` skill. **And ask whether it is relevant**: the reference
   constrains the v1 WIRE (status codes, `error.type`, envelope keys, payload shapes, the
   route table), not how this server is built. **If a client cannot observe it, justify it on
   the merits and leave the reference out of it.**
   → [`decisions/compatibility.md`](.claude/docs/decisions/compatibility.md#what-the-contract-does-not-constrain)

9. **A service declares every setting it touches, and the declaration is enforced.** Reads and
   writes go through `ScopedSettings`; an undeclared one THROWS, and a service is handed only
   the scope (`ScopedSettingsProviding`), never the store. There is no trusted tier. The list
   names a setting by its STORAGE KEY, never its label, and a secret is never declarable: a
   service needing a credential checked asks the host to check it. A service's own field is
   read by key path into its manifest's field set (`ManifestField`), so an undeclared one does
   not compile.
   → [`.claude/docs/architecture.md`](.claude/docs/architecture.md#a-permissions-list-names-a-setting-by-its-storage-key)

10. **Odd-looking code is usually load-bearing.** Duplicate routes, a route order that looks
   arbitrary, timeouts that differ by orders of magnitude, a `Double` where an `Int` would
   do: these are transcriptions of client-observable behavior. The file header almost always
   says why. Read it before "cleaning up".

## Where to go

| If the task is about | Read |
|---|---|
| Module graph, services, composition root, event bus, layering | [`.claude/docs/architecture.md`](.claude/docs/architecture.md) |
| `app.db`, `chat.db`, migrations, schema profiles, settings storage | [`.claude/docs/database.md`](.claude/docs/database.md) |
| Routes, envelopes, auth, v1 vs v2, OpenAPI, sockets, request parameters, serializers | [`.claude/docs/api.md`](.claude/docs/api.md) |
| Chat GUIDs, attributedBody/typedstream, the send backends, AppleScript, group creation through Shortcuts | [`.claude/docs/imessage.md`](.claude/docs/imessage.md), [`docs/SHORTCUTS.md`](docs/SHORTCUTS.md) |
| The SwiftUI app: facades, follows, Home, the view rules and why | [`.claude/docs/app.md`](.claude/docs/app.md) |
| Injection, the sandbox/container, helper transport, selectors, swizzling; every IMCore call | [`.claude/docs/private-api.md`](.claude/docs/private-api.md), [`docs/PRIVATE_API_SURFACE.md`](docs/PRIVATE_API_SURFACE.md) |
| Memory budgets, child processes, async traps | [`.claude/docs/performance.md`](.claude/docs/performance.md) |
| Event routing, sinks, payload codecs, socket delivery | [`docs/EVENTS.md`](docs/EVENTS.md) |
| Message search: why `LIKE` finds nothing on macOS 26, and the indexed fix | [`docs/SEARCH.md`](docs/SEARCH.md) |
| Contacts over the API: v1 against v2, pictures, the list revision, how a client syncs | [`docs/CONTACTS_API.md`](docs/CONTACTS_API.md) |
| Auth modes, enrollment, access control, permissions | [`docs/AUTH.md`](docs/AUTH.md) |
| The MCP server: its tools, grants and limits, who may reach it, connecting a client, what is audited | [`docs/MCP.md`](docs/MCP.md) |
| Subscription tiers, the license token, the 402 gate, the issuer worker | [`docs/LICENSING.md`](docs/LICENSING.md) |
| The audit log: what is recorded, the record's shape, every event kind, CSV, syslog | [`docs/AUDIT_LOG.md`](docs/AUDIT_LOG.md) |
| What the test suites assert and why | [`docs/TESTING.md`](docs/TESTING.md) |
| Why something is the way it is; what is deliberately deferred; what was superseded | [`.claude/docs/decisions.md`](.claude/docs/decisions.md), an index of one file per subsystem |
| Whether a redesign you are about to propose was already tried and turned down | [`.claude/docs/rejected.md`](.claude/docs/rejected.md) |
| Building, running, testing, and what CI will fail you on | [`.claude/docs/workflow.md`](.claude/docs/workflow.md) |
| Adding or upgrading a package dependency, and what may cap its version | [`DEPENDENCIES.md`](DEPENDENCIES.md) |
| Naming: DB columns, settings keys, wire keys, spelling | [`docs/NAMING.md`](docs/NAMING.md) |
| Writing any documentation: voice, structure, formatting, and what a document may claim | [`docs/WRITING.md`](docs/WRITING.md) |
| What works on which macOS, and what needs a guard vs a ladder | [`docs/MACOS_COMPATIBILITY.md`](docs/MACOS_COMPATIBILITY.md) (start here) |

Nested `CLAUDE.md` files load automatically when you touch files under them:
`Sources/BBAudit/`, `Sources/BBBuiltIns/`, `Sources/BBHandlers/`, `Sources/BBInterfaces/`,
`Sources/BBPersistence/`, `Sources/BBSettings/`, `Sources/BlueBubblesApp/`,
`Sources/BlueBubblesServerCore/`, `Helper/`. Each has its own "Where do I add…?" rows for its
module.

**These skills cover the multi-step jobs that are easy to get wrong. Invoke them rather than
improvising the order:**

| Skill | For |
|---|---|
| `add-api-route` | Adding, changing or removing an endpoint; a failing route-table, request-parameter, parity or OpenAPI check |
| `implement-imcore-method` | Adding a Private API method or an IMCore call or inbound event, chasing a vanished selector |
| `add-a-service` | A new subsystem with a lifecycle: its manifest, entitlements, permissions, managed tools, watched keys and wiring |
| `add-a-setting` | Declaring a setting, giving it a row, marking it secret, making it depend on a switch, letting a service read it |
| `macos-release-sweep` | A new macOS or beta; dumping headers; deciding guard against ladder; the capability catalog and the compatibility matrix |
| `verify-a-claim` | Auditing or reviewing; checking whether a comment, header or doc line is true **and** enforced; citing the reference |

## Where do I add…?

| To add | Go to |
|---|---|
| A setting | `Sources/BBSettings/`: a `Setting<T>` in the `SettingsRegistry+<Section>.swift` file for its section, listed in `SettingsRegistry.swift`. The full row is in [`Sources/BBSettings/CLAUDE.md`](Sources/BBSettings/CLAUDE.md), and the job is the `add-a-setting` skill |
| An API route | `Sources/BBHTTPAPI/RouteTable.swift` (or the `AdditiveRoutes+<Family>.swift` file for its family if Node does not have it), with its `input:` (a `RouteInput` in `Sources/BBRouteContract/Inputs/`: every query and body field, its v1 rules and its documentation, read by the handler THROUGH the declaration) and `message:`; then a handler in `Sources/BBHandlers/`. See [`.claude/docs/api.md`](.claude/docs/api.md#route-inputs). A route Node does not have fails the parity test if it is put in `RouteTable.groups` |
| A validation rule on a v1 route | `.rules(...)` on the field in the route's `RouteInput` (`Sources/BBRouteContract/Inputs/`), which `Sources/BBHTTPAPI/ValidationRules.swift` reads off the route table. **Only to match the reference**: this layer exists to refuse what the reference's validators refuse and nothing more, because the one way it can break a client is by being STRICTER than the reference. Regenerate `Tools/validation-rules/extract.py` and let `ValidationRuleParityTests` diff it; a divergence needs an entry in `knowinglyDivergent` with a reason. Never add a rule the reference does not have |
| A `where` filter on `/message/query` | A case on `MessageFilter` (`Sources/BBIMessageModel/`), its statement shape in `parse`, its SQL in `MessageQueryPlan.predicate(for:)` (`Sources/BBIMessage/`), and a test in `MessageFilterSQLTests` asserting the ROWS **and** the `total`. It is a typed allowlist, not the reference's SQL passthrough: anything unrecognized is a 400 naming the statement. Never accept a filter you do not apply |
| Logic behind a route | `Sources/BBInterfaces/`: **not** the handler. Interfaces return typed values; one `serialize` step projects them, and one `init(v1:)` beside the type reads the body. Anything reaching Messages goes inside `withMessages(for:) { api in … }`; see [`Sources/BBInterfaces/CLAUDE.md`](Sources/BBInterfaces/CLAUDE.md) |
| A capability a handler, service or view may reach | `Sources/BBInterfaces/Capabilities.swift` if the app or the root composes it too, `Sources/BBHandlers/HandlerCapabilities.swift` if only a handler does, `Sources/BlueBubblesServerCore/Composition/Services/ServiceCapabilities.swift` if several services do (what ONE service needs is a member of its host value, such as `MCPServiceHost`); then conform `AppContext` in `AppContextCapabilities.swift`. Never take the whole `AppContext` |
| A service | One file per service under `Sources/BlueBubblesServerCore/Composition/Services/`, declaring `typealias Host` as the capabilities it actually uses (**never `AppContext`**); declare its manifest in the `BuiltInManifests+<Family>.swift` file for its family (`+Tunnels`, `+Publishing`, `+Sinks` or `+Core`), then add it to `BuiltInManifests.all` (`Sources/BBBuiltIns/`), and register it in `ServerComposition` as `registry.register(MyService.self) { $0 }`. Start order is derived from `dependencies`. Its registry key is its manifest identifier; there is no separate service-identifier type. Its permissions, managed tools and form-field validation: [`Sources/BBBuiltIns/CLAUDE.md`](Sources/BBBuiltIns/CLAUDE.md) |
| A page, a setup step, or anything else in the app | [`Sources/BlueBubblesApp/CLAUDE.md`](Sources/BlueBubblesApp/CLAUDE.md), whose rows cover pages, `Table` pages, the server-stopped state, copyable values and onboarding steps |
| A migration step (adopting an Electron install) | `Sources/BlueBubblesServerCore/Migration/MigrationState.swift`; the row is in [`Sources/BlueBubblesServerCore/CLAUDE.md`](Sources/BlueBubblesServerCore/CLAUDE.md) |
| A table in `app.db` | A `SchemaContributor` in the module that owns it, then append it to `AppSchema.contributors`. **Not** `AppDatabase`; see [`Sources/BBPersistence/CLAUDE.md`](Sources/BBPersistence/CLAUDE.md) |
| An event | `Sources/BBEvents/ServerEvent.swift` plus its per-sink projection |
| A user-visible alert | Raise it explicitly through `BBDiagnostics`. Logging must never produce one. Its source and dedupe key are constants on `Subsystem` and `AlertKey`, in the identity file of the lowest module every raiser links (`AlertIdentity+Proxy.swift` is BBProxy's), or `Sources/BBCore/AlertIdentity.swift` when they share nothing else: add one there, never a string at the raise site, and never respell one a client already sees |
| An outbound HTTP request | `Sources/BBHTTPClient/HTTPTransport.swift`: take `any HTTPTransport` from the composition root and send an `HTTPRequest` carrying its own timeout, `maximumResponseBytes` and redirect policy. Never open a `URLSession`; tests hand the client a `FakeHTTPTransport` (`Tests/BBTestCore/FakeHTTPTransport.swift`) |
| A Private API call | `Helper/BBPrivateAPIContract` first, then `Helper/BlueBubblesHelper`, through `IMCoreRuntime`; the full order is the row in [`Helper/CLAUDE.md`](Helper/CLAUDE.md) and the `implement-imcore-method` skill |
| An audit event kind | A case on `AuditEventKind` (`Sources/BBAudit/AuditEventKind.swift`), then `swift run bb-docs emit` for its entry in `docs/AUDIT_LOG.md`; what a record may carry and who it names is the row in [`Sources/BBAudit/CLAUDE.md`](Sources/BBAudit/CLAUDE.md) |
| An MCP tool | `Sources/BBMCP/`: an `MCPTool` in `MCPToolRegistry.standard`, reading through `MCPDataSource`. Never a query of its own: the module reads through the interfaces |

## Non-negotiables that a compiler will not catch

These hold anywhere in the tree. A rule for one module is in its nested `CLAUDE.md`: the
accessibility, view and enum-identity rules in `Sources/BlueBubblesApp/`, the per-key restart
decision and `LazyCollaborators` in `Sources/BlueBubblesServerCore/`, the Messages door in
`Sources/BBInterfaces/`, the manifest rules in `Sources/BBBuiltIns/`.

- **Never construct `Process`.** Use `BBCore/Subprocess.swift`, whose timeout argument is
  required on purpose; `BBProxy/DaemonProcess` is the one exception.
  `ProcessConstructionPolicyTests` fails the build on any other construction under `Sources/`
  or `Helper/`; tests may spawn processes of their own. **Run only what a stock
  macOS has.** `/usr/bin/sdef`, `lipo`, `git` and the like are `xcode-select` stubs that offer
  an install on a Mac without developer tools, and `sdef` needs a full Xcode. A developer's
  machine cannot show this. Read the file or the header in-process instead.
- **Never hand-roll a timeout, a wait, a retry loop or a long-running task.** `BBCore` has one
  door for each: `withTimeout(_:operation:)`; `awaitContinuation(timeout:timeoutError:register:abandon:)`
  for a wait somebody else resumes, keeping its `OnceContinuation` (a raw continuation only for
  a callback that resumes exactly once with no deadline, and those are counted); `retrying` /
  `poll` with a `RetrySchedule`; `OwnedTask`, whose `stop()` a service's `stop()` and an app
  model's `detach()` must `await`; `SingleFlightTask`, `DrainLane` and `OneAtATime` for
  on-demand work, owed work and an async mutex. A passed deadline throws `TimedOut` (a route's
  504), and a BACKEND's timeout keeps its own case. `OwnedTaskPolicyTests`,
  `ContinuationDeadlinePolicyTests` and `CodePatternPolicyTests`.
  → [`.claude/docs/performance.md`](.claude/docs/performance.md#timeouts-waits-retries-and-long-running-tasks-each-have-one-door)
- **Error text a person will read goes through `DiagnosticText.sentence(for:)`**, and never a
  cast chain of your own beside it: `String(describing:)` in an alert prints a Swift enum at
  the user. An error declared under `Sources/` conforms to `BBError`, or to `LocalizedError`
  where it cannot link BBCore, so there is a sentence to find; `ErrorTypePolicyTests` fails the
  build on a plain one.
  → [`.claude/docs/architecture.md`](.claude/docs/architecture.md#error-text-a-person-reads-has-one-door)
- **Never log a secret, and never log a person.** A value from an `isSecret` setting is
  `DiagnosticValue.secret`; an address, a handle or a chat GUID goes through `Redaction`
  (`BBCore/Redaction.swift`); message text, subjects, display names, file names, push
  tokens, request payloads and the server's public URL are never logged. Message GUIDs, room
  names, event names, counts and durations go in freely (`LogRedactionPolicyTests`). `info`
  is a state transition, `debug` one line per unit of work, `trace` per-iteration chatter.
  → [`.claude/docs/architecture.md`](.claude/docs/architecture.md#what-a-log-line-carries-and-at-which-level)
- **Migrations are append-only.** Never edit a released one. Rename via a new migration.
- **A header states the decision and the failure it prevents. It does not narrate history.**
  History goes in git and the subsystem's decisions file
  ([`.claude/docs/decisions.md`](.claude/docs/decisions.md); a replaced decision is marked
  superseded, never rewritten); a turned-down approach gets a dated row in
  [`.claude/docs/rejected.md`](.claude/docs/rejected.md). The comment above changed code is
  part of the change. **A name in code font has to resolve** (`CommentReferencePolicyTests`);
  a former name is written in plain prose. → [`docs/WRITING.md`](docs/WRITING.md)
- **What Messages writes, and WHEN, can only be learned from Messages.** A fixture database has
  its rows already complete; a live one does not (an AppleScript send's `text` is NULL, the
  chat join lands after the message). Anything that depends on the timing or completeness of
  what Messages writes is unverified until it has run against a real send.
  → [`docs/TESTING.md`](docs/TESTING.md#what-a-fixture-database-cannot-tell-you)
- **A request parameter the server accepts and ignores is worse than one it refuses**,
  because the client cannot tell: `where` on `/message/query` was parsed by nobody and
  answered with a 200. Apply an option or refuse it;
  `RequestParameterParityTests` fails the build on a v1 parameter this server names nowhere,
  and an exception goes in its `knowinglyInert` list with the reason. **A literal in a
  serializer is the same bug**: the parity diff compares keys and types, not values.
  → [`.claude/docs/api.md`](.claude/docs/api.md#every-v1-parameter-is-applied-or-refused-and-requestparameterparitytests-checks-it)
- **The service manifest takes no speculative capability, and keeps its plugin boundary.**
  `BBServiceKit` grows only for what a built-in service needs. The boundary third-party
  plugins will be built against (`isBuiltIn`, the entitlements reserved for built-ins,
  `Codable` on the nested types) is kept on purpose, although nothing loads a plugin.
  → [`Sources/BBBuiltIns/CLAUDE.md`](Sources/BBBuiltIns/CLAUDE.md)
- **`Package.swift` must match the imports, and point the right way.**
  `python3 Tools/package-graph/check.py` fails CI on an unused or undeclared dependency, and on
  a target that REACHES, through any chain, something its layer forbids: its `LAYERS` table is
  the direction of the graph, and a refused path that has to stay is a reasoned entry beside
  it. Only the macOS 14 floor and the pinned toolchain may cap a dependency's version.
  → [`DEPENDENCIES.md`](DEPENDENCIES.md#policy)
- **`package`, not `public`, for a declaration another target here uses.** `public` is only
  what `Tools/send-probe` links from `BBAppleScript` and `BBCore`, and each helper dylib's
  `@_cdecl` entry point; the public-declaration rule in `.swiftlint.yml` fails `swift build`
  on any other. A test reaches `package` with a plain `import`, and keeps `@testable`
  only for an `internal` declaration.
  → [`.claude/docs/architecture.md`](.claude/docs/architecture.md#package-shares-a-declaration-public-is-what-leaves-the-package)
- **American spelling** in prose and in identifiers we own (`color`, `behavior`, `offense`);
  a stored or wire value keeps the spelling it shipped with, and Apple's API names keep theirs
  (`AmericanSpellingPolicyTests`). Everything else about how documentation is written is
  [`docs/WRITING.md`](docs/WRITING.md).
- **Without the Private API the server can do what AppleScript can**: send text and an
  attachment, start a **one-to-one** chat; a group needs the Private API or the Shortcut
  (`BBShortcuts`). A route that needs the helper says `requires: .privateAPI` in the route
  table, and that table is the list. Gate the route, and make the capability discoverable before a
  client tries. → [`.claude/docs/imessage.md`](.claude/docs/imessage.md)
- **A module is not done until the composition root calls it and a test asserts that call
  exists.** `Tests/CompositionTests/EventDeliveryWiringTests.swift` is the pattern.
- **A rule the compiler cannot check ships with a test that scans the source for it**, in
  the same change, with its row in the table in
  [`docs/TESTING.md`](docs/TESTING.md#source-scanning-policy-tests-read-through-one-scanner),
  which `DocumentationDriftTests` holds to every suite that reads the tree. Each reads through
  `SourceScanner` (`Tests/BBTestCore`) and frames its offenders with a `PolicyRule` saying the
  rule, the fix and where the rule is written (`ScannerMessagePolicyTests`). It goes in
  `Tests/SourcePolicyTests` unless it needs a module's types to compile. **A one-pattern ban
  is a SwiftLint rule in `.swiftlint.yml`**, which fails `swift build` and shows in the editor;
  its exceptions carry their reasons (`SwiftLintConfigPolicyTests`). A one-pattern ceiling is
  a row in `CodePatternPolicyTests`, which reads the tree once for every row.
  → [`docs/TESTING.md`](docs/TESTING.md#banned-patterns)
- **A `try?` says where the failure goes.** `(try? await x) ?? []` makes "refused" and "none"
  the same value. It is allowed when the failure is reported on another path (name it), when
  the value is a glance rather than the content (Home's count tiles), or on `Task.sleep`.
  Anything else propagates; a screen whose content is the read goes through `ScreenModel`; a
  settings write is never `try?`.

## Fast commands

```bash
swift build && swift test
swift test --filter BBSettingsTests
python3 Tools/package-graph/affected-tests.py --run   # only what this change can reach
python3 Tools/test-time/budget.py --run   # swift test, the slowest tests, and the time budget
swift run bluebubbles-server --headless --set socket_port=1234 --set password=dev-password
Tools/dev-bundle.sh --run          # required for anything permission-shaped
swift format lint --strict --recursive Sources Tests Helper
python3 Tools/package-graph/check.py
swift run bb-docs emit             # regenerate the reference tables; a red check means run this
```

**A change is done when all five pass: `swift build` (which runs the SwiftLint bans), the
strict build (`-Xswiftc -warnings-as-errors -Xswiftc -Wwarning -Xswiftc DeprecatedDeclaration`),
the lint, the package-graph check, and `swift test`.** Report which ran and what they said; the strict
build unrun is how a warning-as-error reaches CI. Run `swift test` as
`python3 Tools/test-time/budget.py --run`, which prints how long the tests took, the slowest
tests, and fails a test over its limit or a total over the baseline in
`Tools/test-time/budget.json`; that baseline is the normal duration. A `swift test` that prints
NOTHING for 90 seconds is a hang, whatever its usual length. The full
loop and the generated-artifact checks are
[`.claude/docs/workflow.md`](.claude/docs/workflow.md).

## Reference documents

Long, and read by section: [`CONTRIBUTING.md`](CONTRIBUTING.md) (human setup, permissions,
SIP, signing, releases), [`TODO.md`](TODO.md) (outstanding work by priority; finished work is
deleted), [`docs/api/README.md`](docs/api/README.md) (the REST API in prose) and
[`docs/OBSERVATION_LADDER.md`](docs/OBSERVATION_LADDER.md) (how each inbound event is
observed). The rest are in "Where to go" above.

**Source file headers are the primary documentation.** Most files open with 10–25 lines
explaining the design and the failure it prevents. Read the header before changing the file.
