# BlueBubbles Server (Swift): agent guide

The BlueBubbles server: a native Swift macOS application and CLI that reads the local iMessage
database, serves an HTTP and Socket.IO API to BlueBubbles clients, and drives Messages.app for
sending.

**This file is a router.** It carries only what every task needs. Everything else is a link:
follow the one that matches the task before you start editing. A rule that governs one module
lives in that module's `AGENTS.md`: read it before you edit a file under that directory.

## Read this first

These rules state intent and win over a pattern inferred from the code. Where a fact in any
document (a name, a path, a count, a status) disagrees with the code, the code wins: fix the doc.

1. **Client compatibility outranks everything, including security fixes.** Shipped clients
   cannot be updated in step with the server, so the route table, the response envelopes and
   the event payloads a default-configured server presents are a fixed contract, held by the
   parity harness. A fix that would make a client change ships behind a setting, or waits.

   - **Every field the reference's v1 response carries is present in ours**, at the same path
     and type. A MISSING field is the break; an extra one is drift, and one you meant goes in
     `acceptedDifferences` (`Sources/BBParity/ResponseDiff.swift`).
   - **Frozen means the fields, not the wording.** `message` and `error.message` may be
     reworded; the key, the status code and `error.type`, which a client branches on, may not.
   - **Values are not wording.** A content value matches what the reference would send, type
     and encoding included; the one exception is `id` on the contact routes.

   → [`decisions/compatibility.md`](docs/agents/decisions/compatibility.md#messages-are-ours-to-word)

2. **`chat.db` is Apple's, and it is opened read-only by construction.** Never add a write path.
   Never `SELECT *` against it. → [`docs/agents/database.md`](docs/agents/database.md)

3. **Chat GUIDs are not stable and not comparable.** They differ between servers on one iCloud
   account, and macOS 26 rewrote every prefix to `any`. Never compare with `==`, write
   `c.guid = ?`, hard-code one or infer a service from an OBSERVED prefix. A REQUESTED
   `SMS;`/`RCS;` prefix is an instruction: that chat and service, or refuse (`iMessage;` may
   fall back). Resolve with `ChatGUID.matchPlan()`, in SQL through
   `MessageQueryPlan.chatCondition`. → [`imessage.md`](docs/agents/imessage.md)

4. **A helper is built for the slice of the app it is injected INTO.** Messages.app and
   FaceTime.app run `arm64e`, and dyld silently declines an `arm64` dylib: no crash, no log,
   no Private API. The dylibs come from the second build in `Tools/helper-build.sh`; never take
   one from a plain `swift build`. → [`Helper/AGENTS.md`](Helper/AGENTS.md#it-must-be-arm64e)

5. **The injected helper cannot reach outside its sandboxed app's container**: one socket per
   app, inside that app's container, and never `NSHomeDirectory()` for a path both sides
   compute. → [`docs/agents/private-api.md`](docs/agents/private-api.md)

6. **The deployment floor is macOS 14 (Sonoma), and version guards belong at the *top* of the
   range.** Nothing below Sonoma needs a branch or an `@available`. Guard **newer** surface:
   `if #available(macOS 26, *)` plus a runtime `NSClassFromString` / `respondsToSelector`
   check, since Apple removes API as well as adding it.

7. **Never put real phone numbers, emails, chat GUIDs or message content in the repository.**
   `TestDataPolicyTests` fails the build on an address; GUIDs and message text are on you.

8. **Say what the reference does only when you have looked, and say it as a fact.** A claim
   about v1 behavior is a claim about the wire, held by a recorded fixture or a parity test.
   Read its validators as well as its routers. Never point into another repository's source:
   no TypeScript, Dart or Objective-C file name, no line number (`ReferenceCitationPolicyTests`).
   **Check it or find out**: the `verify-a-claim` skill. **And ask whether it is relevant**:
   the reference constrains the v1 WIRE, not how this server is built; if a client cannot
   observe it, justify it on the merits. → [`decisions/compatibility.md`](docs/agents/decisions/compatibility.md#what-the-contract-does-not-constrain)

9. **A service declares every setting it touches, and the declaration is enforced.** It reads
   and writes through `ScopedSettings`, handed only the scope, and an undeclared key THROWS.
   The list names a STORAGE KEY, and a secret is never declarable: the host checks a
   credential for it. → [`architecture.md`](docs/agents/architecture.md#a-permissions-list-names-a-setting-by-its-storage-key)

10. **Odd-looking code on the v1 surface is load-bearing.** Duplicate routes, an arbitrary order,
   a `Double` where an `Int` would do copy client-observable behavior, and the header says why.
   Anywhere else, a shape the header does not justify is yours to simplify.

## Where to go

| If the task is about | Read |
|---|---|
| Module graph, services, composition root, event bus, layering | [`docs/agents/architecture.md`](docs/agents/architecture.md) |
| `app.db`, `chat.db`, migrations, schema profiles, settings storage | [`docs/agents/database.md`](docs/agents/database.md) |
| Routes, envelopes, auth, v1 vs v2, OpenAPI, sockets, request parameters, serializers | [`docs/agents/api.md`](docs/agents/api.md) |
| Chat GUIDs, attributedBody/typedstream, the send backends, AppleScript, group creation through Shortcuts | [`docs/agents/imessage.md`](docs/agents/imessage.md), [`docs/SHORTCUTS.md`](docs/SHORTCUTS.md) |
| The SwiftUI app: facades, follows, Home, the view rules and why | [`docs/agents/app.md`](docs/agents/app.md) |
| Injection, the sandbox/container, helper transport, selectors, swizzling; every IMCore call | [`docs/agents/private-api.md`](docs/agents/private-api.md), [`docs/PRIVATE_API_SURFACE.md`](docs/PRIVATE_API_SURFACE.md) |
| Memory budgets, child processes, async traps | [`docs/agents/performance.md`](docs/agents/performance.md) |
| Event routing, sinks, payload codecs, socket delivery | [`docs/EVENTS.md`](docs/EVENTS.md) |
| Message search: why `LIKE` finds nothing on macOS 26, and the indexed fix | [`docs/SEARCH.md`](docs/SEARCH.md) |
| Contacts over the API: v1 against v2, pictures, the list revision, how a client syncs | [`docs/CONTACTS_API.md`](docs/CONTACTS_API.md) |
| Auth modes, enrollment, access control, permissions | [`docs/AUTH.md`](docs/AUTH.md) |
| The MCP server: its tools, grants and limits, who may reach it, connecting a client, what is audited | [`docs/MCP.md`](docs/MCP.md) |
| Subscription tiers, the license token, the 402 gate, the issuer worker | [`docs/LICENSING.md`](docs/LICENSING.md) |
| The audit log: what is recorded, the record's shape, every event kind, CSV, syslog | [`docs/AUDIT_LOG.md`](docs/AUDIT_LOG.md) |
| What the test suites assert and why | [`docs/TESTING.md`](docs/TESTING.md) |
| Why something is the way it is; what is deliberately deferred; what was superseded | [`docs/agents/decisions.md`](docs/agents/decisions.md), an index of one file per subsystem |
| Whether a redesign you are about to propose was already tried and turned down | [`docs/agents/rejected.md`](docs/agents/rejected.md) |
| Building, running, testing, and what CI will fail you on | [`docs/agents/workflow.md`](docs/agents/workflow.md) |
| Adding or upgrading a package dependency, and what may cap its version | [`DEPENDENCIES.md`](DEPENDENCIES.md) |
| Naming: DB columns, settings keys, wire keys, spelling; the words these docs coin ("door", "follow", "rung") | [`docs/NAMING.md`](docs/NAMING.md), [`docs/agents/glossary.md`](docs/agents/glossary.md) |
| Writing any documentation: voice, structure, formatting, and what a document may claim | [`docs/WRITING.md`](docs/WRITING.md) |
| What works on which macOS, and what needs a guard vs a ladder | [`docs/MACOS_COMPATIBILITY.md`](docs/MACOS_COMPATIBILITY.md) (start here) |

A nested `AGENTS.md` covers the directory it sits in. Some tools load one when you touch a file
under it; if yours does not, open it yourself before editing there:
`Sources/BBAudit/`, `Sources/BBBuiltIns/`, `Sources/BBHandlers/`, `Sources/BBInterfaces/`,
`Sources/BBPersistence/`, `Sources/BBSettings/`, `Sources/BlueBubblesApp/`,
`Sources/BlueBubblesServerCore/`, `Helper/`. Each has its own "Where do I add…?" rows for its
module.

**These skills cover the multi-step jobs that are easy to get wrong. Follow them rather than
improvising the order.** Each is a checklist at `.agents/skills/<name>/SKILL.md`; if your tool
does not load skills, read the file:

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
| A setting | `Sources/BBSettings/`: a `Setting<T>` in its `SettingsRegistry+<Section>.swift`. The `add-a-setting` skill; [`Sources/BBSettings/AGENTS.md`](Sources/BBSettings/AGENTS.md) |
| An API route | `Sources/BBHTTPAPI/RouteTable.swift`, its input a `RouteInput` in `Sources/BBRouteContract/Inputs/`, its handler in `Sources/BBHandlers/`. The `add-api-route` skill; [`api.md`](docs/agents/api.md#route-inputs) |
| A validation rule on a v1 route | `.rules(...)` on the field's `RouteInput`, **only to match the reference**: a rule can break a client only by being stricter. [`api.md`](docs/agents/api.md#request-validation) |
| A `where` filter on `/message/query` | A case on `MessageFilter` (`Sources/BBIMessageModel/`), its SQL in `MessageQueryPlan.predicate(for:)`, and a test of the rows **and** the `total`. Never accept a filter you do not apply. [`api.md`](docs/agents/api.md#where-on-post-messagequery-a-typed-allowlist-not-sql) |
| Logic behind a route | `Sources/BBInterfaces/`, **not** the handler; see [`Sources/BBInterfaces/AGENTS.md`](Sources/BBInterfaces/AGENTS.md) |
| A capability a handler, service or view may reach | A protocol in `Sources/BBInterfaces/Capabilities.swift`, `Sources/BBHandlers/HandlerCapabilities.swift` or `ServiceCapabilities.swift`, by who needs it. Never the whole `AppContext`; [`architecture.md`](docs/agents/architecture.md) |
| A service | `Sources/BlueBubblesServerCore/Composition/Services/`, its manifest in `Sources/BBBuiltIns/`. The `add-a-service` skill; [`Sources/BBBuiltIns/AGENTS.md`](Sources/BBBuiltIns/AGENTS.md) |
| A page, a setup step, or anything else in the app | [`Sources/BlueBubblesApp/AGENTS.md`](Sources/BlueBubblesApp/AGENTS.md) |
| A migration step (adopting an Electron install) | [`Sources/BlueBubblesServerCore/AGENTS.md`](Sources/BlueBubblesServerCore/AGENTS.md) |
| A table in `app.db` | A `SchemaContributor` in the module that owns it, **not** `AppDatabase`; [`Sources/BBPersistence/AGENTS.md`](Sources/BBPersistence/AGENTS.md) |
| An event | `Sources/BBEvents/ServerEvent.swift` plus its per-sink projection; [`docs/EVENTS.md`](docs/EVENTS.md) |
| A user-visible alert | Raised explicitly through `BBDiagnostics`, never by logging; its source and key are constants, never a string at the raise site. [`architecture.md`](docs/agents/architecture.md#diagnostics-logging-and-alerting-are-not-the-same-system) |
| An outbound HTTP request | `Sources/BBHTTPClient/HTTPTransport.swift`: an `HTTPRequest`, carrying its own timeout and size limit, through `HTTPTransport`; never a `URLSession` |
| A Private API call | The `implement-imcore-method` skill; [`Helper/AGENTS.md`](Helper/AGENTS.md) |
| An audit event kind | A case on `AuditEventKind`, then `swift run bb-docs emit`; [`Sources/BBAudit/AGENTS.md`](Sources/BBAudit/AGENTS.md) |
| An MCP tool | `Sources/BBMCP/`: an `MCPTool` in `MCPToolRegistry.standard`, reading through the interfaces; [`docs/MCP.md`](docs/MCP.md) |

## Non-negotiables that a compiler will not catch

These hold anywhere in the tree. A rule for one module is in its nested `AGENTS.md`: the
accessibility, view and enum-identity rules in `Sources/BlueBubblesApp/`, the per-key restart
decision and `LazyCollaborators` in `Sources/BlueBubblesServerCore/`, the Messages door in
`Sources/BBInterfaces/`, the manifest rules and the plugin boundary in `Sources/BBBuiltIns/`.

- **Never construct `Process`.** Use `BBCore/Subprocess.swift`, whose timeout is required;
  `BBProxy/DaemonProcess` is the one exception (`ProcessConstructionPolicyTests`). **Run only
  what a stock macOS has**: `sdef`, `lipo` and `git` are `xcode-select` stubs on a Mac without
  developer tools, which a developer's machine cannot show. Read the file in-process instead.
- **Never hand-roll a timeout, a wait, a retry loop or a long-running task.** `BBCore` has one
  door for each: `withTimeout`, `awaitContinuation`, `retrying`/`poll` with a `RetrySchedule`,
  `OwnedTask` (whose `stop()` a service's `stop()` and a model's `detach()` await),
  `SingleFlightTask`, `DrainLane` and `OneAtATime`. A passed deadline throws `TimedOut`.
  → [`performance.md`](docs/agents/performance.md#timeouts-waits-retries-and-long-running-tasks-each-have-one-door)
- **Error text a person will read goes through `DiagnosticText.sentence(for:)`**, never a cast
  chain beside it, and an error declared under `Sources/` conforms to `BBError` (or
  `LocalizedError` without BBCore). → [`architecture.md`](docs/agents/architecture.md#error-text-a-person-reads-has-one-door)
- **Never log a secret, and never log a person.** A secret setting's value is
  `DiagnosticValue.secret`; an address, handle or chat GUID goes through `Redaction`; message
  text, names, file names, tokens, payloads and the public URL never go in. `info` is a state
  transition, `debug` one line per unit of work. → [`architecture.md`](docs/agents/architecture.md#what-a-log-line-carries-and-at-which-level)
- **Migrations are append-only.** Never edit a released one. Rename via a new migration.
- **A header states the decision and the failure it prevents. It does not narrate history**,
  which goes in git and the subsystem's [decisions file](docs/agents/decisions.md); a
  turned-down approach gets a row in [`rejected.md`](docs/agents/rejected.md). The comment
  above changed code is part of the change, and **a name in code font has to resolve**
  (`CommentReferencePolicyTests`). → [`docs/WRITING.md`](docs/WRITING.md)
- **What Messages writes, and WHEN, can only be learned from Messages.** A fixture's rows are
  already complete and a live database's are not, so anything that depends on that timing is
  unverified until it has run against a real send. → [`TESTING.md`](docs/TESTING.md#what-a-fixture-database-cannot-tell-you)
- **A request parameter the server accepts and ignores is worse than one it refuses**, because
  the client cannot tell. Apply it or refuse it (`RequestParameterParityTests`); **a literal in
  a serializer is the same bug**. → [`api.md`](docs/agents/api.md#every-v1-parameter-is-applied-or-refused-and-requestparameterparitytests-checks-it)
- **`Package.swift` must match the imports, and point the right way**: `Tools/package-graph/check.py`
  fails on a dependency declared or imported alone and on one a layer may not reach. Only the
  macOS floor and the toolchain may cap a version. → [`DEPENDENCIES.md`](DEPENDENCIES.md#policy)
- **`package`, not `public`, for a declaration another target here uses**; a test reaches it
  with a plain `import`. → [`architecture.md`](docs/agents/architecture.md#package-shares-a-declaration-public-is-what-leaves-the-package)
- **American spelling** in prose and in identifiers we own; a stored or wire value and Apple's
  names keep theirs (`AmericanSpellingPolicyTests`).
- **Without the Private API the server can do what AppleScript can**: send text and an
  attachment, start a **one-to-one** chat. A route that needs more says `requires: .privateAPI`
  in the route table. → [`imessage.md`](docs/agents/imessage.md)
- **A module is not done until the composition root calls it and a test asserts that call
  exists.** `Tests/CompositionTests/EventDeliveryWiringTests.swift` is the pattern.
- **One purpose, one implementation, in the lowest layer its callers share.** A rule, check,
  refusal or error every way in must keep (HTTP, socket, MCP, app, CLI) lives in `BBInterfaces`
  or below, and an entrance only words the answer. About to write it at a second entrance, or a
  test to keep two copies equal? Move it down first, in the same change; never add the copy.
  → [`architecture.md`](docs/agents/architecture.md#one-purpose-one-implementation)
- **Enforce a rule with a type before a test** (a private init, a module boundary, a required
  parameter). A test that scans the source is for a breach that is silent and severe (it
  crashes Messages, writes `chat.db`, leaks a secret, breaks the v1 wire) or has already
  happened, and keys on behavior, never on spelling; a one-pattern ban is a SwiftLint rule.
  → [`TESTING.md`](docs/TESTING.md#source-scanning-policy-tests-read-through-one-scanner)
- **An exception is a line in `ExceptionBudgetTests`; a function at its limit is split, not
  extended** (`FunctionComplexityPolicyTests`). Raise a ledger only with the reason.
- **A `try?` says where the failure goes.** `(try? await x) ?? []` makes "refused" and "none"
  one value. It is allowed when the failure is reported elsewhere (name it), for a glance
  rather than the content, or on `Task.sleep`; a settings write is never `try?`.

## Fast commands

```bash
swift build && swift test
python3 Tools/package-graph/affected-tests.py --run   # only what this change can reach
swift run bluebubbles-server --headless --set socket_port=1234 --set password=dev-password
Tools/dev-bundle.sh --run          # required for anything permission-shaped
swift format lint --strict --recursive Sources Tests Helper
python3 Tools/package-graph/check.py
swift run bb-docs emit             # regenerate the reference tables; a red check means run this
```

**What "done" takes depends on what changed. Report which checks ran and what they said.**
**Docs only:** `affected-tests.py --run`, which picks the documentation suites (`bb-docs emit`
first if a generated table moved). **Code, and every commit:** `swift build` (it runs the
SwiftLint bans), `affected-tests.py --run`, the lint and the package-graph check. **Once before
a push or a pull request**, not per commit or task (say it is still to run): all six, adding
the strict build, the full `swift test`, and `Tools/periphery/scan.sh`, which CI does not run.
The strict build (`-Xswiftc -warnings-as-errors -Xswiftc -Wwarning -Xswiftc DeprecatedDeclaration`)
takes `--scratch-path .build/strict`, or it and the next plain build each rebuild everything.
A `swift test` silent for 90 s is a hang; no check is timed. Full loop: [`workflow.md`](docs/agents/workflow.md).

## Reference documents

Long, and read by section: [`CONTRIBUTING.md`](CONTRIBUTING.md) (human setup, permissions,
SIP, signing, releases), [`docs/api/README.md`](docs/api/README.md) (the REST API in prose) and
[`docs/OBSERVATION_LADDER.md`](docs/OBSERVATION_LADDER.md) (how each inbound event is
observed). The rest are in "Where to go" above. A file's header states its design and the
failure it prevents: read it before changing the file.
