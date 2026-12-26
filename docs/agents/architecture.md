# Architecture

How the server is put together, and which layer a change belongs in.
Subsystem detail lives alongside: [`../../docs/EVENTS.md`](../EVENTS.md),
[`../../docs/AUTH.md`](../AUTH.md).

---

**Platform floor: macOS 14 (Sonoma).** `Package.swift` declares `.macOS(.v14)`. It is set by
Hummingbird, which declares `.macOS(.v11)` and then gates its entire public API behind an
`@available(macOS 14)` availability macro, so check a dependency's macros, not just its
`platforms:`, before adopting it.

## The shape

```
BlueBubblesApp (SwiftUI)  ─┐
bluebubbles-server (CLI)  ─┴─> BlueBubblesServerCore ──> BB* modules
```

Two front ends, one core. `BlueBubblesServerCore` is the composition root, the only target
that knows the whole graph; the handler and interface layers are targets of their own below it
([Three targets, not four directories](#three-targets-not-four-directories)), and every module
below those takes what it needs as a parameter and knows nothing about the whole. The other
executables (`bb-appcast`, `bb-openapi`, `bb-parity`) are tools, listed in the table.

### Modules

| Module | Responsibility |
|---|---|
| `BBCore` | Domain primitives, `BBError` and the alert identity types (`Subsystem`, `AlertKey`) with the constants several modules share, `Subprocess`, retry/debounce, Apple timestamps, `ChatGUID`, `FileTypes`, and `JSONValue` with its object builder, its JavaScript-style coercions and `Page`. A leaf: it depends on nothing |
| `BBDiagnostics` | Structured logging **and, separately**, the alert center |
| `BBSettings` | Typed `Setting<T>` descriptors and the registry, and `SettingsStore` over its parts: `SettingsResolver` (which layer wins, pure), `SettingsRepository` (the `setting` table's SQL) and `SecretSettings` (Keychain writes and their rollback); feature flags |
| `BBServiceKit` | `Service` protocol, registry, dependency graph, supervision, manifests |
| `BBBuiltIns` | The built-in services as data: manifests, tool descriptors, enablement, and `ServiceSettingsBridge`, which applies a manifest's fields to the settings store |
| `BBFaceTime` | FaceTime link minting, hand-off tracking and cleanup: a coordinator with its own state, above `BBPrivateAPI` |
| `BBPersistence` | `AppDatabase` (ours, read-write), `ReadOnlyDatabase` (`chat.db` and Apple's other files), `ChatDatabaseLocation`, and `IntrospectedSchema`, the column check every read of Apple's files builds its `SELECT` from |
| `BBIMessage` | `chat.db` repositories, `SchemaProfile`, mapping a statement's cells onto the row types, `ChangeDetector` |
| `BBIMessageModel` | What a `chat.db` row and a message filter are: `IMessageRow`, `ChatRow`, `HandleRow`, `AttachmentRow` and the fingerprints, `SchemaColumn`, the decoded `attributedBody` (`AttributedBodyDecoder`), `StoredStickerPlacement` and `MessageFilter`. A leaf on `BBCore` and the typedstream shim (`imessage-model-is-a-leaf`), so a module that reads a row can name one without linking GRDB or a reader. A row is built from cells only in `BBIMessage`, through package-visible initializers |
| `BBContacts` | Streaming contact ingest, persistent address index |
| `BBSerialization` | The message, chat, handle and attachment serializers and their configuration, and `AttachmentMetadataReader`, which reads a row's file once: the single definition of "what a message looks like". Sits on the row types in `BBIMessageModel` and reaches no reader (`serializers-are-handed-rows` in `Tools/package-graph/check.py`), so the event bus and the socket above it do not reach `chat.db` |
| `BBMediaFacts` | What an attachment's file says about itself (`AttachmentMetadata`, `ImageTraits`, the `MediaProbe` header reads) and what a download turns it into (`AttachmentDelivery`). A leaf with no dependencies, below both the serializers and `BBMedia`, so the two agree without either linking the other |
| `BBAuth` | Authentication schemes, access control, enrollment, device registry |
| `BBAudit` | The audit log: the event envelope and kind catalog, the `audit_event` table, the recorder every emitter holds, retention, CSV export, the syslog forwarder. Below `BBInterfaces`, so an interface can record what it changed |
| `BBRouteContract` | What each route reads from its request (`InputField`, `RouteInput`, the v1 rule vocabulary) and the per-route declarations, below both the route table and the request mappers that read them. A leaf on `BBCore`. See [`api.md`](api.md#route-inputs) |
| `BBHTTPAPI` | `RouteTable` and `AdditiveRoutes` (one file per family), `ResolvedRoute`, the request stages, the response envelope and `ErrorRenderer`, the Hummingbird router `HTTPAPIBuilder` builds, multipart. Reaches nothing from the domain |
| `BBHTTPClient` | `HTTPTransport`, the one door for a request that leaves this machine, and `URLSessionHTTPTransport`, its one implementation. A leaf on `BBCore` (`http-client-is-a-leaf`); the composition root builds the instance every client is handed |
| `BBHTTPServer` | `HTTPListener`: binding the port, the websocket upgrade and TLS around the router `BBHTTPAPI` builds, and reporting a listener that stopped on its own. Below the domain (`listener-below-domain`) |
| `BBSocketIO` | Native Engine.IO / Socket.IO implementation |
| `BBEvents` | Event bus, sinks, payload codecs, webhook delivery |
| `BBPushKit` | FCM and Firebase provisioning: entirely optional |
| `BBMetrics` | `ServerMetrics`: the sampled numbers, the minute roll-up and the thirty-day history Home draws. Reads its sources through closures the root supplies (`metrics-read-counters-only`) |
| `BBProxy` | ngrok / Cloudflare / zrok / Tailscale / dynamic DNS / LAN |
| `BBAppleScript` | OSAKit send path for installs without the Private API |
| `BBPrivateAPI` | Client and transport for the injected helper |
| `BBSystem` | NSWorkspace, permissions, SIP, SMAppService and the launch agent contract, the network path observer, the call log, FindMy, and TLS provisioning (`TLSProvisioning`, `CertificateKeychainStore`, `CertificateProvenance`) |
| `BBCertificates` | The TLS material: the self-signed certificate, validating an imported one, and the legacy `Certs/` files an install is adopted from. A leaf on `BBCore` and the certificate packages, so the listener takes `CertificateStore.Material` without the system layer; the Keychain store and provisioning are `BBSystem`'s (`CertificateKeychainStore`, `TLSProvisioning`) |
| `BBGenmoji` | Generating a Genmoji: the support decision, Image Playground's headless creator and, on macOS 27, its hidden sheet. A leaf on `BBCore`, linked by the Genmoji interface and the composition root only |
| `BBHostInfo` | What `server/info` reports about this Mac and the LAN address the connection methods publish: hostname, iCloud account, interface addresses, clock offset. A leaf on `BBCore`, so `BBProxy` and `BBBuiltIns` need nothing from `BBSystem` |
| `BBTooling` | Finding, downloading, verifying and version-managing external binaries |
| `BBUpdates` | Appcast, semantic versions, update checking. Opens no database, because `AppcastTool` links it |
| `BBLicenseModel` | The licensing vocabulary: tiers, entitlement tokens, statuses, the pure evaluator, the price list and the gate that enforces it. A leaf with no I/O, so the route table can name a feature and an interface can refuse one |
| `BBLicenseRuntime` | The licensing machinery: the stored license, the issuer client, the machine fingerprint and the live status `SubscriptionGate` reads. Separate from `BBLicenseModel` because it reaches settings and the network |
| `BBExport` | Exporting and importing a server: the per-section ZIP, the sealed secrets envelope, and which settings travel |
| `BBInterfaces` | The domain layer: what an operation MEANS. **Does not depend on BBHTTPAPI** |
| `BBMedia` | Attachment conversion, the upload store, blurhash, the conversion gate, transcript backgrounds. Infrastructure the domain layer calls, not domain logic. Reads files, never rows: `media-reads-files-not-rows` keeps chat.db and the serializers out of it |
| `BBAppStore` | The `app.db` repositories — scheduled messages, alerts, webhooks, devices, backups, the metrics history — the schema they contribute, and `InterfacesArchive`, their export section |
| `BBHandlers` | The HTTP controllers. Parse, call one interface, serialize, return |
| `BBMCP` | The Model Context Protocol endpoint behind one function, `MCPEndpoint.handle`: JSON-RPC, both protocol eras, the tool registry, the read tools and their sanitizer, cursors and read budget, and the sending tools behind one gate (`MCPSendGate`). Above `BBInterfaces`, below every transport; reads only through the interfaces: it takes the row types from `BBIMessageModel`, `mcp-reads-through-the-interfaces` refuses it an edge to `BBIMessage`, `BBPersistence`, `BBAppStore` or GRDB, and `MCPLayeringPolicyTests` refuses SQL in its text and a re-export of any of them |
| `BBOpenAPI` | Generates `docs/api/openapi.json` from the route table |
| `BBParity` | Replays recorded response fixtures and diffs them against live output |
| `BBDocs` | Renders the generated sections of the documentation from the declarations they list, and checks the committed text against them (`docs-generator-ships-nowhere`) |
| `BBLintConfiguration` | TOOLS ONLY: `.swiftlint.yml` read in the shape it is written in, for `bb-docs` and `SwiftLintConfigPolicyTests`, so the banned-pattern table and the test cannot read the file differently. A leaf; nothing ships it (`lint-configuration-ships-nowhere`) |
| `BBPrivateAPICatalog` | Which Private API capabilities exist, and the macOS floor each one needs |
| `BBShortcuts` | The user-installed Shortcut, which is the only group-chat path without the Private API |
| `BBTypedStreamShim` | TESTS ONLY: the Objective-C barrier around `NSUnarchiver`, the reference `TypedStreamReader` is held to. Nothing ships it (`nothing-ships-nsunarchiver`) |
| `BBPrivateAPIContract` | The helper protocol both ends link: actions, wire keys, `WireJSON`. Under `Helper/`, and a leaf, because it is compiled into the injected dylibs |
| `BlueBubblesServerCore` | The composition root: builds the graph, owns `AppContext`, registers services. See below |
| `BlueBubblesServer` | The headless CLI, `bluebubbles-server`: argument parsing and the archive commands over the composition root |
| `BlueBubblesApp` | The SwiftUI app: the views, the shell (`AppModel`, the facades, the factory, the attachment list) and the models and policy that name `AppModel` or the composition root; see [`app.md`](app.md) |
| `BlueBubblesAppCore` | The app's state and decisions without its views: the child and page models, `Policy/`, `Navigation/`, `ScreenModel`, `asOperator`. Imports no SwiftUI and links neither the app nor the composition root (`app-core-below-the-views` and `SDK_IMPORTS_REFUSED` in `Tools/package-graph/check.py`), so `BlueBubblesAppCoreTests` builds without the views |
| `AppcastTool` | `bb-appcast`, the release pipeline's appcast tool: signs an artifact, adds a release, verifies a feed |
| `OpenAPITool` | `bb-openapi`, which generates the OpenAPI document and reports fixture coverage |
| `ParityTool` | `bb-parity`, the side-by-side comparison against a running reference server |
| `DocsTool` | `bb-docs`, which rewrites or checks the generated sections of the documentation |

Every directory under `Sources/` has a row here; `DocumentationDriftTests` fails the build on
one that does not.

`Package.swift` declares the edges and `python3 Tools/package-graph/check.py` holds them, in
two ways. It fails on drift (a dependency declared and never imported, or imported and never
declared), and it fails on DIRECTION: its `LAYERS` table says what each layer must never
reach, checked against the transitive closure of the declared dependencies, so a path two
hops long is refused as surely as a direct edge, and the failure prints the path. The leaves
(`BBCore`, `BBPrivateAPIContract`, `BBLicenseModel`, `BBHostInfo` and the rest) may reach only what
the table lists; the domain layer may not reach a transport; the HTTP layer may not reach
`chat.db`, the serializers or the event bus; nothing but the two executables reaches the
composition root. A path the table refuses and the graph still has is a named exception in
the same file, with the reason it stands and what would end it, and one that is no longer
needed fails the check. Run it after touching any `import`.

### `package` shares a declaration; `public` is what leaves the package

A declaration another target in this package uses is `package`, never `public`. `public`
marks the one surface something outside the package links, so it stays small enough to
read, and a declaration nothing uses is not mistaken for API by a reader or a dead-code
tool. Two things are outside:

- **`Tools/send-probe`**, a separate package that links the `BBAppleScript` and `BBCore`
  products to drive the real AppleScript send. What it calls is `public`: the sender, its
  runner and `MessageSendError`, `MessagesScripts.supportedServices`, `ChatGUID` and
  `ChatMatchPlan`, and the types their signatures name. The rest of both modules is
  `package`.
- **The C entry point of each injected dylib**, the `@_cdecl` function its bootstrap
  constructor calls on load (`bluebubblesHelperMain`, `bluebubblesFaceTimeHelperMain`).

A test reaches `package` declarations with a plain `import`; `@testable` is kept only where
a test needs an `internal` one. An `@inlinable` body may reference only `public` or
`@usableFromInline` declarations, so a `package` one it reads is marked `@usableFromInline`
(`MappedRow`, `ColumnIndex`). The public-declaration rule in `.swiftlint.yml` fails
`swift build` on `public` anywhere under `Sources/` or `Helper/` outside the files holding that
surface, which are its excluded paths.

---

## Three targets, not four directories

```
BlueBubblesServerCore   builds the graph, owns AppContext, registers services
        |
        v
BBHandlers              thin: parse request -> call an interface -> serialize -> return
        |
        v
BBInterfaces            the business logic and its repositories; shared by HTTP,
                        socket and the SwiftUI app. NO transport dependency.
```

They are separate targets so that **the direction is checked rather than reviewed**. A domain
type reaching for a status code fails `python3 Tools/package-graph/check.py` whichever way it
is attempted: an `import BBHTTPAPI` with no declaration is drift, and declaring the dependency
as well breaks the `domain-below-transport` rule, as does a path through any other target.

The Swift compiler enforces none of this. It resolves any module reachable transitively, so an
undeclared `import` compiles locally, and a declared one compiles everywhere: **the graph check
is the enforcement, and it runs in CI**. Run it after touching any `import`.

**A capability protocol lives in the lowest target every one of its composers links.** The
ones the handlers, the composition root and the app all compose (`InterfaceProviding`,
`SettingsProviding`, …) are in `BBInterfaces/Capabilities.swift`, so the app does not link the
HTTP controllers to name one. The ones only handlers compose (`AccessControlProviding`,
`TokenAuthProviding`, `UpdateInstallerProviding`) are in `BBHandlers/HandlerCapabilities.swift`,
so the domain layer does not import auth and updates for them. The ones only services compose
are internal to `BlueBubblesServerCore/Composition/Services/ServiceCapabilities.swift`, because
naming the tool manager or the socket transport would drag them into the domain layer, and
`RuntimePublishing` is a privilege a handler should not be able to name. A capability only one
service would compose is not declared at all: that service's `Host` is a value (below). The
`extension AppContext: …Providing {}` conformances in `AppContextCapabilities.swift` are the
whole of what joins them.

**macOS permissions are declared, shown, and — for `.required` — a START GATE.** A
`ServicePermission` carries the id, whether it is `.required` / `.recommended` / `.feature`,
and a purpose sentence in the service's own words. `ManifestValidator` checks each is named
once and has a reason: a permission with no stated reason is one a user can only refuse or
blindly accept.

**A `.required` permission is a gate.** `ServiceRegistry.performStart` refuses a start for
any `.required` permission the check refuses, and the service waits in `ServiceMachine`'s
awaiting-a-permission phase with the reason on its health, so a service that will not start
for want of Full Disk Access is behaving as designed. `.recommended` and `.feature` are NOT
gates; they degrade a feature and are reported where that feature is.

### How a grant reaches a service

macOS sends no notification for a TCC change, so `PermissionsMonitorService`, which follows the
probes, reports each permission that became granted to `ServiceRegistry.permissionsGranted(_:)`.
The registry decides from the manifests who it concerns, so nothing keeps a list:

- **No instance, and it declares that permission `.required`:** started. `performStart` checks
  everything again, so one still missing another permission, switched off, or declined by its
  gate stays inactive.
- **Running, and a `PermissionRespondingService`:** told, in its lane. `ContactsService` runs a
  pass. A running service is never restarted for a grant.

`PermissionsService.request` broadcasts, so a dialog answered here is reported at once; a change
in System Settings is reported at the next probe (two seconds with a status page on screen and
the app frontmost, sixty otherwise).

**Full Disk Access also has a database to open.** `AppContext` holds the read path in a
`LateReadPath`, behind a lock, and the registry's gate (`ServerComposition.permissionGate`) opens it when
that permission reads as granted. They are one step because the gate is the last thing before a
service's instance is made: a server that started without the grant would otherwise pass the gate
and throw "chat.db is not readable". Whether macOS applies a grant to a process already running
is decided by macOS, and the probe is what says: it opens the file. If it still says denied, a
relaunch is what is left, and the Permissions page says so. **The open can still fail with the
grant in place**, so each retry under a restart policy asks the gate again, and a service reads
`messages` in `start()`, because a retry reuses the instance it made first.

**A refusal must not break what a service has promised.** `Service.beforeGates` is called on the
type, in the service's lane, at the top of every start the registry attempts, ahead of the
permission, enablement and gate checks. `MessageSearchIndexService` deletes its index there, so
"turning this off deletes it" holds without Full Disk Access. The default does nothing.

`PermissionGrantTests` and `PermissionGrantRoutingTests` drive all of this through an injected
probe. No test can make a real TCC grant.

**A permission cannot be a security boundary between services.** macOS grants TCC to the
APPLICATION, so once BlueBubbles has Full Disk Access every line in the process has it. A
permission is therefore a lifecycle gate and a statement to the user: what the declaration
buys is knowing what a service will reach before enabling it. It renders on the service's
page, which makes accuracy a correctness property even with no boundary behind it. The
permission set is open (`PermissionID` is a `RawRepresentable`, so a manifest can name an id
this binary does not define), and an unrecognized id renders as its raw identifier rather
than disappearing. Nothing loads a third-party manifest; see
[`../../Sources/BBBuiltIns/AGENTS.md`](../../Sources/BBBuiltIns/AGENTS.md).

**A view reaches the server through a grouped facade, never through `AppContext`.**
The doors are narrow, and `AppModel` groups them by what a screen is doing (`security`,
`messaging`, `delivery`, `subscription`, `monitoring`, `connection`), with the facades declared
in `ServerAccess.swift` and `settings` and `serverAdmin` left flat because no group fits them. A flat list on the
model every view holds grows by a line per capability, and every screen then reads as though it
might touch any of them; see
[The app reaches the server through grouped facades](decisions/architecture.md#the-app-reaches-the-server-through-grouped-facades).
`AppModel.context` stays private, so a facade is
the only way in, and no door returns the context as a capability existential (a cast would
recover the container from it): a protocol-typed door returns a private forwarder. This is
deliberately NOT the protocol-composed `Host` pattern a service uses:
a service is constructed once with what it needs, while a SwiftUI view is re-evaluated
constantly and reaches state through `@Observable`, which existentials fight for a benefit that
is organizational only.

**A service reads settings through its scope, never through the store.** `ScopedSettings` is
built from the service's manifest and refuses anything the manifest does not declare:
`get`/`set` throw, and `valueOrDefault`/`trySet` return the default while logging at error
level for call sites with no error channel. A read with no channel is a manifest bug, so it
also traps in a debug build and in the tests (`ScopedSettings.UndeclaredAccess`). **A
service's own fields are typed handles** (`ManifestField`): it reads one by key path into its
manifest's field set (`scoped.own(\NtfyFields.topic)`, `host.own(\.region)` for a connection
method) and gets a `Bool`, an `Int?` or a `String` back, parsed in one place. A field the set
does not declare is not a property, so that read does not compile; `ManifestValidator` holds
the set to the form in both directions and each handle's type to its field's kind, and the
scope still refuses, at the read, a handle from a set its manifest was not built from. A core
`Setting` has no field set to hang a key path on, so `ServiceSettingsDeclarationTests` reads
every service's core-setting accesses against its manifest from the source, and an undeclared
read on a path no test takes is still found. Entitlements name settings by their declarations
(`.readSettings([Settings.socketPort])`) and hold their storage keys. **There is no built-in exemption.** A secret is
refused to everyone and cannot be declared at all: `ManifestValidator` rejects a manifest
naming one. **A service is never handed the store**: its `Host` takes
`ScopedSettingsProviding`, which answers `scopedSettings(for: Self.manifest)` and nothing
else, and `ServiceHostPolicyTests` refuses `SettingsProviding`, `SettingsStore` or a
hand-built scope under `Composition/Services/`. Work that genuinely needs the store (adopting
the core `ntfy_*` keys, token included, into ntfy's namespace) is the composition root's, and
runs before any service starts. The handlers keep `SettingsProviding`: they have no manifest
for a scope to check against. **Nor is a service or a handler handed the secret store**: a
secret cannot be declared, so the store would be every secret at once. A consumer of
Keychain items takes the store that owns them (`PushCredentialProviding` for the Firebase
documents, `CertificateKeychainStore` through the HTTP service's host), and
`ServiceHostPolicyTests` and `HandlerBoundaryPolicyTests` refuse `SecretStore`, and `secrets`
read off the container, in both directories.

**Handlers are thin and interfaces are where logic lives.** The test: *could the SwiftUI
settings window call this without going through HTTP?* If not, it is in the wrong place.

This is what keeps the SwiftUI app off the HTTP API and out of a parallel IPC channel layer.
Logic written into a handler is logic the app cannot call, and the only way to reach it then is
to add a hand-written channel on both sides: one per operation, forever.

**Interfaces return typed values, never wire JSON.** `interfaces.message.query(...)` returns
`[MessageProjection]`, `send…` returns `SendOutcome`, `countByService` returns `ChatCounts`,
`webhooks()` returns `[Webhook]`. Each has exactly one projection onto the wire: a `serialize`
on the interface, a static `serialize(_:)`, or a `json` property on the record, and the handler
calls it. An interface that returned pre-serialized JSON grew a second `…List()`/`records()`
method the moment the app needed the value, which is the drift this rule ends.

Absent-vs-null is not the handler's problem: whether a field appears is decided by
`SchemaProfile` inside the serializer, so moving the serialize call cannot change the bytes.

---

## Services and the registry

Every subsystem is a `Service` (`Sources/BBServiceKit/Service.swift`) with an id, declared
`dependencies`, and a restart policy. The registry derives **start order topologically and
stops in exact reverse**: there is no second hand-maintained list. Services start one at a
time, so where the graph leaves two unordered, `startPriority` breaks the tie before the
identifier does: the Private API declares `.late`, because its start relaunches Messages and
is bounded at three minutes, and in identifier order it came before the socket, every
tunnel and every sink. A dependent of a late service is late too. The socket declares
`.early`, which moves it alone to straight after the HTTP API, whose listener accepts the
sessions it heartbeats. **No lifecycle operation waits for a health read**: a transition asks
for a snapshot and carries on, and a `health` getter returns state rather than going to find
it out. See [Startup never waits on a health read](decisions/services.md#startup-never-waits-on-a-health-read).

```swift
protocol Service: Actor {
  static var manifest: ServiceManifest { get }   // id and dependencies derive from it
  associatedtype Host: Sendable
  init(host: Host)
  func start() async throws
  func stop() async
  var health: ServiceHealth { get async }
}
protocol ConfigurableService: Service { func apply(_ change: SettingsChange) async throws -> ReloadAction }
protocol GatedService: Service { func canRun() async -> Bool }
```

The declarations, with the defaults an extension supplies, are in
`Sources/BBServiceKit/Service.swift`.

**The manifest is the only place a service declares anything.** `id`, `dependencies`,
`watchedSettings` and `requiredPermissions` are all DERIVED from it: there is no second
declaration site and no protocol to remember to conform to. A service that needs Full Disk
Access says so in `permissions:`, and the registry reads it from there.

The built-in service ids are the members of `BuiltInManifests.ID`
(`Sources/BBBuiltIns/BuiltInManifests.swift`): the core services, the sinks, the integrations
and the six `proxy*` connection methods. Read the list there; `BuiltInManifests.all` is the
same set as manifests.

A service's registry key IS its manifest identifier: `Service.id` returns `manifest.id`, the
registry keys on `ServiceIdentifier`, and there is no second identifier type. A dependency is
written as `BuiltInManifests.ID.http`, the same value the manifest declares, so it cannot
silently name a service that does not exist.

A settings change is routed only to services whose `watchedSettings` intersect it; the returned
`ReloadAction`s are coalesced, and restarting a service restarts its dependents automatically.
It is also the moment a **gate is re-evaluated**: a `GatedService` that declined at startup has
no instance, so there is nothing for the routing loop above to reach, and `apply` therefore
attempts `start` for every registered service that has none and whose `watchedSettings` the
change touches. Without it, turning the Private API on writes `enable_private_api`, reaches
nothing, and injects no helper until a relaunch, which from the UI is indistinguishable from
the switch not working. A gate is the other way a service can be absent, beside the
Integrations switch `applyEnablement` handles.

**A service never hears its own write.** A write through `ScopedSettings` is tagged with the
service as its writer, per key (`SettingsChange.writers`), and `ServiceRegistry.apply` hands
each service the change without the keys it wrote (`excludingWrites(by:)`). A value a service
stores for itself is state, not an edit: zrok saving the token of the share it has just
reserved restarted the tunnel it reserved it for. The tag survives the change stream's
coalescing only where both halves agree on the writer, so a person's edit that a slow follower
reads together with the service's own write still counts as an edit. `watchedSettingKeys`
also subtracts what a manifest declares it WRITES, which is the same rule stated statically.

**Two services and one dependency edge can close a restart cycle, and neither declaration is
wrong on its own.** The writer tag only sees a one-hop loop. A connection method writes
`server_address`; `HTTPService` READS it (for a generated certificate's SAN) and restarted on
it; every connection method declares a dependency on the HTTP service, so they restarted with
it; and the restart reconnected the tunnel, which published the address again. Measured: the
listener rebuilt and cloudflared respawned about twenty times a second, indefinitely. So a
service that watches a key some OTHER service publishes routinely must decide per key whether it genuinely
has to restart; see `HTTPService.liveKeys`, and `SettingsStore.write` announces only the keys
whose stored value actually moved, which is the second guard for when a republished value is
unchanged. `PublishedAddressLoopTests` pins that the writer tag reaches the HTTP service
untouched, so `liveKeys` is what holds.

**The server's address is published, not routed.** A connection method stores
`server_address` and announces `new-server` through one collaborator,
`ServerAddressPublisher` (a member of `ProxyServiceHost`): the address is written
through the method's own scope, and announced only if the write moved it. The announcement is
handed to `ServerLifecycle.announce(serverAddress:)`, which returns at once, because the caller
is a tunnel coming up inside the registry's start and the durable half waits on Firebase.
Settings propagation announces nothing: deriving the announcement from the change stream
would send runtime state through the router to reach its one consumer, and make it depend on
nothing upstream coalescing or deferring the change.

**A settings change has two routes, and only two.** The registry, for what a service owns, and
`SettingsPropagation.unownedKeys`, for the access controller's policy and the log level. Those
configure objects that are older than any service and shared by several: the access controller
sits in front of both the HTTP middleware and the socket handshake, and the logging system
exists before the first service is built. Making either one a service would give it a
manifest, a place in the start order and a switch on the Integrations page, all wrong for the
object that decides whether a request is let in at all. `WatchedSettingsTests` accounts for
every declared key against these two routes and the structural set.

Every start, stop, restart and supervised retry for one service passes through that service's
**lane** in the registry: a chain of tasks, one per service, each waiting for the last. The
actor is free while a service's own `start()` runs, and the lane is what stops a `stop` or a
second `restart` from landing in that window: it waits, then runs against a service that is
genuinely up or genuinely failed. `health()` reports `.starting` while a start is in flight.
**A start that throws is stopped in the same lane before anything else happens**: before
the next retry, and before the registry gives up. So a service's `start()` never unwinds its
own partial work, and its `stop()` must undo a start that got part-way and tolerate being
called twice (`Service.stop()` says so).

**A service's place in its lifecycle is one value.** The registry keeps one `Slot` per service,
and the state in it is a `ServiceMachine`: queued, stopped, off, awaiting a permission,
declined, given up on, starting, undoing a start that threw, running, awaiting a retry, giving
up, stopping. The instance lives inside the phases that have one, so "an instance whose state
says it is not running" cannot be written. Every change is an event to a pure function
(`ServiceMachine.handle`) that returns the effects, and the registry is the adapter that runs
them: the start, the undo, the backoff (`retrying` with the policy's `retrySchedule`), the
give-up. An event naming an instance is ignored unless the service is still on it, which is
what makes a report from an attempt a stop has overtaken harmless.
`ServiceMachineTests` walks every phase against every event; `RegistryInvariantTests` checks
the registry against what its services saw after each operation.

Each service is an `actor`: `Service` refines `Actor`, so this is checked rather than asked
for, or `@MainActor` where it touches AppKit. Its own state is an ordinary `private var`. If
you are reaching for a lock, or for a single-purpose actor to hold one `Task`, you are
probably in the wrong type.

### Health is read on demand and published on report

**A reason is a `ServiceHealth.Reason`, and a screen decides on its case.** The registry's
own reasons (`.notStarted`, `.switchedOff`, `.dependencySwitchedOff`, a gate's
`.disabledByConfiguration`) and a tunnel's `.notConnected` are cases; anything a service says
in its own words is `.custom`, which a string literal is. `isRoutine` switches on the case,
so rewording a sentence cannot put bookkeeping in front of a person. A literal spelled like a
named reason is refused by a SwiftLint rule in `.swiftlint.yml`, at build time.

**Which group a state is in is `ServiceHealth.classification`, and every screen asks it.**
Working, on its way, off, waiting on a person, impaired, or down: Home's counts and problem
list, the status line's tone and Try Again, the connection indicator, whether the published
address is shown, and the background list all decide through it, and choose only their own
words and colors. A screen switching over the cases to decide one of those is how they came to
disagree (the registry's state between a restart's stop and its start was "off" on Home and a
failed listener on Connection). `ServiceHealthAgreementTests` holds each reader to the table in
`ServiceHealthClassificationTests`. A service whose own loop has ended reports `.stopped`,
which is down; `.inactive(.notStarted)` is the registry's, and is on its way.

`health` is a getter the registry reads when it publishes, and it publishes after a
transition it performs, on `noteHealthChanged(_:)`, and on its liveness tick, withholding a
snapshot equal to the last one so nothing downstream churns. A report names the service that
made it, and only that service's `health` is read again; the transitions and the tick read
every service. So a `health` computed from
state that moves without the registry (a runtime's status, a listener that died, a permission
revoked in System Settings, a webhook added over the API) has to report each move through
`HealthChangeReporting`, or the app shows the value captured at the last publication for as
long as the server runs. The liveness sweep is
the safety net for the one state with no event (Login Items approval), measured in tens of
seconds, and not the answer for anything that has one. `ServiceHealthReportingTests` scans
every service whose `health` awaits something and fails the build on one that never reports,
unless it is exempted there with the reason.

### What a service is built from

`Service.Host` is an associated type, and it **is** the service's dependency list. A service
declares the capabilities it uses and is handed nothing else:

```swift
actor SleepPreventionService: Service, ConfigurableService, GatedService {
  typealias Host = any ScopedSettingsProviding
  private let scoped: ScopedSettings
  init(host: Host) { self.scoped = host.scopedSettings(for: Self.manifest) }
}
```

The registry is generic over one host, so `register(_:)` on its own would force every service
to name the whole container in order to reach two members of it. `register(_:from:)` takes a
projection: written at the call site as `registry.register(MyService.self) { $0 }`, so the
check that the host can supply what the service asked for is still made by the compiler, and
lands where the wiring is instead of inside an initializer.

When the set a service needs is large **and cohesive**, the answer is a purpose-built host
value rather than a longer composition. `HTTPService` is the example: the members of
`HTTPServiceHost` are not independent capabilities it happens to want, they are between them
everything required to stand up the listener, and a protocol naming all of them would be `AppContext`
under another name. `HTTPServiceHost` names the job instead, the composition root projects
into it: `registry.register(HTTPService.self) { HTTPServiceHost($0, handlers: handlers) }`,
and the service can be built in a test from values rather than from a whole server.
`ProxyHost` is the same shape one level down.

**A capability with one consumer is a host value, not a protocol.** A protocol the container
conforms to for one service is a forwarder, a conformance and a name that buy nothing a
stored member of a struct does not, and it leaves that service's tests nothing to build but the
whole container. So a host value such as `ProxyServiceHost` or `MCPServiceHost` names what its
service is built from, with an `init(_ context: AppContext)` projection beside it that
`registerServices` calls. A suite about one service builds its host from
`ServiceHostFixture` (in-memory parts); a suite about the join projects it from
`AppContextFixture`, because the join is what it tests. A host asks `scopes` for the
service's own scope, so the scope rules hold unchanged.

Use the composition when the members are capabilities several services share (the scope,
the logger, the health reporter, the interfaces); use a host value when the member is the
service's alone or the set is one job's worth of plumbing. **Nothing takes `AppContext`.** The
container is what the composition root assembles, never what a service is handed.

**Some services publish as well as consume.** Each constructs something while it runs
(`ContactsService` the ingestor, `MCPService` the MCP endpoint) and hands it to the container so
handlers, the app and `interfaces()` can reach it; the `RuntimeKey` declarations are the list. **Each is a `RuntimeKey`**: its name, its type, and what a write
to it does besides storing the value (`RuntimeKey.pushDelivery` points client activity at the
new push service; `RuntimeKey.privateAPI` announces a changed runtime). Adding a published
runtime is adding a key. A service publishes through a `PublishedSlot` built from its key and
the publisher, whose `withdraw()` takes back only what that slot handed over. It lands in
`RuntimePublications`, which **invalidates the cached interfaces only on a write to a key the
bundle read while it was built**: it records the keys `interfaces()` reads, so the rule is
measured rather than listed, and `RuntimePublicationsTests` proves both halves (a write to an
unread key leaves the bundle cached; a write to a read key rebuilds it). One capability,
`RuntimePublishing`, carries every key, and it is **internal to `BlueBubblesServerCore` on
purpose**: publishing a runtime is a service's privilege, and a handler able to hand over a
Private API client (or withdraw the one that is there) would be a bug that type-checks. A
publish and its withdrawal live in one protocol so nothing can take back what it never
supplied.

### Adding a service

The order is the `add-a-service` skill, and where each piece goes is the "Where do I add…?"
row in `AGENTS.md`. Two rules from it belong here: a service never takes `AppContext`, which is
the one signature that says nothing about what it needs; and an optional subsystem that is
unconfigured is **absent, not disabled** (`GatedService.canRun`), never constructed and its
routes never registered.

---

## The composition root

`ServerComposition` is the only code that knows the whole graph. It is one type split by concern:
`Sources/BlueBubblesServerCore/Composition/ServerComposition.swift` holds `assemble`, which calls
every step in order, and each `ServerComposition+*.swift` beside it holds one step (storage, the
read path, the shared services, the transport, the services, the routes, start and stop). A test
that pins a wiring line reads the whole family through `SourceScanner.family`. It guarantees three
things:

1. **The server starts even when things are wrong.** No Full Disk Access, no Firebase, no
   helper: it still comes up, so the user can reach the UI and fix it.
2. **Optional subsystems stay absent when unconfigured**, rather than running degraded.
3. **Start order is derived; stop order is its exact reverse.**

`AppContext` (`Composition/AppContext.swift`) is the shared handle, assembled from the four
groups `ServerComposition` builds: storage, the read path, the shared services and the
transport. It **holds references and does not act**, and the compiler holds it to that: it
is a `Sendable` final class, so every stored member is a `let`. It is `package`, not
`public`, and so is each member another module needs; the rest are internal. The jobs that
are not holding are four collaborators it holds:

- `InterfaceFactory` builds the interfaces from the same four groups, with whatever changes
  at runtime passed in, and answers two decisions the container does not make (whether
  Contacts is on, what reloading push does). An interface that holds no state and
  reads nothing late is a `let` built once; one over the read path (`admin`) or a Keychain
  actor (`pushCredentials`, `certificates`) is built per access, and says why. The contact
  interface is built once by the container (`contactInterface`, `ContactInterfaceProviding`)
  and asks for the published ingestor per call, so the routes, MCP, FindMy and the app hold
  one instance, outside the bundle that is nil without Full Disk Access.
- `RuntimePublications` is what services publish, keyed by `RuntimeKey`, the interface cache
  invalidated by a write to a key it was built from, and the Private API runtime's change
  stream.
- `ServiceControl` is the registry and the lifecycle, which exist only after the container
  does. A call before `finishWiring(registry:)` is logged at error level and recorded in
  `callsBeforeWiring` (`AppContextWiringTests`), never dropped in silence; a call after the
  registry has gone is a shutdown, and is not.
- `LazyCollaborators` is what is built on first use, the FaceTime and restart coordinators
  among them; `stopCoordinators()` stops those that were built, at server stop and when the
  Private API service stops, and builds none.

`AppContextCapabilities.swift` forwards each capability to one of those in one line.
Whole-server verbs live on `ServerLifecycle`, device and webhook administration on
`DeviceDirectory` and `WebhookDirectory`. Note the accessors:
`interfaces()` returns `nil` when there is no message access, and `requireInterfaces()` (an
extension on `InterfaceProviding`, not the container's) throws `InterfaceError.unavailable`.
A handler does not call it: a route that reads `chat.db` declares `requires: .chatDatabase`,
the router's `ChatDatabaseStage` refuses before the handler runs, and the handler is
registered `reading:` the context and handed the interfaces.
The SwiftUI app reaches state through the facades in `ServerAccess.swift`, the one file that
reads a member of `AppContext`: `AppModel` names the container only to build them
(`FrontEndPlumbingPolicyTests`).

**Nothing resolves a service by type.** The registry's `ServiceRegistry.service` is internal,
for tests through `@testable`, and the container has no generic lookup by type. A lookup by
type returns nil silently when it misses, and a nil reaching the route gate as "no helper"
would make a service renamed, deregistered or switched off refuse every Private-API route
while `server/info` went on reporting the helper as connected. Both read
`RuntimePublications.isHelperConnected`, which asks about the Messages helper with its switch on, and
`HelperConnectedAgreementTests` drives the container through every state, the FaceTime-only
configuration included, asserting they cannot come apart. A component that needs something a
service owns takes a capability protocol; a service that has something to share publishes it
into the container, as `PrivateAPIGatedService` does with the client and the runtime.

**Setup is a plan, not a script.** `OnboardingFlow.swift` declares every step as data: when it
is included (a function of the goals chosen on the first screen and the connection method), whether
it may be skipped, and what gates Continue, and `OnboardingPlan.steps(for:)` filters the catalog.
The wizard shell walks the plan; each step's view embeds the existing settings surface
(`PermissionRow`, `SettingRow`, `ServiceFormView`, `ManagedToolSection`,
`ConnectionMethodAttentionSection`, `FirebaseView`, `WebhooksView`) rather than re-drawing it. The rules live off the view so `OnboardingFlowTests` can
assert the branches: a phone gets Firebase for notifications, a desktop client behind a tunnel gets
it for address updates only, one on a fixed address never sees it.

**Adopting an Electron installation is its sibling, and it is deliberately not the same thing.**
Onboarding configures a server that has nothing; migration adopts one that already has settings,
credentials and certificates belonging to the Electron server. It is declared the same way: the
steps are data in `Sources/BlueBubblesServerCore/Migration/MigrationState.swift`, the work is
`MigrationRunner`, and `Views/Migration/MigrationView.swift` walks it, but three properties
separate it from setup:

- **Nothing moves without a click.** Neither `ServerComposition.build` nor `PushService.start`
  migrates anything: a migration silently run mid-composition is one the user never chose.
- **The state is per step and lives in `app.db`**, not one Bool and not `UserDefaults`, so the app
  and the CLI agree on what is already done and a partial migration resumes rather than restarting.
- **A blocking step stops the server; an optional one does not.** `MigrationStep.isBlocking` is the
  distinction: settings, secrets and push credentials block, because a server that comes up without
  them comes up on defaults with no password. Certificates never block: `CertificateStore`'s
  directory *is* this server's own, so a pure-Swift install with an imported certificate already has
  files there, and refusing to boot over them would break a working headless server.

The two front ends diverge only in how they refuse. `AppModel.start` runs a preflight after the
instance lock, sets `ServerPhase.migrationRequired` and presents the wizard. The CLI cannot present
anything, so it exits non-zero naming what it found and pointing at `bluebubbles-server migrate`; headless *app* mode
takes that same path, because `BlueBubblesApp` has already closed the main window by then and has no
surface to put a sheet on. Deleting the plaintext credentials the Electron database still holds is a
separate subcommand, `bluebubbles-server remove-legacy-credentials`, because it is the only irreversible step and it is exactly
what stops a user downgrading.

**TLS material lives in the Keychain, and `Certs/` is a source rather than a store.**
`TLSProvisioning.material` reads the Keychain; if it is empty and files are present (left by an
older build, or by the Electron server, which used the same directory) it adopts them, carries
their provenance into `tls_certificate_origin` / `tls_certificate_expires_at`, and deletes them.
Everything after that writes the Keychain only, through `persist`, which stores the material and
advances the renewal clock in one step. Two properties are worth keeping in mind because breaking
either is silent:

- **The clock is written wherever the material is.** Nothing else writes those rows but the
  migration runner, the import view and adoption. A renewal that replaces the certificate and
  leaves the clock behind makes `needsRenewal` permanently true, and the server renews on every
  start forever while each renewal reports success.
- **Provenance fails safe toward "the user installed this".** An unrecognized or unset origin
  reads as `.imported`, which is the value that stops the renewer. Only a certificate this server
  can prove it generated is ever replaced.

An unsigned build has no `keychain-access-groups` entitlement, so `SecretStore` falls back to the
legacy keychain: a different store, which is why the files were never a usable fallback for it.
Such a build generates its own self-signed certificate into its own keychain. A restore to a new
Mac is the one lossy case: items are `AfterFirstUnlockThisDeviceOnly` and do not travel, so a
self-signed certificate is regenerated silently and an imported one raises an alert saying it is
gone.

The window's chrome and the shared views (`BrandHeader`, `CopyableValue` and the rest) are the
app's, in [`app.md`](app.md) and `Sources/BlueBubblesApp/AGENTS.md`.

**The app does not start itself, and cannot restart itself; launchd does both.** The bundle
ships a launch agent at `Contents/Library/LaunchAgents/`
(`Packaging/com.BlueBubbles.BlueBubbles-Server.agent.plist`), registered with
`SMAppService.agent(plistName:)` by `LaunchAtLogin`. Its plist is the whole supervision policy:
start at login, restart on an unsuccessful exit, leave a successful one down. It covers the half
`ServerLifecycle` cannot: `execv` replaces the image on a DELIBERATE restart, and a crash, an
OOM kill or a `SIGKILL` leaves nothing running and nothing watching.
[Unattended means the app with no Dock icon](decisions/services.md#unattended-means-the-app-with-no-dock-icon-supervised-by-a-launch-agent-in-its-bundle)
has the measurements.

Four things about it are load-bearing:

- **The exit status is the instruction.** A quit is AppKit's exit 0, which launchd leaves down.
  A deliberate restart under the agent (`ServerLifecycle.replaceProcess`, the relaunch after a
  Full Disk Access grant) stops the services and exits with `LaunchAgentContract.restartExitCode`,
  which launchd starts again, rather than `execv`-ing a GUI process whose AppKit,
  LaunchServices and window-server state would all outlive the image they belong to. Outside
  the agent (the CLI, a `swift run` build) `execv` is still correct and still used.
- **A hand-opened copy hands over.** launchd supervises only what it started, so a copy a person
  opened, or the one an update relaunched, checks the agent's job with `launchctl` before
  anything else runs. When the agent is registered and idle, it leaves the person marker, kickstarts the agent
  and exits (`LaunchAtLogin.shouldHandOver`); the agent's copy reads the marker and behaves as
  a person's. `LaunchAgentContract.isAgentProcess` (`XPC_SERVICE_NAME`) is how each copy knows
  which it is, and the agent's copy that finds the single-instance lock held exits 0, because
  registering starts the agent beside the copy that registered it.
- **`.enabled` is trusted, and never repaired.** Background Task Management can hold records
  that do not work, and nothing readable separates them from ones that do; switching the
  setting off and on is the remedy. See
  [A registration macOS calls enabled](decisions/services.md#a-registration-macos-calls-enabled-is-trusted-not-repaired).
- **An upgraded install is cleaned up on every start.** `LaunchAtLoginService` removes the
  retired helper app's login item while launchd still runs it, and the Electron server's agent
  in `~/Library/LaunchAgents` when it names a BlueBubbles app; each would otherwise start a
  second copy at login.
- **It is not startup, and its row does not say "starting".** Every `SMAppService` call is a
  Background Task Management round trip that a busy Mac can take minutes over, and nothing
  waits on the answer, so the service reports running until the answer says otherwise
  (`LaunchAtLoginService.healthBeforeReconciling`). It asks once per start, and again on a
  timer only while a registration waits for approval in System Settings.

---

## One purpose, one implementation

**A rule, a check, a refusal, an error or a computation is written once, in the lowest layer
every caller shares, and callers call it.** The server has several ways in (the HTTP routes, the
socket, the MCP tools, the app, the command line) and will have more, so anything written at one
of them is missing from the others, and the gap shows only when somebody walks through it.

| It is | It lives in |
|---|---|
| Whether an operation is allowed, what it accepts, what it does | The interface in `BBInterfaces` |
| A decision with no I/O that several modules read (a price, an ordering, a match) | The leaf module that owns the vocabulary, such as `BBLicenseModel` |
| How to wait, retry, run a process, make a request | `BBCore`, `BBHTTPClient` |
| A row, card or field the app shows twice | `Sources/BlueBubblesApp/Views/Components/` |

An entrance keeps what is its own: reading its input, its order of refusals, and the words its
reader needs. It never decides again.

Three signs that something is in the wrong place, each of which means move it down before
adding to it:

- **The same condition is about to be written at a second entrance.** The first copy was
  already misplaced.
- **A test exists to keep two copies equal.** Delete the second copy, and the test with it. A
  test that holds a DECLARATION to the thing it describes is different, and fine.
- **A second error type means the same refusal.** One type, projected per entrance, as
  `InterfaceError` and `SubscriptionRequired` are.

Prefer the shape that cannot be forgotten: a required argument with no default, or a type only
the shared code can make. Two pieces of code that look alike and would change for different
reasons are not duplicates; leave them apart, and say so where a reader would wonder.

## Events

`ServerEvent` (`Sources/BBEvents/ServerEvent.swift`) is the **only** event vocabulary, and it is
client-facing and wire-constrained: every case exists because a client consumes it. There is no
second internal event stream and no subscription API. `EventBus` is an actor holding registered
sinks, and `emit` fans out to them.

Sinks are independently optional and there is **no primary delivery route**: socket (always),
`NotificationSink` for push (only if Firebase is configured) and ntfy, `WebhookSink`. A socket-only install is first-class
and must not warn about the sinks it lacks. **Registration is the on-switch**: an unconfigured
sink is *not registered*, never registered-and-disabled.

**The bus suppresses nothing.** Every registered sink is offered every event, and a sink declines
what it does not want in its own `accepts`. The two push suppressions the reference has
(`typing-indicator` and `new-findmy-location` are kept off FCM) are Firebase's alone and live in
`FirebaseProvider.referenceSubscription`, beside the transport they describe: applied at the bus
they took both away from ntfy too, which receives them. The only per-event rule the bus applies
is pacing (`EventPacing.minimumInterval(for:)`). Webhooks decline nothing they subscribe to.

**`emit` returns once the event is queued, never once it is delivered.** Each sink has its own
lane (`DeliveryLane`): a serial, bounded queue that drops the oldest, with a per-event timeout
(30 s default), so order is kept per sink and a slow sink delays only itself. **The same holds
one level down**: `WebhookSink` gives each webhook its own lane and `NotificationSink` each
provider, so a webhook that never answers delays no other webhook, and Firebase and ntfy do not
wait for each other. A webhook that keeps failing is paused at the alert's threshold and probed
at a doubling interval (`WebhookBreaker`). Nothing emits from a detached task to get around the
bus; a test that must observe delivery calls `settle()`, and shutdown calls
`flushPending(within:)`, which is bounded and logs how many queued events it abandoned.

Rate-limited events **coalesce rather than drop**, keyed per chat or device so a busy one cannot
starve a quiet one and a burst across many is not coalesced into one. `new-findmy-location` is
keyed by its device's `handle`.

Full subsystem reference: [`../../docs/EVENTS.md`](../EVENTS.md).

---

## The server's own numbers

`ServerMetrics` (`Sources/BBMetrics/ServerMetrics.swift`) is an actor `AppContext` owns and
`RunningServer` starts before the services and stops after them. Every few seconds it reads a
`Sources` value of closures that `AppContext.metricSources()` resolves per sample (the socket
server's connection count and sequence, `RequestMetrics`, the client-activity tracker, the
Private API runtime's connected helpers) plus `getrusage` and the process footprint, and
publishes a `Snapshot` on `snapshots()`. Two things feed it synchronously from other
isolation domains, through a lock: the event bus's dispatch observer, a tap rather than a sink
so an install with no sinks still reports "no sink" honestly, and `PushService.onReport`.
Each finished minute goes into the in-memory hour ring and into `MetricsStore` (`app.db`,
see [`database.md`](database.md)). `RequestMetrics` lives on the context rather than inside
the HTTP builder so a listener restart keeps counting into the same numbers.

The app never runs a timer of its own for any of this: `MetricsModel` (`AppModel.metrics`)
follows the stream and lands it on three properties that move at three rates (`snapshot` per
sample, `ring` per minute, `newMessageMinute` per message and at most once a minute), because
a SwiftUI view observes a property, and a chart woken by a memory reading it does not show
was most of what Home cost. `Sources/BlueBubblesApp/AGENTS.md` has the rules that follow.

---

## Diagnostics: logging and alerting are not the same system

These are two systems, and the split is enforced by convention. Coupling them (where writing an
error log also creates a user-visible alert) means every diagnostic log line becomes a
notification, and the notification list stops being worth reading:

- **Logging**: `swift-log` to OSLog plus a rotating file at
  `~/Library/Logs/bluebubbles-server/main.log`. **Never produces a user-visible item.**
- **Alerting**: `alerts.raise(...)`, always explicit. `UserAlert` carries severity, title,
  body, source, `dedupeKey` (repeats coalesce into an occurrence count), and a `Diagnostics`
  payload with redaction-aware typed context.

Whether an error reaches a person is decided where it is raised, never on the type: an
error is raised as an alert by calling `AlertCenter.raise(_:actions:)`, and one nobody raises
is logged or answered and interrupts nobody. Raised as itself, an error's `title`, `body`,
`domain` (as the source), `severity` and `dedupeKey` are the alert, through `UserAlert(_:)`;
the settings store's Keychain failure and the access controller's notices are built that way,
because their own sentence is what a person should read. Every other raise writes its alert,
because its wording is a value on the v2 alert and the cause's body is written for a log or
an API response. Either way an error conforms to `BBError`, so the sentence is written once,
on the type. `ErrorTypePolicyTests` holds `Sources/` to that, outside the two developer tools.
The decision is [An alert is raised, not declared](decisions/architecture.md#an-alert-is-raised-not-declared).

**An alert's source, an error's domain and a dedupe key are spelled once**, as constants on
`Subsystem` and `AlertKey`: in `Sources/BBCore/AlertIdentity.swift` when modules with nothing
else in common raise one, and otherwise in the one identity file of the lowest module that
does (`AlertIdentity+Proxy.swift` in BBProxy), so a new key rebuilds that module rather than
every target. All three reach clients
(the v2 alert carries the source and the key, and its diagnostic report the domain) and a key
is stored, so each value is frozen as it is, two spellings of one subsystem included where
both are on the wire. Neither type takes a string literal; `AlertIdentityPolicyTests` refuses
building one from a raw string anywhere else, and an identity file it does not list.

**One direction is wired, and only one.** Nothing that is logged becomes an alert; everything
that is raised is logged. `AlertCenter.raise` writes a line on both its paths — the new alert
AND the coalesced recurrence — at a level taken from the alert's own severity (`.critical` →
`critical`, `.error` → `error`, `.warning` → `warning`, `.info`/`.success` → `notice`, so no
alert ever sits below the default level). This is what an UNATTENDED install has, and the
distinction matters: the drawer and the badge are not missing — under the launch agent, and under
`--headless`, the app is running with its status item intact and the drawer is one click away.
They are simply unobserved, because nobody is sitting at that screen. `GET /alert` is the other
surface and it is pull-only over the listener that is down whenever there is anything worth
alerting about. So the log is the record that survives to be emailed in. It notifies nobody and
is not meant to — the claim is that the condition is findable afterwards.
`Tests/BBDiagnosticsTests/AlertLoggingTests.swift`.

**The alert BODY is never logged.** Bodies are free prose written at the call site, and
several interpolate what the redaction rules below forbid: `ProxyService`'s body carries the
server's own public URL, `AccessControl`'s carries a blocked IP. `Redaction.url` strips
credentials but keeps the host, so there is no wrapping that makes a body safe, and no
function that finds an address inside arbitrary prose. Title, source, code and occurrence
count name the condition; the body stays on the alert, where the drawer and `GET /alert` read
it.

### Error text a person reads has one door

`DiagnosticText.sentence(for:)` is the ONLY rule for turning an error into a sentence.
`String(describing: error)` in an alert body prints a Swift enum at the user; `BBError.body` is
the sentence written for them. Raw dumps are correct in LOG metadata and inside a typed error's
own `reason`, and nowhere else. Do not hand-roll a cast chain beside it, however short:
copies drift apart. `DiagnosticTextTests` pins the four steps, including
the `localizedDescription` step that makes `CocoaError` and `DecodingError` readable. The other
half is the type: an error declared under `Sources/` conforms to `BBError` (a `code`, a
`domain`, a `title` and the `body`), or to `LocalizedError` where it cannot link BBCore, so the
function has a sentence to find. `ErrorTypePolicyTests` fails the build on a plain one.

### What a log line carries, and at which level

The log is the artifact a person pastes into a public issue, so what goes in is decided by
that reader, not by whoever is debugging at the time.

**Levels.** One process-wide level, set by the `log_level` setting and applied live
(`LoggingSystemBootstrap.setLevel`; the change itself is logged at info so a later reader
can see where the debug lines start). Pick by what the line is FOR:

| Level | What it is | Examples |
|---|---|---|
| `info` | A state transition a support log wants by default | `Service started`, `Chat created`, `Scheduled message sent`, `Blocked a client after repeated failed logins`, `Log level changed` |
| `debug` | One line per unit of work, so a reader can follow one message through | `Request` (the HTTP access line), `chat.db changes detected`, `Announcing message change`, `Event dispatched`, `Broadcasting to sockets`, `Webhook delivered`, `Sending message` / `Message sent`, `Private API request` / `reply` |
| `trace` | Per-iteration chatter that would drown debug | `chat.db tick found nothing` (twice a minute), typing indicators, `Sink delivered` timing, daemon stderr |
| `warning` / `error` | A failure, with the same metadata the success line would have carried | `Private API request timed out`, `Webhook is failing persistently` |

**Redaction.** Two rules, enforced by `Tests/SourcePolicyTests/LogRedactionPolicyTests.swift`,
which scans every `logger.<level>(…)` call in the tree:

1. A metadata key that names a person or a place a person is reached (`address`, `handle`,
   `chat`, `participant`, `alias`, `email`, `phone`, `recipient`, `sender`, `url`) wraps
   its value in `Redaction` (`Sources/BBCore/Redaction.swift`): `Redaction.address`
   (`+12025550143` → `+1…0143`, `someone@example.com` → `so…@example.com`),
   `Redaction.chatGUID` (the address field of a direct chat; a group GUID passes through)
   or `Redaction.url` (credential query values blanked). Enough to match against
   Messages.app, not enough to dial.
2. A key that names content (`text`, `message`, `subject`, `body`, `payload`, `password`,
   `token`, `secret`, `displayName`, `arguments`, `data`) is never a log key. There is no
   redacted form of a message body worth writing down.

Not PII, and logged freely: message and attachment GUIDs, `chat…` room names, transaction
ids, event names, route templates, counts, byte sizes, durations. Client IPs are named as
`client`: they are what an operator blocks and unblocks. Two things are never logged even
though no key rule catches them: the resolved request path or query (`/handle/:guid` carries
an address, `?password=` carries the password; the access line logs the route template) and
the server's own public tunnel URL (`TunnelSupervisor` and `ServerAddressAnnouncer` have it
in hand and omit it on purpose).

**Labels.** Every type takes `logger: Logger = Logger(label: "bluebubbles.<subsystem>")` and
the composition root leaves that default alone unless it has a more specific label to give.
Injecting the root `bluebubbles` logger over a subsystem default makes the label useless for
filtering; the exception is a
service whose own lines ARE the root's (`ServerComposition`).

`BBError` and `HTTPError` are **separate hierarchies with one bridge**, and the bridge runs in
`ErrorRenderer` only. A `BBError` reaching an HTTP handler renders as a 500 carrying its `body`,
with its structured fields logged rather than serialized; see
[`api.md`](api.md) § What happens to an error that is not an `HTTPError`. If a domain error
needs a status of its own, conform it to `HTTPError` as well; do not teach the renderer to
guess one from `severity`.

That bridge is the safety net, not the mapping.

**The interfaces layer does not import BBHTTPAPI at all.** It throws `InterfaceError`: a
`BBError` whose cases are in domain terms (`Sources/BBInterfaces/InterfaceError.swift`), and the
projection onto status codes lives in `Sources/BBHandlers/InterfaceError+HTTP.swift`, the one
file that knows the vocabulary has an HTTP spelling. That is what lets the SwiftUI app call an
interface and catch something it can switch on rather than an envelope it has no use for.
Adding a `BadRequest` to `BBInterfaces` or `BBPersistence` puts the transport back below the
boundary; use `InterfaceError` instead.

Errors from Messages get a deliberate mapping a layer earlier still: a conforming interface
holds the helper in a `MessagesDoor` and reaches it only through
`MessagesBackedInterface.withMessages(for:)`, which turns a backend refusal into
`.messagesFailed`, so "Messages refused this" stays distinguishable from "the server broke".
The door's reference to the helper is `private`, so a call that skips the translation does not
compile.

**Wire adaptation has one home: beside the type, in BBInterfaces.** A v1 or v2 body becomes a
typed request through an `init(v1:)` (or a `static func …(v1:)`) next to the request type,
in a `<Type>+V1.swift` file, and refuses in `InterfaceError`; the serializers are already
there. A handler reads the request (`request.values()`, a path parameter), hands it to the
mapper and calls. A per-version adapter layer between the handlers and the interfaces would buy
nothing a client sees, because the mappers have to be reachable from the app and from the
scheduler, which do not go through HTTP. `InterfaceError.invalidRequest` and `BadRequest`
render the same 400 envelope for the same sentence, which `RequestMapperRefusalTests` holds for
every mapper.

---

## The audit log is a third system

Logging says what the code did, alerting says what a person must do, and the audit log says
what HAPPENED: who caused it, to what, with what outcome, in a shape that leaves the machine.
It is neither of the other two. A log line is free text for a developer and is never
forwarded; an alert is a summons and clears when acted on; an audit record is a durable,
structured fact with a documented schema (`docs/AUDIT_LOG.md`), kept for a retention period,
exported as CSV and forwarded as RFC 5424 syslog with the record as its JSON body.

Four parts, in four places:

- **The recorder** (`AuditRecorder`, in `BBAudit`) exists for the life of the server and is
  held by every emitter from construction: the HTTP dispatcher, the authentication stage, the
  settings store, the access controller, the interfaces. Disarmed, `record` drops the event;
  armed, it buffers in the order events were recorded, writes one batch at a time in one
  transaction and hands each batch to the exporters in that order.
  That is what makes "turn the audit log on" a service starting rather than every emitter
  restarting. It also limits a refused client to one stored record per kind, route, subject
  and minute (`AuditRepeatLimiter`), counting the rest into `audit.repeats_suppressed`, because a refusal
  is free to send and a row per refusal is a way to fill the disk.
- **Who did it** rides a task-local (`AuditContext`, in `BBCore`), set at the boundary that
  knows and read where the record is built: the HTTP dispatcher sets the client and a
  per-request id before the handler runs, the registry sets the service around `start` and
  `stop`, `ScopedSettings` sets the service around its own writes, the composition root sets
  `startup` and `shutdown`, and the app wraps every change a person makes in `asOperator`
  (`OperatorAttributionPolicyTests` enforces it). What nothing set is `unattributed`, never
  the person: a wrong name in a forensic record cannot be told from a right one.
- **The emitters that may not import `BBAudit`** (the auth layer, the settings store, the
  HTTP layer, the license runtime) declare a protocol in their own vocabulary
  (`AuthenticationAuditing`, `AccessControlAuditing`, `SettingsWriteObserving`, the
  request-completed callback, `LicenseRefusalAuditing` at the subscription gate,
  `LicenseAuditing` on `LicenseRuntime`) and `Composition/AuditWiring.swift` holds the
  bridges that translate each into an `AuditEvent`. For `BBAuth`, `BBHTTPAPI` and
  `BBHTTPServer` the package-graph check refuses the edge (`audit-reached-through-a-protocol`).
  A handler records nothing: the dispatcher records its request and the interface records
  what changed, so a handler able to write records would be a second author of the same
  history.
- **The service** (`AuditLogService`) is the switch. It arms the recorder with the table and,
  when configured, a `SyslogForwarder`; runs the retention sweep; turns the registry's health
  snapshots into `service.started` / `stopped` / `failed` records for every other service;
  and disarms on stop. It ships in `disabledByDefault`, and the app shows the Audit Log page
  only while it is on.

Two rules a record is held to, because it is the artifact most likely to leave this Mac: no
message content and no address other than a client's (routes are templates, never resolved
paths), and no secret value (`JSONValue.redacted` in its place). `AuditEventKind` declares
every kind, what the page says about it and every metadata key, and the catalog in
`docs/AUDIT_LOG.md` is generated from that declaration by `swift run bb-docs emit`.

## Two ways to run, and they are not interchangeable

`BlueBubblesApp` (SwiftUI, ships in the bundle) and `bluebubbles-server` (CLI, links no AppKit,
ships **inside** `BlueBubbles.app` so it shares the signature and notarization ticket).

`--headless` on the app sets `.accessory`, **not** `.prohibited`, on purpose. `.prohibited` suppresses
the Dock icon *and every other way the app can present itself*, menu bar included, so a
headless server would run with no indication whatsoever that it is running and nothing to
click to stop it. `.accessory` is what "no Dock icon" actually means, and it is the same policy
`hide_dock_icon` reaches (`AppBehaviorPolicy.activationPolicy(dockHidden:)`; the two inputs are
resolved in one place by `shouldHideDockIcon`, because two deciders fight, and a headless run
then regains its Dock icon with no window behind it).

Either way it means "no Dock icon", **not** "no GUI session". `App` goes through
`NSApplicationMain`, which needs a WindowServer connection. So:

- A launch **agent** in a user session: either binary works.
- CI, or any use with no WindowServer at all: **must** use the CLI.

**A launch daemon is not on this list, because it cannot work.** Messages.app requires a GUI
session, so a daemon cannot drive it however the server is packaged, and macOS logs only one
user in automatically, so the same constraint limits a Mac to one unattended account. This is
also why **an unattended Mac should run the APP,
not the CLI**: a daemon is unavailable, a standalone launch agent plist needs the same GUI
session and is labeled in Background Task Management from the signing certificate's
Organization field rather than the bundle (the developer's legal name, for an individual
enrollment), and the agent the bundle registers starts the app's executable, not the CLI. The
supported unattended setup is that agent plus `hide_dock_icon`, which keeps supervision, keeps
the BlueBubbles name in Login Items, and keeps the alert drawer reachable from the status item.

---

## The Private API path

`BBPrivateAPI` talks to a dylib injected into Messages.app over a **Unix-domain socket inside
Messages' own container**, with the peer verified by audit token against Messages' code
signature. There is exactly **one** transport (`SocketTransport`) and one framing (4-byte length
prefix). A loopback TCP alternative cannot identify its peer, so any local process could drive the
Private API; do not add one.

`PrivateAPITransport` is a protocol because it is the seam test doubles substitute at
(`Tests/BBPrivateAPITests/StubHelperTransport.swift`).

Sending has two backends: the Private API when the helper is connected, AppleScript
(`BBAppleScript`) otherwise. Both must work.

**They are not equivalent in capability.** AppleScript can send text, send an attachment and start
a chat; everything interactive (reactions, edit, unsend, typing, mark read, group management,
FaceTime, chat controls) is Private-API-only, and each route that needs it says
`requires: .privateAPI` in the route table. Reading and
event delivery are unaffected either way. See [`imessage.md`](imessage.md#sending-two-backends-and-one-of-them-is-much-smaller).

Full rules: the sandbox, the container socket, one socket per app, peer verification, the
observation ladder, are in [`private-api.md`](private-api.md).
Directory-local: [`Helper/AGENTS.md`](../../Helper/AGENTS.md).

## Where a connection method's program comes from

Four connection methods wrap someone else's binary. `ToolManager` answers one question for
them — `executablePath(for:)` — and the order it answers in is the design:

    a binary the user chose  →  the managed install  →  a copy already on this Mac  →  bundled

**The user's own choice wins** because pointing at a file is an explicit act: someone who has
done it is working around something. It is honored even after that copy drifts out of the
declared range; the scan says so loudly rather than overriding them.

**A copy found on this Mac sits below the managed install**, and that is deliberate. Discovery
exists so a duplicate is never DOWNLOADED, which is served completely by filling the empty
slot; it was never a reason to change what a working server runs. A managed install only
exists because a person pressed Install — nothing here downloads itself — and `brew upgrade`
can replace the other one without anybody touching BlueBubbles. Update, Revert and the
two-version prune all operate on the managed install, so preferring discovery would leave
Revert a button that appears to work and changes nothing.

`ToolPreference.dedicated` removes the first and third from the order entirely, and clears any
chosen path at the WRITE rather than shadowing it, so a forgotten path cannot reappear when
the preference flips back.

**Resolution is synchronous**, because it is reached at service start. Probing a binary is
not. So the scan (`ToolDiscovery`, driven by `ToolManager.scanForExistingCopies`) records its
answer in each tool's `state.json` and resolution reads it back; `ServerComposition` runs one
bounded scan after registering tools and before starting services, and
`ToolUpdateService` rescans on its own schedule. `ToolDiscoveryPolicyTests` fails the build if
`ToolManager` ever names `Subprocess`, which is that split written down mechanically.

What licenses running a binary nobody vetted: a fixed prefix list (never `$PATH`), a directory
no other user can write to, every declared companion beside it, and a version inside the range
the manifest declares. A tool that declares no range is never scanned for.

## A permissions list names a setting by its storage key

The rule itself is `AGENTS.md` rule 9 and "A service reads settings through its scope" above.
There is no trusted tier: a built-in is checked exactly like a plugin.

Two consequences look like problems and are not. **The permissions list names a setting by its
STORAGE KEY** (`db_poll_interval`, not "Backup Check Interval (ms)") because that list answers
what a service can TOUCH, and the key is the identity: unique, present for every setting, and the
same string the reader meets in the config file, in `--set`, in the API and in the logs, so it is
the one they can go and check. A label is part of a setting's `presentation`, so resolving one
there pointed a capability list at a UI decision, and it could not answer for the bookkeeping
keys a service mostly WRITES: one list in two vocabularies, decided by whether a setting happened
to have a screen. `Settings.label(forKey:)` keeps its own job: naming a setting the person has
just edited, in the restart notice. And **a secret is never declarable**: `ManifestValidator`
refuses a manifest naming one, and `checkRead` refuses it before it looks at entitlements. A
service needing a credential checked asks the host to check it.

**Why this matters more than it looks.** For the services compiled into this binary the check
keeps the manifest honest, not contained: in-process code can open `app.db` directly, and
pretending otherwise would be theater. The point is what comes next: the same manifests and the
same validator are the boundary for third-party plugins, enforced out-of-process, and the
permissions list is the only thing a person has when deciding whether to trust one. Built-ins
are the worked examples a plugin author copies. A built-in with a sloppy manifest teaches the
pattern that a malicious plugin will exploit, so they have to be exactly right before anything
third-party loads.
