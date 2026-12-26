# BlueBubblesServerCore

The composition root. The only code that knows the whole graph; everything below it takes what
it needs as a parameter.

The handler and interface layers are separate targets
([`../BBHandlers`](../BBHandlers/AGENTS.md) and [`../BBInterfaces`](../BBInterfaces/AGENTS.md))
so the layering is checked rather than reviewed. Put logic in `BBInterfaces`, controllers in
`BBHandlers`, and wiring here.

Full context: [`../../docs/agents/architecture.md`](../../docs/agents/architecture.md).

## Layout

- `Composition/Services/`: one file per service. A service declares `typealias Host` as the
  capabilities it uses, and only those (`ServiceHostPolicyTests` fails one it never touches),
  and is handed nothing else; `ServiceCapabilities.swift` holds the ones several services
  compose, including `RuntimePublishing`, through which a service publishes a runtime INTO the
  container. What only one service needs is a member of its host value
  (`ProxyServiceHost`, `MCPServiceHost` and the rest), projected from the container by an
  `init(_ context: AppContext)` beside the service and built in its tests from
  `ServiceHostFixture`.
  `ServiceStartupError.swift` holds the error a service throws when it cannot start. **No
  service takes `AppContext`**: there is no protocol that hands one over. **No service takes
  the settings store either**: its settings arrive as `host.scopedSettings(for: Self.manifest)`
  through `ScopedSettingsProviding`, and `ServiceHostPolicyTests` refuses
  `SettingsProviding`, `SettingsStore` and a hand-built `ScopedSettings` in this directory.
  **Nor the secret store**: a service needing Keychain items takes the store that owns them
  (`PushCredentialProviding`), and the same test refuses `SecretStore` here, and `secrets`
  read off the container. A service is an `actor` (`Service` requires it) so its own mutable
  state is a `private var`, not a box.
  **A long-running task is an `OwnedTask` (`BBCore`), never a bare `Task?`.** It cancels on
  replace and on stop, and clears its own handle when the body returns, so a service's
  `isAlive` reads `task.isRunning` and the registry revives a pump that died. A loop on a
  schedule is `runPeriodically(every:after:)`. `OwnedTaskPolicyTests` refuses a stored
  `Task`, and a `stop()` that does not `await` each `OwnedTask` it holds.
- `Composition/Services/Proxy/`: `ProxyService<Method>` plus one file per connection method.
  A method reads its fields, hands them to `BBProxy`, and words the notices; what a provider
  decides lives beside it there (`ZrokReservedShare`, `CloudflareConfigFile`).
- Everything else in `Composition/` is wiring: the context and its four collaborators, the
  composition, the lifecycle and settings propagation. Behavior with a module of its own is
  not here: the listener is `BBHTTPServer`, the metrics sampler `BBMetrics`, TLS provisioning
  and the certificate's Keychain store `BBSystem` (`TLSProvisioning`,
  `CertificateKeychainStore`), and recurrence, event hydration and helper-event translation
  are `BBInterfaces` (`ScheduleInterface.nextOccurrence`, `EventHydrator`,
  `HelperEventTranslator`).
  `AuditWiring.swift` is the audit log's share of the wiring: the bridges
  that turn what the auth layer, the access controller, the settings store, the HTTP
  dispatcher and the MCP endpoint report into `AuditEvent`s, because none of those modules may import `BBAudit`.
  A service that records what it did takes `AuditRecorderProviding` in its `Host`; a handler
  never records (the dispatcher and the interface already do).
- **What a service declares is not here.** The manifests, the tool descriptors, enablement and
  `ServiceSettingsBridge` live in [`../BBBuiltIns`](../BBBuiltIns), a data module the app and
  the tests can link without the wiring. This root READS them. `ScopedSettings` is NOT there:
  it is the enforcement point of the model rather than data, and lives beside the manifest and
  the validator in [`../BBServiceKit`](../BBServiceKit).

## AppContext

- `interfaces()` returns `nil` when there is no message access. `requireInterfaces()` is an
  extension on `InterfaceProviding` that throws `InterfaceError.unavailable`; a handler is
  handed the interfaces instead (`register(_:reading:_:)` in `BBHandlers`).
- Optional subsystems are **absent, not disabled**: `privateAPIClient()` and `updateInstaller`
  are optionals for that reason. Do not construct a disabled stand-in.
- **The SwiftUI app must not touch `AppContext`.** It reaches state through narrow accessors on
  `AppModel`, whose facades in `ServerAccess.swift` are the one place that reads a member of
  the container. `AppContext` is `package`, and so is a member only where another module
  needs it.
- **Every stored member is a `let`, and the compiler holds it.** `AppContext` is a
  `Sendable` final class, so a stored `var` does not compile; `AppContextMemberShapeTests`
  holds the declaration that makes that true (no `actor`, no `@unchecked`). State with rules
  goes on one of the four collaborators it holds, each testable without a container:
  `InterfaceFactory` (builds the interfaces, decides whether Contacts is on and what
  reloading push means), `RuntimePublications` (what services publish), `ServiceControl` (the
  registry and the lifecycle) and `LazyCollaborators` (what is built on first use).
  `AppContextCapabilities.swift` forwards each capability to one of them in one line; a body
  there that decides something belongs on the collaborator instead.
- **The read path can arrive late.** `chatDatabase`, `serializer` and
  `schemaProfile` read a `LateReadPath`, set at composition and written at most once more, when
  the registry's gate finds Full Disk Access granted and calls `openReadPathIfNeeded`. Read them
  per use; a service reads them in `start()`, because the gate runs before each attempt and a
  retry reuses the instance. That is why it is not in `RuntimePublications`: the capability is
  synchronous, and nothing publishes it.
- **Published state is keyed.** What services publish while they run (the Private API
  client and runtime, the push service, the contacts ingestor, the reindex hook, the MCP
  endpoint) and the app's update installer are each a `RuntimeKey` in
  `RuntimePublications.swift`: add a key, and nothing else. `interfaces()` is cached, and the
  cache is cleared by a write to a key it READ while it was built (recorded, not listed), so
  a stale interface cannot follow from a key added later, and a write the bundle never read
  does not rebuild it (`RuntimePublicationsTests`). A service publishes through a
  `PublishedSlot(key, in: host)`, which pairs the publish with its withdrawal so `stop()`
  takes back exactly what it handed over; every publisher uses one.
- **A call before wiring says so.** `ServiceControl` forwards to the registry and the
  lifecycle, which are wired after the container is built. A call before
  `finishWiring(registry:)` is logged at error level and recorded in `callsBeforeWiring`,
  which `AppContextWiringTests` reads. An optional chain in its place answers a restart a
  client asked for and never performs it, with nothing in the log.
- **Built on first use means `LazyCollaborators`.** The call log, the sticker store and the
  FaceTime and restart coordinators are built there, once, through `OnDemand`. A new
  on-demand subsystem goes there, not behind a stored optional and a `loaded` flag.
- **The initializer takes the composition's four groups**: `Storage`, `ReadPath`,
  `SharedServices`, `Transport`, plus the route surface, the tool manager and `openReadPath`,
  the closure that opens the read path once Full Disk Access is granted. A new long-lived
  collaborator is added to the group that builds it, not as another parameter;
  `AppContextFixture` and `ReplayServer` build the same groups by hand.
- **It holds references; it does not act.** Whole-server verbs (restart, process replacement,
  announcing a new address) live in `ServerLifecycle`. A container that can `execv` is not a container. Device and webhook
  administration live on `DeviceDirectory` and `WebhookDirectory`, FaceTime hand-offs on
  `FaceTimeCoordinator`, app restarts on `ApplicationRestartCoordinator`, client activity on
  `ClientActivityTracker`, `new-server` on `ServerAddressPublisher` and `ServerAddressAnnouncer`,
  FindMy's gates and cache on
  `FindMyRuntime`, for the same reason: holding a repository is a container's job, deciding
  what to do when a delete fails is not. State with rules belongs on a collaborator that can be
  tested without the container; a stored `var` on `AppContext` does not compile.
- **Long-running work belongs to an owner.** A `Task` spawned from a handler that nothing
  holds cannot be canceled when the service behind it stops. Coordinators own their tasks and
  expose `stop()`; `LazyCollaborators.stopCoordinators()` stops the ones that were built, and
  builds none. `RunningServer.stop` calls it after the services, and `PrivateAPIGatedService`
  asks for it on stop through `HelperCoordinatorStopping`, because the helper they poll is
  going away.
- **It does not look up concrete services.** The push service hands over its `PushService` on
  start; the container does not reach for `PushDeliveryService`. That direction was a module
  cycle waiting to surface.
- **A service whose health moves on its own reports it.** The registry publishes a health
  snapshot on every transition IT performs (start, stop, restart) and the app follows that
  stream. A tunnel dropping or a helper connecting is a transition the registry did not
  perform, so the service takes `HealthChangeReporting` in its `Host` and calls
  `serviceHealthDidChange(Self.id)` when it happens (`ProxyService` on every supervisor state
  change, `PrivateAPIGatedService` on helper registration and disconnection). Without the call the
  registry's `health()` is right and every row in the app is stale until something else
  moves. Nothing polls to cover for a missing report; add the report.

**A grant reaches the services through `PermissionGrantRouting`.** `PermissionsMonitorService`
reports what became granted and knows nothing about who cares; the registry decides from the
manifests. Its reasoning is "How a grant reaches a service" in
[`../../docs/agents/architecture.md`](../../docs/agents/architecture.md). When Contacts gets
asked for is `UnansweredContacts` in `Composition/PermissionNotice.swift`, and never the service.

`AppContextCapabilities.swift` is the whole of what connects the container to the capability
protocols: those in `BBInterfaces`, those in `BBHandlers/HandlerCapabilities.swift`, and the
service-only ones in `Composition/Services/ServiceCapabilities.swift`. Each conformance is
empty (a stored `let` answers it) or one line forwarding to a collaborator, so a conformance
that stops compiling means a capability gained a requirement nothing answers.

## Composition

`ServerComposition` guarantees three things: keep them true:

1. The server starts even when things are wrong (no FDA, no Firebase, no helper). A server that
   refuses to boot cannot tell anyone why.
2. Unconfigured optional subsystems are never constructed and their routes are never registered.
3. Start order is derived from declared `dependencies`; stop order is its exact reverse. Never
   add a hand-maintained ordering list. Where the graph leaves two services unordered, a
   service's `startPriority` decides and then its identifier: services start one at a time,
   and the Private API declares `.late` because its start relaunches Messages and can take
   up to three minutes, which nothing independent of it should wait behind.
   `StartOrderTests` pins that nothing does. The socket declares
   `.early`, so it starts straight after the HTTP API whose listener accepts its sessions; a
   session opened in between got no heartbeat and died at 45 s. `StartOrderTests` pins that too.

It is one type split by concern. `ServerComposition.swift` holds `assemble`, which calls each
step in order, and each `ServerComposition+*.swift` beside it holds one step. Add a step to the
file for its concern and call it from `assemble`. A test pinning a wiring line reads the whole
family through `SourceScanner.family`, so a line moved between the files still counts.

A service's registry key IS its manifest identifier: `Service.id` returns `manifest.id` and
the registry keys on `ServiceIdentifier`. There is no second identifier type and no second
list of constants: name a service as `BuiltInManifests.ID.http`.

## Connection methods are generic, not subclassed

A connection method is a `ProxyMethod` (a manifest and a `makeProvider`) driven by
`ProxyService<Method>`. There is no base class to inherit and nothing to override, so "forgot
to supply a manifest" is a compile error. An abstract `class var` that traps instead takes the
app down at launch when `Self.manifest` binds to the base.

Register a new one as `registry.register(ProxyService<MyMethod>.self) { $0 }`. A method's
`makeProvider` is narrowed a level further, to `ProxyHost`.

**`makeProvider` returns a `ProxyStart`, and a method that cannot start says WHOSE fault it
is.** Only `.ready(provider)` is built by the method; the two refusals come from `ProxyHost`,
so a method cannot decline in silence:

- `host.needsAttention(title:body:key:)`: only a person can fix it, a token or a file.
  Alerted at once, reported `.waiting(on: .person)`, **never retried**: the edit that fixes
  it restarts the service.
- `host.toolMissing()` / `host.companionMissing(_:title:body:key:)`: the method's program,
  or one shipped beside it, is not there. Like the above, except that installing a program
  writes no setting, so `ProxyService` follows the tool manager and its supervisor starts the
  method the moment the missing program appears, by any route (the app, the API, a scan, a binary the
  person points at). Use these, not `needsAttention`, for a missing program, or the notice
  promising "it starts on its own" is untrue. The same follow runs while the method is up:
  a program REPLACED (an update, a revert, a copy the person chose, a newer one a scan found)
  restarts the method on it, which is what the tool page promises before an update. A
  program that goes away does not: the daemon keeps the copy it is running.
- `host.providerUnavailable(_:detail:)`: the provider's own end failed. Logged, reported
  `.failed`, and **retried for as long as the method is selected** (`ProxyRetryPace`: fast,
  then every five minutes), with one "has stopped" notice when the fast retries are spent. A
  `connect()` that throws is treated the same way, except `ProxyError.notConfigured`, and so
  is a tunnel that drops after it connected.

**One `TunnelSupervisor` per method retries it, and nothing else does.** `TunnelMachine` (in
`BBProxy`) is the whole decision: each way a method can be down, a returning network, a program
arriving or replaced, a session restart and a stop are events, and one pure function says
what each does in each state. `ProxyService` is the adapter: it builds providers
(`Method.makeProvider`), turns the tool manager's and the network observer's reports into
events, and turns the supervisor's reports into notices. So:

- **A provider reports a drop and does not reconnect itself.** A reconnect loop inside a
  provider is a second retry layer, and two layers that do not know about each other tear each
  other down.
- **`ProxyService.restartPolicy` is `.never`**, because `start` never throws. A registry budget
  beside the supervisor would be a retry layer that ends.
- **A returning network is the supervisor's, not `NetworkRecoveryService`'s.** A connection
  method answers `ServiceRecovery.none`; its `health` says "not connected" while it
  reconnects, which is display, never a restart trigger.
- **Nothing here starts or stops a provider.** A replaced or arriving program is an event to
  the supervisor, which acts on it in its own order; the "has stopped" notice is raised from
  its one `TunnelReports.stillDown` report.

**A provider whose address is this Mac's own implements `networkChanged()`.** `ProxyService`
forwards every settled network change or return to the running provider; `LANProxy`
re-resolves and publishes an address that moved, so a new lease does not leave clients on an
IP the Mac no longer has. Every other provider keeps the no-op default: a tunnel's address
belongs to its provider, and reconnecting one on a route change manufactures an outage.

When in doubt, it is the provider's: retrying costs a request every few minutes, not
retrying costs the server's address. zrok's split is `ZrokError.isProviderSide`.
`needsAttention` sets the source, the action and the dedupe key. **Every key a connection
method raises comes from `ProxyAttentionAlerts.Key`**, under the one prefix
`everyAlertPrefix(for:)`, because publishing an address and stopping withdraw by that prefix:
a key written by hand at a raise site is a notice nothing withdraws. **The body never
quotes a credential**: an alert is shown, logged and carried in a diagnostic report, three
more places than a token belongs.

## A service that watches a key another service publishes

- **A service that watches a key another service PUBLISHES must decide per key whether to
  restart.** A write through `ScopedSettings` names its service as the writer
  (`SettingsChange.writers`), and the registry routes a change to every watcher except its
  writer, so a service storing a value for itself (zrok's reserved token) is not restarted by
  it. That only breaks a one-hop loop. `HTTPService` reads `server_address`, the connection
  methods publish it and every connection method depends on the HTTP service, and an unconditional
  `.restart` respawned cloudflared twenty times a second forever. `HTTPService.liveKeys` is the
  pattern, and `PublishedAddressLoopTests` pins that the writer tag does not cover it.
  **Runtime state is published, not routed**: `new-server` is announced by
  `ServerAddressPublisher` (`ProxyServiceHost.serverAddressPublisher`) when the stored address
  moves, and settings propagation does not announce it (`PushWiringTests`).

→ the `add-a-service` skill, which has the measured loop.

## Where do I add…?

| To add | Go to |
|---|---|
| A migration step (adopting an Electron install) | `Sources/BlueBubblesServerCore/Migration/MigrationState.swift`: a case on `MigrationStep`, its `isBlocking` and `prerequisite`, then the work in `MigrationRunner`. **`isBlocking` is the decision that matters**: a blocking step stops the server until the user acts, so only claim it for something whose absence means coming up on defaults with no password. This is NOT onboarding: nothing here runs without a click, and the state is per step in `app.db` so the CLI and the app agree |

## Tests that will catch you

Composition and wiring suites are in `Tests/CompositionTests/`, which does not link the app, so
a suite naming an app type lives in `Tests/BlueBubblesAppTests/`.
`python3 Tools/package-graph/affected-tests.py --run` runs what a change can reach.
