# The app: how the window, the models and the views are built

The argued half of [`Sources/BlueBubblesApp/AGENTS.md`](../../Sources/BlueBubblesApp/AGENTS.md):
each rule that guide states, with the measurement, the failure or the history that made it a
rule. The guide is what an agent reads before editing a view; this is what it reads when it
wants to know why, or is about to argue with a rule. The headings are the guide's, in the same
order, so a link from there lands on the matching section here.

The guide is the rule; this is its reasoning. Where the two disagree on what to do, the guide
wins and this file is stale: fix it. A rule stated only here is not one until it is in the guide.
Change a rule in the guide, then the reasoning here if it changed; never write the rule's
details (the type names, the test that holds it, the list of what it covers) in both.

## Reach the server through a facade, never `AppContext`

`AppContext` is private to the composition root and stays that way. A view reads state off
`AppModel`, and the model reaches server capabilities through grouped facades in
`ServerAccess.swift` (`model.security`, `model.messaging`, `model.delivery`,
`model.subscription`, `model.monitoring`, `model.connection`) each a struct built fresh per access over one
private optional reference, and built only by `AppModel.swift`, the one file that can read
the context. No door returns the context itself, even typed as a capability protocol: `as?
AppContext` would recover the whole container from it, so a protocol-typed door returns a
private forwarder (`PushSetup`). Only `settings` and `serverAdmin`
sit flat on the model. A new capability goes in a group; a third flat member on `AppModel`
is the wrong answer. `FrontEndPlumbingPolicyTests` refuses a door whose body is the bare
context, and `AppContext` or a server's `.context` named outside the model and the facades.

**Settings have one door, `model.settings` (`Models/SettingsModel.swift`), and it is not an
optional.** A view reads, writes, follows and keeps an unsaved edit through it and through
nothing else. With no server every call THROWS `ServerNotRunning`, whose sentence
`DiagnosticText` renders, because an optional store makes a write with no server do nothing
and say nothing: the switch flips back and the page gives no reason. Its writes
run as the operator inside the model, so a view does not wrap them in `asOperator`;
`OperatorAttributionPolicyTests` accepts a call through `model.settings` because it checks
every writer there opens one. It is attached BEFORE the start delay, so the settings screen
opens during one. `ViewPlumbingPolicyTests` refuses `SettingsStore`, `settingsStore` and
`.changes()` under `Views/`.

**A change the app makes to the server runs inside `asOperator`** (`OperatorAttribution.swift`):
a settings write, an access-control change, a webhook or scheduled message, an import, a
license exchange. The audit log names whoever the work in flight says is acting and names
nobody else, so a write outside it is recorded as `unattributed`. Two lanes run their
bodies that way: `ScreenModel.perform`, for a page whose content is a read and which reads
again after the action, and `ActionRunner.perform`, for a one-off action whose only report is
a sentence (install a Shortcut, clear FaceTime links, import a certificate, save a webhook).
`ActionRunner` is "busy flag plus outcome" once, because a hand-written copy has to remember
the attribution, which is the half nobody sees go missing. So does every write a facade or a
child model offers (`SubscriptionAccess.refresh()`, `MessagingAccess.schedule(_:)`, every
change on `AccessControlModel` and the webhook writes on `WebhooksModel`): attribution that
lives in the method cannot be forgotten at a call site. The app's own bookkeeping (the running version, adopting old
`UserDefaults` state) is `.system(component: "app")`. `OperatorAttributionPolicyTests` fails
the build on a write that is neither, and on a door whose writer stops opening one; it stays
as the backstop for the writes that still go through a returned service.

State with its own lifetime lives on a child model in `Models/`, each `ServerAttachable`;
the set is what `AppModel` attaches, not a list here.

**A page that sequences server calls has a page model in `Models/`** as well: an
`@Observable` class the view holds as `@State`, built over the doors it needs and nothing
else, so a test can drive the sequence. `ServiceFormModel` is the shape: load, commit, the
validation that refuses before the write, Done. The set is `PageModels`' members. The view
draws; the model sequences. The rule was followed on some pages and not others for as long as nothing
held it: the Message Search section made five reads in a `private func` and kept an
`isRebuilding` beside its status, and the two conversation sheets each read the same five
hundred chats through an identical `private static func` and drew the read three ways
between them, one without contact names and without telling "no conversations" from "no
match". `PageModelPolicyTests` now refuses both shapes on a view: a `private func … async`
awaiting `model.` twice, and an `@State` `is…ing` set around an `await`. Its allowlist names a
dispatch over `AlertAction` and a write spelled two ways by branch, each with its reason. One
shape for what an action did, too: `FirebaseSetupModel` kept an `Outcome` of its own beside
`ActionOutcome`, with its own tone and symbol, and the Contacts and Audit Log pages a
`String?`; the banner's is now a `StampedOutcome` (an `ActionOutcome` with an identity and a
time, so a repeated answer still reads as new) and the pages' a `.done`.
The service form is the case that made the rule: its validation guard was unit-tested and
unconnected for as long as `save` sat on a view no test can reach, and an invalid value was
written, the tunnel restarted on its own field, and the person got a red footnote under a
value already saved. A program panel's buttons run on tasks `ToolsModel` owns
(`ToolsModel.start`), one action per program at a time, busy from the press: a button's own
`Task {}` belonged to nobody, so nothing waited for an install when the server stopped.
**Attach and teardown are one list** (`ServerAttachments.swift`): `start` attaches a child
with `attachments.attach(child) { $0.attach(…) }`, which records the child's `detach` in the
same call, and `attachments.detachAll()` undoes every entry in reverse on every way out: a
stop, a failed start, and the next start after one that stopped at the migration wizard. The
composition's own stop and the Dock-settings follow are entries on it too. A second,
hand-written list in `tearDown` is how a child goes undetached on one way out (from
`.migrationRequired`, onboarding, Home and the archive were). `FrontEndPlumbingPolicyTests` refuses a child attached or
detached by hand. `HomeModel` also holds what Home has read, cleared by its `detach`, so
the page shows what the last visit read rather than reading it again (see Home, below); it is
attached twice, to storage before the migration gate and to its reads once the server is up.
`FirebaseSetupModel` is attached to the push capability once, not handed it by every button,
and its `detach` stops the run in flight and clears what it showed: a run that outlived its
server kept that server's context alive.
`SparkleUpdater` is the one that outlives the server: detaching stops it following settings and disarms a scheduled relaunch (which would start the server again), not offering updates; a downloaded update still installs on quit, and `attach` re-arms the relaunch (`UpdaterPolicy.armsScheduledInstall`),
and `UpdaterPolicy` (off the object, so it can be tested) decides from the bundle's
`SUPublicEDKey` whether it starts at all. A dev bundle has no key and gets the plain feed
check `UpdatesModel` does instead. Both report through the alert center, never through a
window of their own: a found release is an alert (with `.installUpdate` on a build that can
install, the download link on one that cannot), a remote install is a durable one so the
relaunch explains itself, and Home draws `updater.availableVersion`. `SparkleUpdater` is
also the app's `UNUserNotificationCenter` delegate, because it is the only thing that posts
a local notification; a second poster has to share that. `AppModel` is the root that owns phase,
navigation and lifetime, and nothing else that could live elsewhere.

**The start runs in a test.** `AppModel` takes a `ServerFactory` (the instance lock, storage,
the migration status and the build), the `LaunchOptions`, and `HostEffects` (the Dock, FindMy,
the screen lock, ending the process), each defaulting to the live one. Called directly the
start takes the Mac-wide lock, opens the real `app.db` and can `exit`; `AppModelStartTests`
hands it `StubServer`, real composition types over in-memory storage with no services, and
pins the attach order, every failure path (the agent meeting a running copy exits 0, a
person's copy fails and says why, storage, the build, services that refuse, the migration gate
with and without a window) and the stop. A child model a test has to drive without a server
takes a protocol: `ServiceStateModel` follows a `ServiceHealthSource` and a
`PrivateAPIRuntimeProviding`. The views keep the concrete facades, for the reason
`ServerAccess.swift` gives.

**Navigation is a `Route` and one door, `navigate(to:)`.** A destination is usually two slots:
a settings tab is the tab and the Settings page, a service's page is Integrations and the
service pushed on it (the chosen connection method and the MCP Server have sidebar rows of
their own, and `SidebarDestinations.page` sends a link there), and a call site setting them by hand has to remember both.
`selection` and `settingsTab` are `private(set)`; `detailPath` stays settable
because a `NavigationStack` binds to it. `AlertActionRouting.route(for:)`
answers a `Route`. The Firebase page's path is the page's own `@State`: nothing links to its
sub-page, so there is no destination for a route to name.

## Views take what they read

**A view is handed what it reads, not `AppModel`.** `ServerStoppedNotice` needs the phase and
the Start button; `ListPage` needs those and whether an integration is on. A component that
takes the whole root as a service locator says nothing about what it uses, cannot be built in a test or a preview without a live
server, and depends on every change to the model. So a component takes a child model, a
value, or a door from `Support/ViewDoors.swift` (`ServerControl`, `FeatureControl`,
`ShareableAddress`), a section takes the child models it reads, and a page (Home,
Integrations, Settings, setup's steps) remains the composition point that holds the model.

**Live state handed down is read through a closure, in the child's body.** `ServerControl`
carries `phase` as a closure rather than a value: a value is as fresh as the parent's last
pass, and a parent need not re-render when the phase moves (a sheet's content closure is the
case that would bite). The background-activity strip takes its list the same way, because a
value read in `RootView` would redraw the whole window on every tick of a download.

**Page models are built by `PageModels` and held `@BuiltOnce`.** `State(initialValue:)`
evaluates its argument on every re-initialization of the view, which is every pass of the
parent's body, and keeps only the first: a `FieldEditor` and its `OwnedTask` per settings row
per redraw, an `OnboardingSession` with nine closures per redraw of the sheet. `@BuiltOnce`
takes an autoclosure and builds on the first read. The wiring itself (which facade answers
which door) is `PageModels`, asserted against `StubServer` in `PageModelsTests`.

**One way in.** The model was in the environment as well as passed explicitly, for one
reader (the connection-method row inside a generated settings row); it is passed
explicitly, through `SettingCustomControl`, and nothing reads it from the environment.
`@Bindable` is kept only where `$model.` forms a binding.

## The server starts from the delegate, because a window is not guaranteed

`AppDelegate.applicationDidFinishLaunching` owns startup, and `AppModel.beginStart` owns the
attempt once it is running. `start` is private: every Start button, the migration wizard and
`restart` go through `beginStart` too, so none can begin a second attempt beside one in
flight. Neither belongs to the main window's `.task`, because both assumptions that would
rest on are false.

**A `Window` scene does not always open.** AppKit pairs `-key value` arguments into
`NSArgumentDomain` and treats whatever is left over as a file to open, and a launch that is
opening a file opens no window of its own. `--headless --set k=v` leaves a leftover every
time: `--headless` takes no value, so AppKit pairs it with `--set`, and `k=v` is the
remainder. Measured — `--headless` alone starts normally, `--headless --set
socket_port=15879` never runs the window's `.task` at all, and so does a bare `BlueBubbles
hello`. With startup in that task the server never came up and said NOTHING about it, because
`start`'s only report of a failure is `phase` and headless has no window to show a phase in.
`LaunchStartupOwnershipTests` refuses a scene that starts the server.

**And a `.task` belongs to its view.** Headless closes the main window deliberately, and any
user can close it during a start that legitimately takes minutes on a large `chat.db`. So
`beginStart` holds the attempt on the model, which outlives every window, rather than awaiting
it somewhere that gets torn down. The window's `.task` now does the one thing that genuinely
needs a window: dismissing it.

`applicationDidFinishLaunching` DOES reach an `@NSApplicationDelegateAdaptor` object, verified
by probe on macOS 26 along with `applicationWillFinishLaunching`; an older comment in
`BlueBubblesApp.swift` claimed it did not.

**A quit asks `model.shutdownTarget`.** The model's `server` is private, and nil until every
service is up, so a quit deciding from it during a start leaves every tunnel and daemon that
start has spawned running. The services start through `ShutdownTarget`, which holds the
composition from the moment they begin and lets the quit's detached task wait for the start to
settle, off the main actor and inside the quit's one deadline, before it stops them in order.
`ShutdownTargetTests` pins both halves.

## There are two page shapes, and the difference is whether the content scrolls itself

Nearly every page is a `SettingsPage`: a scroll view over a stack of cards, centered and capped
at `maximumPageWidth`. A page built around a `Table` cannot be, because a table in a scroll
view has no intrinsic height — it collapses or grows unbounded, and gives up the row recycling
that makes a long list cheap. Those use `TablePage`, which is the same `PageFrame` without the
scroll view, filling the height it is given.

**Every page is one width.** The column is centered, so its width decides where a page's
leading edge is: with a narrower cap for settings and a wider one for tables and Home, the
cards sat at two x positions and the content stepped sideways each time the selection moved
between them. `maximumPageWidth` is the compromise between a settings row, whose label and
control drift apart as the column widens, and a table, whose four columns wrap the addresses
they exist to show as it narrows. Neither shape takes a width of its own.

**A page says what it is in one line, and the rest is behind a button** (`PageIntro`). A
card of paragraphs at the top of a page is read once by the person it was written for and
scrolled past on every later visit by everyone. The line sits on the window, the paragraphs
in a popover on its info button. Over a `TablePage` the line must not be
`fixedSize(vertical:)`: the page's minimum height then includes the line's height at no
width at all, and the page outgrows its window.

**`TablePage` paints the window background and that is not decoration.** A scroll view paints
it everywhere else, so the one page without a scroll view was the one page with nothing behind
it: a transparent hole in the detail column. The card's fill is laid over the desktop instead
of over the window, and the SIDEBAR, whose material samples the same backdrop, is tinted by it,
and only while the window sits at the top of the screen. Nothing in the app is that color.

**Glass is for what floats over content, and content sits on `contentSurface`.** Glass
refracts what moves behind it. The system's toolbar and sidebar have that, and so does a
prominent button on the sidebar or the bare window. A card of settings rows does not:
nothing moves behind it, so glass there draws as a flat gray box, and it still samples the
desktop behind the window, which tints a card with the wallpaper and costs the text on it
contrast. So every card is a `ContentCard` and every section, tile, field and results box
takes `contentSurface` (`ContentSurface.swift`): a system fill laid over the window
background, which samples nothing, nests one step stronger per level, and is the same drawing
on macOS 14 as on macOS 26. Increase Contrast adds a hairline around it. The app draws no
glass surface of its own: the one thing that asks for glass is `prominentGlassButton`
(`GlassSurface.swift`). A bar pinned over a scrolling page is the shape to avoid, because it
covers the rows under it and the page has to pad for it; a page's sections are navigation
and go in the sidebar, and its actions go in the window toolbar.

## The Contacts page reads a page at a time, and the database does the work

Search, sort, filtering and counting are all SQL (`ContactIndex.search`). The page holds one
page of contacts and nothing else. Reading the whole address book and filtering in memory is
where the memory goes, and a page larger than `ContactReader.list` clamps to is silently
truncated, with a row naming a cap that is not the cap.

The search waits for typing to pause (`SearchDraft`, drawn by `PausedSearchField`): each
search is a query of the index, and the Audit Log's measurements of a query per keystroke
are in `SearchDraft`'s header. The card around the table is `PagedTableCard`, which the
Audit Log uses too.

Three consequences worth keeping. Sorting belongs to the query, because a page is a window onto
an ordering and re-sorting the window shows the wrong rows. The total comes from the SAME read
as the rows, or a page reports a total an ingest has already changed — which is exactly what
unlinking an account mid-visit does. And `PageCursor.clamp` pulls the offset back when the
set shrinks under it, because an offset past the end answers with no rows, and an empty table
reads as a failed read rather than as a page that is no longer there. The cursor is a value
`ContactsQuery` holds (the Audit Log's query holds another), the page calls the clamp on every
change of total, and `Pager` only draws it: the clamp must run when the set has shrunk to one
page, which is exactly when the pager is not on screen.

The page is the ONLY caller that passes `including: .all`: a switch you cannot see is a
switch you cannot undo. Everything else gets the serving behavior by default.

## ntfy is an integration, and "event sink" is not the same as "notification"

ntfy is `BuiltInManifests.ntfy` + `NtfyDeliveryService`, configured by manifest fields in its
own namespace like every other integration. As four core settings registered by
`WebhookDeliveryService` (`ntfy_topic`, `ntfy_server`, `ntfy_events`, `ntfy_token`), which is
what an Electron install and early builds of this server stored, its configuration would live in
the WEBHOOK manifest's entitlements, turning webhooks off would stop ntfy, and nothing on the
Integrations page would say this server can do it at all. The four core keys are `isInternal` and are read by
two things: `NtfySettingsAdoption.run`, once, which moves them into the new namespace and
clears them, and the in-use check that has to see a topic before it has moved. That adoption
is CODE in the composition root rather than the service's, because the old keys are core
settings and the old token is a core secret, which no manifest may declare and no service's
scope can reach — the boundary working, not a gap. The old declarations stay: a declaration removed is a value stranded in the
database while the service reports itself unconfigured.

**ntfy ships switched OFF** (`BuiltInManifests.disabledByDefault`), because being compiled in
is not a reason to be running: it publishes to a third-party service most installs do not use.
That is SEEDED into `disabled_services` once, not folded into `ServiceEnablement.isEnabled` —
the stored list means "what the user switched off", so a default applied on every read could
never be switched back on. The seed skips a service the install is evidently already using, and
for ntfy that means a topic in either place one can live, so an upgrade never silently stops a
working setup.

`FieldKind.eventSubscription` was added for its events field, while `ServiceManifest` is marked
FROZEN, under that file's own clause allowing a field a BUILT-IN needs today. A `multiSelect`
over the known event names cannot express `*`, which means "and whatever a later version adds",
and that distinction is the whole difference between the wildcard and ticking every box.

**The Notifications settings tab is `NotificationDeliverySection`**, and what it lists is not a
category query. It was `manifests(in: .eventSink)`, which put WEBHOOKS on a page about
notifications: being an event sink is a capability (`receiveEvents`) that any integration can
hold, and what webhooks delivers is a JSON body to a machine. `NotificationDeliveryRouting`
names the routes that put a notification in front of a person — push and ntfy — because a
manifest field for it would serve only those two built-ins. If a plugin loader is built, that
becomes a manifest flag and the list goes away. Routing is a decision because push has a real page
(guided setup, minutes long) and ntfy's configuration is its manifest, so one navigates and the
other opens the same sheet Configure ngrok opens.

## The devices page is Firebase's, and it shows push registrations

There are two device lists and they share nothing. `BBAppStore`'s `device` table is one row
per FCM registration token, written by a client calling `POST /api/v1/device`. `BBAuth`'s
`EnrolledDevice` registry is token-auth enrollment, a different type in a different store.

The sidebar's Devices page read the SECOND one, and under `auth_mode = password` — the
default, and per the setting's own note the only mode existing clients support —
`TokenAuthService` is constructed with no registry at all, so `devices()` returned an empty
array on every default install. The page then drew "No devices. Devices appear here once a
client registers" at a server with a phone registered and delivering notifications. Its own
header described the FCM table (`last seen`, `supported codecs`) while its read named the
other one; nothing caught it, because an empty list is what a correct page looks like before
anybody pairs.

It is `FirebaseDevicesView` now, a sub-page of Firebase (`FirebaseDetail`), reached from the
Manage card — which the page draws only once there is a service account, and that IS the
gate. An FCM token is issued BY a project and every row is dropped when the project changes,
so the list is meaningless until Firebase is set up, and a page that can only ever be empty
does not belong in the sidebar beside pages that work on a default install.

The list is FOLLOWED, not re-read on a timer (`TableVersionsModel`): a client re-registers on
every launch and after every token rotation, and the sender prunes a row the moment FCM
rejects its token — a device disappearing is how somebody learns their phone stopped being
reachable, and none of those writes is an event on the bus.
`Tests/BBInterfacesTests/PushDeviceStreamTests` pins that a registration and a removal each
reach a follower.

The enrollment list now has no screen at all. That is a real gap, not a tidy-up: it is
waiting on whatever turns token auth on, and `TokenAuthService.devices()` says so.

## Who opened the app decides what the app does to its own window

`start_minimized` and `start_delay` are both answers to "nobody is looking", and macOS gives
a GUI app no way to tell a login from a double-click: the environment, the arguments and the
activation are identical. So the one thing that knows says so. The launch agent's plist passes
`LaunchAgentContract.automaticLaunchArgument` among its program arguments,
`LaunchOptions.wasLaunchedAutomatically` reads it back, and `AppBehaviorPolicy` decides
(`startDelay(_:isUnattended:)`,
`shouldStartMinimized(configured:isUnattended:isHeadless:isAwaitingSetup:)`).
A launch without the argument is a person, which is the safe direction: both settings hide
the window, and being wrong towards "somebody is watching" costs a window that stays open. A
person's copy handed over to the agent carries the argument and is still a person's: it left
`LaunchAgentContract.personHandoverURL` behind, which the agent's copy consumes at startup.

`isAwaitingSetup` is the other half and is not optional: onboarding and the migration wizard
are SHEETS on the main window, so minimizing puts a modal dialog somewhere nobody can see
it.

**The window minimizes as soon as that can be answered, and comes back if it was wrong.**
`AppModel.decideStartMinimized` runs directly after the migration gate: the setting and the
onboarding mark are read by then and the gate has passed, and the composition has not been
built. The startup delay and the services all happen behind it. Locking the screen and opening
FindMy stay in `applyStartupBehavior`, after `.running`, because neither can be undone.

Minimizing early is safe because it is reversible. `AppBehaviorPolicy.mainWindowNeedsPerson`
is true for a failed start, the migration gate and either setup sheet, and
`startMinimizedStep` then restores the window. `AppModel.reconcileMainWindow` runs from the
phase's `didSet` and from `onPresentationChanged` on both sheet models, never from a view, since
a view in a minimized window is the wrong place to learn the window has to come back.
`StartMinimizedWindow` holds what the path has done: un-minimizing or closing the window ends
its claim, so a window the person minimized afterwards stays minimized, and only windows
`AppBehavior.minimizeMainWindow` recorded can be restored. The decision can come before AppKit
has shown the window, so it waits: the window's `.task` and each phase change try again, and
`settle`, in `applyStartupBehavior`, makes the last attempt and drops it after that.

A report of a long start with setup waiting behind a minimized window is why `StartupStage`
exists. `.starting` is one phase and, on an old Mac
with a large `chat.db`, minutes of work; `AppModel.start` names each step and
`AppModel.noteStartupProgress` names the service the registry has in flight
(`ServiceStateModel.startingService`), which is why `ServiceStateModel` is attached BEFORE
`built.start()`. It is a
separate property rather than a payload on `ServerPhase` because Home and `RootView` both
key a `.task` on the phase.

## Live state is followed, never polled

Everything the app shows about a running server is followed from the server's streams for the
life of the server, and every follow is a child model's: `model.serviceState`
(`ServiceStateModel`: each service's health from the registry, the Private API runtime's state,
the client address from the settings store), `model.tools` (`ToolsModel`: every managed
program's status, and the buttons that act on them), `model.accessControl`
(`AccessControlModel`), `model.tableVersions` (`TableVersionsModel`: counters for the device
and audit tables, which their pages read themselves), and the three below. Each follows on
its own `OwnedTask`, subscribing BEFORE its seed read so no transition falls between them,
holds its followed values `private(set)` so only the follow writes them, and clears them in
`detach`. They were plain `var`s on `AppModel`, written from four observation files beside a
table of follows with a reset per entry; the model then could not say who wrote its state,
and the table was a second teardown list beside the attachment list. **A stop waits for what
it stops.** A follow canceled while suspended in its seed or apply resumes and writes, so a
child model's `detach` `await`s its `OwnedTask`'s `stop()` before it clears;
`OwnedTaskPolicyTests` refuses a `detach` that only cancels. A table a page reads itself is
counted, not mirrored: `TableChangeCounter` moves a version, and the page's own
`ScreenModel` reads the rows, so a read that fails lands where the page can say so.

**A replaced Private API runtime is announced, not detected.** The runtime is published into
the container when the Private API service starts and withdrawn when it stops, so a restart
replaces it. The container announces each change
(`PrivateAPIRuntimeProviding.privateAPIRuntimeChanges()`), and `ServiceStateModel` follows the
announcement and re-points its state follow, waiting for the old one to return first. It used
to re-read the container and compare identity on every health snapshot, because nothing told
it; the health stream was standing in for a stream that did not exist.

Three more groups of followed state are child models for the same reason, each one concern
with a lifetime of its own: `model.webhooks` (`WebhooksModel`: `deliveries` and
`registrationsVersion`), `model.metrics` (`MetricsModel`: `snapshot`, `ring` and
`newMessageMinute`) and `model.logs` (`LogsModel`: the tail). Each follows on its own
`OwnedTask`, as `AlertsModel` does, is attached through the attachment list once the services
are up, and clears what it held in `detach`; the webhook registrations share the counting loop
with the device, audit and contact counters, `TableChangeCounter.count(named:of:atMostEvery:bump:)`.
Their followed values are `private(set)`: only the follow writes them.

A view never polls and never subscribes on its own. There are no `.task`/`.onDisappear` pairs
with reference counters (a row that scrolled off screen could unsubscribe the row still on it)
and no timers: the log page reads `logs.lines`, which `LogsModel` follows from
`FileSink.follow(tail:)` while the page is showing (`AppModel.selection` tells it). Those
arrive as `LogLine`,
carrying the level the handler logged them at. A viewer never decides what a line is by
looking at its text: that is work per line forever on a sink every actor writes to, and it
breaks silently the day the format moves. The one parse left is the historical tail read back
from the file, where the text is the only record.

The model publishes the tail to the page at most once per `LogsModel.publishInterval`, and no
line later than that: a throttle, leading and trailing, on a `DrainLane` whose clock
`LogsModelTests` drives. It was a debounce on the page, a `.task` that slept before
re-filtering and was restarted by every line, so on a server logging faster than the interval
the page never moved.

Which services are switched on is followed the same way, by a child model rather than a
property: `IntegrationsModel.attach` subscribes to `SettingsStore.changes()` for
`connection_method` and `disabled_services`, then seeds, and every writer (the Integrations
page, a page's own `FeatureDisabledNotice`, onboarding, an API client, the server seeding its
defaults) goes through that one store. Its `refresh` is private, so a page cannot re-read it
on every visit, which is what Contacts, Audit Log, API & Webhooks and Firebase each did. It
also follows the selected method's own namespace, for its blank required fields, so the
Connection row and setup's gate do not each read them for themselves.

Settings are followed the same way, by `SettingsModel`, and read in a different shape
because a view reads only a few keys: `model.settings.version(of: keys)` (or
`version(inNamespace:)` for a manifest's fields) moves on every write to them, from anywhere,
and a view keys a `.task(id:)` on it to read again. Each key's counter is its own observable
object, so a write re-renders the views following that key and no others; read a version
only for keys the view actually follows, because reading it is what subscribes.

If something the app needs moves on the server without a stream, add the stream on the
server: `ServiceRegistry.healthChanges()`, `PrivateAPIRuntime.states()`,
`WebhookDeliveryTracker.changes()` and `AccessControlService.changes()` are the pattern, and
`AppDatabase.observe` follows a table whichever process path writes it; and follow it here.
Do not add a timer: a page that has none shows "expires in 0 seconds" for a block that has
lapsed. A value that lapses on the clock is the server's to announce (`AccessControlService.scheduleExpiry`), not
the page's to re-read.

## A read that can fail shows that it failed

A page whose content IS a server read composes a `ScreenModel` (`ScreenModel.swift`) and
switches on its state. `(try? await …) ?? []` makes "the server refused" and "there are none"
the same value, which is how a failing read looks like an empty list for months. The root
`AGENTS.md` says when a `try?` is allowed. In the app the cases look like this: `ToolsModel`
after `ToolManager` has already raised the alert and set `.failed` (reported on another path);
Home's count tiles, which render `-` and want no banner (a glance); and `Task.sleep`, whose
only error is cancellation. Why a settings write never is: `docs/agents/database.md`.

**A read is keyed on the server phase, never a bare `.task`.** Every list page is a `ListPage`
that switches between `ServerStoppedNotice` and its content, and the notice carries a Start
button, so a `.task { await screen.reload() }` on that view ran once against no server and
never again, and pressing Start showed "No devices" over a read that had not happened. A page
with a `ScreenModel` writes `.reloads(screen, following: model)`; a page whose rows are written
by something other than the page adds `alsoOn:` with a version the model follows from a
stream (Webhooks); a page with its own read writes `.task(id: model.phase.isRunning)`.
`ScreenReloadPolicyTests` refuses the bare form.

## Home is a dashboard, and every summary on it is decided off the view

Every card summarizes state another page owns and carries the button to that page. What a
card SAYS (which services count as a problem, how minutes fold into a chart bucket, what
"today" is compared with) is `HomeDashboard`, tested in `HomeDashboardTests`. The live
server numbers arrive from `ServerMetrics`, which samples on the SERVER every few seconds;
Home keeps no clock. One stream lands on THREE properties, because a view observes a
property and they move at three rates (`MetricsModel`): `metrics.snapshot` on every
sample, for a live figure; `metrics.ring` once a minute, for the hour's sparklines;
`metrics.newMessageMinute` when a message arrives and at most once a minute, for the activity
section's read. A section reads the slowest one that answers its question, or every sample
re-evaluates it. The
message-flow and server-history sections are `ScreenModel` reads keyed on their range and on
the property that moves with them, so they refresh without a timer. Longer history is
`model.monitoring`, a fifth facade group, because none of the others is about it.

**Basic is one status header over cards in columns.** `HomeStatusHeader` is one card that
answers "is it working, and what do I type?": the state as a headline
(`HomeDashboard.headline(phase:stage:uptime:)`, which is the startup STEP while the server
comes up, so a long start never reads as hung), five cells under it (Private API, Connection,
Services, Clients, Unread alerts), and beside them how a client reaches the server
(`HomeConnectionSummary`: the address, the port, the computer ID, the QR code). A box per
answer makes the eye walk a row that mostly says "fine"; in one card the cell that is not
fine is the one with a colored symbol. The summary cards under it are `MasonryColumns`: each
card keeps its own height and goes under the shortest column (`MasonryArrangement`,
`MasonryArrangementTests`), because a grid of rows makes every card as tall as its tallest
neighbor and a card of two figures is then mostly empty. A card's figures are label left,
value right (`HomeFigure`), and the Services card draws its footer only when it says more
than its headline (`ServiceRollup.footnote`). Advanced's sections keep `StatCard` and
`EqualHeightGrid`, where a row of equal tiles is the content.

**Two depths, and Basic is the default.** `HomeModel.Detail` is picked in the toolbar: Basic is
the status header, the attention rows and the summary cards; Advanced adds the Messages and Server
sections, whose `.reloads` tasks exist only while they are on screen, so Basic never reads
`chat.db` for a chart nobody is looking at. Persisted per server as `Settings.homeDetail`,
seeded by `HomeModel.attach` beside the onboarding state and written back on change, the
`OnboardingModel` shape; Basic on a server that has never been asked.

**Anything SwiftUI rasterizes itself costs a large, fixed amount of graphics memory each time
it is drawn, and nothing else does.** It shows in `footprint` as "Owned physical footprint
(unmapped) (graphics)": nothing at rest, then far more than the rest of the app from the frame
that draws until about a second after. It is the same for one small view in a bare window, in
a large window, and without a sidebar or toolbar, so it is not glass and not the size of what
is drawn; it is the cost of that renderer running at all. How much depends on the Mac and the
macOS release, so measure it rather than quote a figure.

- **What runs it:** a Swift Charts chart, a canvas view, a drawing group, a symbol morphing
  into another (the symbol-replace content transition, in SwiftUI or through AppKit), and
  an opacity content transition between two drawings of one view.
- **What does not:** opacity, scale and position; a transition between two views (scale,
  slide, push, blur-replace); digits rolling; a symbol's bounce; shapes, animated or not;
  a `ProgressView`. These are layers the window server composites.
- **When a chart is drawn again:** when its data changes, when its SIZE changes, and when
  it MOVES inside the view that hosts it (a neighbor growing and pushing it along). Not
  when a neighbor changes without moving it, however that neighbor animates, and not when
  the page scrolls. SwiftUI already skips the chart's body; what repeats is the drawing.
  A chart in a hosting view of its own is not redrawn when it moves, only for its own
  data and size.

So Basic, which is the Home left open and whose cards change width with the window, draws
NO chart: its failed sign-ins are rectangles (`HomeFailedSignInsBars`, scaled by
`HomeDashboard.bars`), and resizing Basic costs next to nothing.

**Advanced keeps its charts, on purpose.** It pays the cost when they are resized, re-read (the
server series move once a minute) or pushed along: about a second each time, and only while Advanced
is on screen. Five charts drawn from shapes were measured against the same five as charts, in one
window: a resize took the same time and the same CPU, and only the memory differed. Drawing them by
hand would trade the axes and ticks Swift Charts lays out itself for a saving nobody has seen cost
anything, so it waits for a Mac where the redraw is felt. The one exception is the weekday grid
(`HomeHeatmap`), which is shapes because a chart could not draw it: a rectangle mark on a numeric
axis has no width of its own, and each cell came out as a dash.

**Measuring this takes several seconds of samples around ONE event.** The memory appears
about 0.4 s after the frame that draws and is gone about 1.2 s later, so one reading taken
right after an event, or a sampler that stops inside a second, reads zero and reports a
costly thing as free. Read `footprint` ten times a second for five seconds or more and
take the peak. The clean form is a bare window holding the one view under test, changed
on a timer: it needs no pointer and no keyboard, so it neither disturbs nor is disturbed
by whoever is using the Mac, and a figure from it is one view's and nothing else's.

A page arriving (opacity and position) measures nothing, and neither does a resize of
Settings, Integrations or Logs. What the cost rules out on Home: a figure that moves
on every sample is not drawn live: the Memory card shows the last finished minute, not
the snapshot, and the other live figures change only when something happened. A relative age
goes through `HomeDashboard.relative`, which is to the minute, because `formatted(.relative(…))`
says "5 seconds ago" and then "10 seconds ago". It is the app's ONE relative age, off Home as
well (the audit log, scheduled messages, webhook deliveries, registered devices), so a
summary that formats one takes `now` and calls it; `SharedComponentPolicyTests` refuses
`.relative(presentation`, `RelativeDateTimeFormatter` and `style: .relative` anywhere else
in the module. The same rule holds off Home: a stream that
lands in the glass sidebar reports no faster than it has to (`progressReportInterval` is five
seconds), and a degraded service that measures its progress is in flight on Home, not a
problem whose text moves with every report. CoreAnimation-driven motion is exempt: a
`ProgressView()` spinner inside a glass card was measured at no cost at all, because it is a
layer of its own and never re-renders the view under it.

**A card's inputs are what lets SwiftUI skip it, so nothing in a body reads `.now`.** A
clock reading handed to a card goes through `HomeDashboard.minute`, so the card is the same
value for a minute; a placeholder is built once (`Glance.sample`, `HomeActivity.sample`,
`HomeServerHistory.sample`), never `placeholder(now: .now)` in a body; and every chart is its
own `Equatable` view under `.equatable()`, apart from the live figure beside it, because a
chart is the most expensive thing on the page to lay out and its data moves far less often
than the figure. Measured before these: every five-second sample re-evaluated the whole page,
seven charts included.

**What Home has read lives on `HomeModel`, not in the page's `@State`, and a visit reads only
what is stale.** The reads are the most expensive the app makes (every message counted, every
attachment grouped, a month of messages read three ways), and held in `@State` they ran again
on every visit, because `.task(id:)` fires on every appearance and the detail column tears the
page down whenever another page shows. `HomeModel` keeps the glance, the two `ScreenModel`s
and the ranges for the life of the app model; each read records what it was read for and when
(`ReadFreshness`), PER CARD (`Glance.Card`, with `Visit.key(for:)` naming what each card
depends on: only Delivery follows the device and webhook versions), and a visit reads only
the cards whose key moved or whose values are older than `HomeModel.maximumAge`. The Refresh
button in the toolbar, beside "Updated … ago", reads everything on screen. This
is not a timer, and the rule above stands: the age is measured when the person arrives, never
on a schedule. `ScreenModel.reload(for:unlessFresherThan:)` and the matching `.reloads(…,
unlessFresherThan:)` are the general form; `ScreenModelTests` and `ReadFreshnessTests` pin
what a visit costs. A stop clears it in `HomeModel`'s `detach`. The reads themselves go
through `HomeReads`, one door per read, handed over once the server is up and dropped when
it stops; `HomeModel` holds no `AppModel`, and the views hold no reads. The doors are
closures, not the server types (`AdminInterface`, `ScheduleInterface`, `DeviceRepository`,
`ServerMetrics`), so `HomeModelTests` drives `load(for:)` with doors that count their calls;
`HomeReads.live` is the one place that names the types.

**A first read is a skeleton of the card, and each card reveals on its own.** The glance is
read concurrently and each value assigned as it lands; a card is a `Skeleton` while a glance
read is in flight and its own values (`Glance.hasArrived`) are not back, so Library waits on
the totals and Delivery does not. A card whose read failed stops being a skeleton the moment
the read finishes and draws `-`, and a Refresh never re-skeletons a value on screen, the same
rule `ScreenModel.load` keeps with `if state.value == nil`. The two sections are skeletons
under `screen.state.isLoading`. Figures the model follows from streams (`metrics`,
`accessControl.snapshot`, the header's cells) are not reads Home makes and render `-` until the stream
seeds, never a skeleton. Placeholders live on the data types (`Glance.placeholder(now:)`,
`HomeActivity.placeholder(now:)`, `HomeServerHistory.placeholder(now:)`), take `now`, and
carry every row a card adds once a value is present, so the skeleton is the loaded height;
`HomePlaceholderTests` pins that. Every chart on Home takes `chartFrame(height:)`, which is
a flat block under redaction, because a chart of placeholder bars reads as data.

## Views

**The window's persistent chrome is the sidebar, and it carries three things.** `BrandHeader`
(`Branding.swift`) at the top, the navigation list, and `ServerStatusBar` at the foot: both
ends pinned rather than being list rows, so neither scrolls away or becomes selectable, and
neither given a divider of its own, because the sidebar is one surface. The list can be longer
than the sidebar (in Settings its tabs are rows too), so each end is a bar the list scrolls
UNDER: `safeAreaBar` on macOS 26, which fades the rows beneath it and draws the system's own
edge, and a `safeAreaInset` backed by the bar material below that. A bare inset draws the rows through the strip's text.

**The list is grouped, and the grouping keeps the shortcut order.** Ten rows in one run are
scanned from the top every time; under headings a person finds the heading, then one of two
or three rows. A page's heading is `Destination.group` (`SidebarGroup`: Home alone, then
Messaging, Services, Diagnostics, and Guides with Settings last under no heading), and
`SidebarDestinations.sections(visible:)` builds the sections from the visible rows without
reordering them, so ⌘3 is still the third row down; `SidebarDestinationsTests` pins that. A
group whose rows have all left has no heading, and no heading folds: a folded one could hide
the selected page.

**Settings' tabs are rows under Settings, there while Settings is in front**
(`SidebarDestinations.items(in:selection:)`, a `SidebarItem` each). The page draws no tab
selector of its own: a second navigation column inside the page takes the rows' width, and
a bar over the page covers them. The tabs follow the selection rather than a disclosure a
person could fold, for the same reason no heading folds; shown always, they are eight rows
nobody on Home needs. In Settings the selected row is the TAB (`SidebarItem.selected`), and
the Settings row opens Settings on the tab it was left on. The Permissions count rides on
the Settings row from any other page and on the Permissions row in Settings, never both.
The window's default height shows every tab without scrolling. `SidebarDestinationsTests`.

**Motion marks an event, there are three kinds, and all three are free** (`Motion.swift`).
A page and a settings tab ARRIVE (`arrives(as:)`): the new one fades in and rises into
place while the old one is gone at once, because a crossfade keeps the leaving page's
toolbar items beside the arriving page's. The detail column paints the window background
behind the arriving page, since a page fading in over nothing shows the desktop through
the column. A figure ROLLS to its next value (`rollsFigure`). A state's symbol CHANGES
(`ChangingSymbol`): the old one shrinks out as the new one grows in, which is two views and
a transition, never one image morphed, because the morph is one of the things SwiftUI
rasterizes itself (above) and the transition is not. The bell bounces when the unread count
goes up, never when it goes down. Each reads Reduce Motion itself, so no call site can
forget it. Nothing under the pointer animates: `rowHover()` is immediate, because a
highlight that fades in reads as slower than the pointer.

**A row that names a kind of thing wears an `IconTile`.** A glyph in the text color makes
every row of a list the same gray shape. The tile's color is the service's category
(`IconHue`), never its state: the hues leave out every color a `StatusTone` uses, so a page
of tiles is not a page of warnings, and a service that is switched off draws the neutral
tile. `IconHueTests` holds one hue per category.

**The accent color is the system's.** The logo's blue is the system blue at a lower
saturation (`Branding.tint`), so an accent of the app's own would be a change nobody could
see, at the price of overriding the accent a person chose for their Mac. The brand is
drawn where the logo is: the sidebar's head, and the setup assistant's welcome step.

**The window title is the page.** `BrandHeader` names the product once; with the product as
the title and the page as its subtitle, "BlueBubbles" stands twice in the window's top left
corner and no page has a title. The cost is that a window with its sidebar hidden is named
for the page alone; the Dock, the Window menu and the menu bar item still name the app.

**The toolbar is the page's.** Documentation, Discord and Donate are one menu
(`CommunityLinks`) beside the notification bell, not three buttons: links that are the same
on every page take the toolbar's room from the page's own actions on every page. The Help menu
lists the first two as well.

**The sidebar's server button is prominent only when it brings the server up**
(`ServerPrimaryAction.isProminent`): Start and Set Up… are what a person looking at a stopped
server came for, and Stop, which is on screen for as long as the server is healthy, is a
plain button. `PresentationRulesTests`. `Branding`
is the one place that knows the mark: the logo is a SwiftPM resource
(`Resources/Branding/Logo.png`, copied from `Artwork/Icons/`), decoded once into a `static let`,
with an SF Symbol fallback so a bundle assembled without its resource bundles still renders a
name rather than a gap. An address a user pastes somewhere is a `CopyableValue` (the row in
`Sources/BlueBubblesApp/AGENTS.md`), but not the bulk "Copy" buttons on Logs and
Notifications, which are page actions rather than fields.

- **No `AnyView`.** A slot that takes a view takes a generic parameter with a `@ViewBuilder`
  initializer and an `EmptyView` default (`SettingsSection(_:subtitle:content:trailing:)` in
  `SettingsLayout.swift`). Erasure defeats SwiftUI's diffing and hides which views a section
  can hold.
- **Rows are identified by the model's id, never by offset.** `ForEach(…, id: \.offset)`
  re-animates every row below an insertion and moves state between rows on deletion. There is
  no offset id left.
- **A selection that has to span rows is one text view, not a stack of `Text`s.** A SwiftUI
  selection lives inside ONE `Text`, and in a LAZY stack it cannot do otherwise, because the
  rows are built and thrown away as they scroll, so a stack trace in a stack of `Text`s can
  only be copied a line at a time. The log viewer is `LogTextView`, one read-only `NSTextView`,
  which is also
  where ⌘A, ⌘F and a selection that survives the tail arriving under it come from. The cost
  of one document is paid by EDITING it: `LogDocumentUpdate` says what changed, and a tail at
  its 2,000-line cap is a few lines off the top and a few on the end rather than a rebuild.
- **A bespoke settings control is a `CustomSettingControl` case, not a key comparison.**
  `SettingCustomControl` switches over it exhaustively, so a control cannot be added without
  being drawn; `CustomSettingControlTests` proves the cases and the `.custom` declarations
  in the registry are the same set, in both directions.
- **A row whose switch is off is grayed out by its declaration, not by a key comparison.**
  `SettingPresentation.requires` names the parent's storage key; `SettingRow` disables the
  control and adds one `.locked` footnote saying which switch to turn on. It FOLLOWS those
  keys (the parent is usually the row directly above, and reading once left four FaceTime
  rows gray until the tab was left and re-entered), by keying a `.task(id:)` on
  `model.settings.version(of:)`, and only a row that declares one reads that version at
  all. Which switch to name is `Settings.blockingRequirement`'s decision and
  not the view's: chains exist (`auto_install_hour` → `auto_install_updates` →
  `check_for_updates`) and it answers with the outermost one that is off, because naming a
  nearer one points at a row that is itself grayed out.
- **A setting drawn by a bespoke screen is marked `isInternal`, and the screen declares
  its list off the view.** `bind_address` and `use_custom_certificate` configure the HTTP
  listener, so they sit behind Configure HTTP Settings on the Connection page rather than
  loose in the Connection form; `HTTPSettingsPanel` names them and `HTTPSettingsPanelTests`
  proves the generated page does not draw them too. The rows are `SettingRow`, the same
  view the generated page uses: a second copy of a field drifts, and the copy nobody
  looks at is the one that is wrong.
- **What the Start button does is `ServerPhase.primaryAction`**, with a title per placement
  (`ServerPrimaryAction.title(in:)`: the sidebar's strip, the menu-bar menu,
  `ServerStoppedNotice`) and one verb, `AppModel.performPrimaryAction`. The three buttons each
  decided for themselves and disagreed in `.migrationRequired`: two said "Set Up…" or
  "Finish Setup…" and the notice said "Start Server" over a button that opened the migration
  sheet. `PresentationRulesTests` holds it beside `ServerPhase.tone`.
- **A state's color is a `StatusTone` (`StatusTone.swift`), never a color of its own.**
  One vocabulary for notices, footnotes, status dots, Home's tiles and every row colored by
  its state: `.informational`, `.good`, `.attention`, `.problem`, each with its `tint` and,
  for a tone drawn on its own, its `symbol`. A view maps its state to a tone; a rule that
  answers with one lives off the view (`ServerPhase.tone`, `AuditRowSummary.tone`,
  `StatusTone(Severity)`); private color maps drift, until a starting server is a warning in
  the sidebar and unknown on Home. A chart's series color
  is not a state. `SharedComponentPolicyTests` refuses `.red`, `.orange`, `.green` and
  `.yellow` under `Views/` outside a chart's gradient or scale.
- **A symbol over an explanation is `NoticeCard`, and its color is a `StatusTone`, not a
  `foregroundStyle`.** Tone is a separate argument on purpose: a notice explaining how a feature works must not
  borrow the color of one reporting a problem, and `.informational` is the default because
  a page of colored symbols teaches people to ignore the colored one that matters. Use
  `NoticeBody` where the caller owns the container, as `FeatureDisabledNotice` does.
- **Shared views live in `Views/Components/`**, with the tokens they are measured in
  (`SettingsMetrics.swift`). The folder is the list: a component named here and not there has
  moved, and one there and not here is still shared. A short secondary figure in a toolbar (a count, "Updated …
  ago") is `ToolbarCaption`, which carries the inset the toolbar's glass capsule needs.
  A capsule with a word in it is `Tag`, tinted when the word is a judgment ("Required") and
  plain when it describes ("built-in"); a page drawing its own drifts in padding.
  A search box on a page is `SearchField`, one look (`contentSurface` at the field radius)
  rather than a background per page; a database-paged list's footer is `Pager` over the page's
  `PageCursor`.
- **A service's status line is `ServiceStatusLine`, never a `Label` colored on
  `isProblem`.** The words are `ServiceStatusSummary`'s, off the view, and the color is the
  line's `StatusTone`, so its sentences can be asserted. A line with different words for a
  different place (`publishedAddressLine`) is another function on `ServiceStatusSummary`,
  not a switch in a view.
- **A row that names an integration is `ManifestRow`.** The glyph is `manifest.symbol`, the
  tags beside the name are a slot (`Tag`, a selected dot), the trailing edge is a slot (a
  button, a count), and `showsChevron` says the row leads somewhere. The caller owns what
  pressing it does: a `NavigationLink` around it or a button in the trailing slot. The
  Firebase devices row is not a manifest and uses the initializer that names its parts.
- **A file drop target is `DropZone`, and it always has a Choose button.** A drop cannot be
  reached by keyboard or VoiceOver, so dragging is never the only way in. Dropped and chosen
  files reach the same closure as one batch, and a whole page that accepts drops uses
  `acceptsFileDrop`. `allowedContentTypes` narrows the panel only: both callers classify a
  file by reading it, and refusing a drop by extension would refuse the misnamed one they
  could have read. `SharedComponentPolicyTests` refuses `isProblem`, a `chevron.right`
  image and `.onDrop(` in a view outside the component that owns each.
- **A card that opens with a headline is `TitledCard`**, with a `trailing:` slot for a
  tag or a spinner beside the title. Nine cards drew it at three spacings; it has one,
  `SettingsMetrics.cardStackSpacing`. A card titled by a `Label` (`HomeCard`) or by a value
  (a device's name) is another shape and stays one. `SharedComponentPolicyTests` refuses a
  `ContentCard` whose first lines are a literal `.headline` `Text`.
- **A failure said in one line is `ErrorLine`**, `.regular` under a page, a section or in a
  sheet's footer and `.compact` inside a row. Not a footnote in a settings row's list (that
  is `SettingsFootnote`, keyed by its kind) and not a state a page is IN (a `NoticeCard`).
  What a one-off button did is an `ActionOutcome` drawn by `ActionOutcomeLine`: done,
  waiting on somebody else (a system sheet), or failed, which is drawn as an `ErrorLine`.
  The button's busy flag and that outcome are an `ActionRunner`, which also runs the action
  as the operator.
- **The address a person types into a client is `ServerAddressRow`**, over the model's
  followed `clientAddress` and `APIReachability`'s placeholder and note, so it moves when a
  tunnel republishes and is never offered while nothing is listening behind it.
  `ClientAddress.forThisMac` is the `localhost` fallback, and it is only for a request made
  from this Mac (the API reference's samples): on a phone, `localhost` is the phone.
- **Rows divided by a line are `DividedForEach`, and a tick box over a set is
  `Binding(contains:in:)`.**
- **A section with nothing in it says so with `SectionEmptyText`**: one quiet line, callout
  and secondary, with a row's vertical room. A whole
  page or list that is empty is an invitation instead (`ContentUnavailableView`, the
  `ListPage` empty slot). `SharedComponentPolicyTests` refuses a `Text("No …")`,
  `Text("None …")` or `Text("Nothing …")` elsewhere under `Views/`.
- **A measurement is a token from `SettingsMetrics.swift`, never a number at the call
  site.** Corner radii are `cardCornerRadius` (a card), `tileCornerRadius` (a surface that
  stands on its own smaller than a card: a drop zone, a choice, a migration step),
  `fieldCornerRadius` (a field, a block or a clipped table inside a card) and
  `rowCornerRadius` (a row's hover or selection highlight); a leading symbol column is
  `iconColumnWidth`, and the gap between the blocks a card stacks is `cardStackSpacing`. A
  radius that is one control's own geometry is a named constant in that control's file
  saying what it is relative to (`ConversationRow`'s inset highlight). A one-off measurement (a chart's height, a glyph's size, the width one picker
  needs) stays where it is: a token claims a sameness, and a one-off has none.
  `DesignTokenPolicyTests` refuses a literal `cornerRadius:` or ideal sheet size under
  `Views/` outside the tokens file.
- **A copy to the clipboard is `Pasteboard.copy(_:)`.** It clears before it writes, which a
  hand-written `setString` can forget, leaving another app's representation to be pasted.
  `SharedComponentPolicyTests` refuses `NSPasteboard` anywhere else in the module.
- **A case is identity; its title is a computed property.** `Destination`, `SettingsTab`,
  `SettingSection`, `ScheduleRecurrence`, `LogLevelFilter` and `ScheduleDraft.Recipient` have no raw
  display string. A status read off a record goes through the declared enum:
  `ScheduledMessageStatus(rawValue:)`, never `case "sent"`, so a renamed case is a compile
  error rather than a silent fallback. A settings
  section is a `SettingSection` case from `BBSettings`, placed on a tab in
  `SettingsTab.sections`; `SettingsTabTests` proves every case is placed exactly once, and
  `SettingSection.summary` is the sentence under its header. A wire value a case maps to
  (`Repeats.intervalType`) lives on its own property with a comment naming the contract, so
  renaming what a person sees cannot change what a client receives.
- **A destructive action confirms when it destroys something a person made; it is one
  click when it undoes the server's own bookkeeping.** Revoke a device (they enrolled it),
  Remove a webhook (they typed its URL and chose its events), Cancel a scheduled message
  (their words), Disconnect Firebase, Turn Off or Reset an integration: a
  `confirmationDialog` naming the thing, with the destructive button first. Clear All
  blocks and Unblock are one click: the server made those entries, they expire on their
  own, and a wrong one is re-made by the next failed login. Remove on a past scheduled
  message is one click too: the message already went or was stopped, and the row is the
  server's record of that. Clear All on the Past section IS confirmed, because it takes
  every failed row's error text, the only record of why a send never happened, in one go. Four of the first kind were
  one click and four were confirmed, and a person learns from the confirmed ones that a
  red button is safe to tap. While a mutation is in flight the button is disabled
  (`screen.isPerforming`), so a double-click cannot run it twice.
- **A switch shows its new position while the write is in flight.** A toggle or picker bound
  straight to server state flips, snaps back on the next render, and flips again when the
  reload lands, and one that asks for confirmation first snapped back instantly, which reads
  as a control that refused to move. Bind it through `Binding.optimistic(current, pending:,
  write:)` (`OptimisticWrite.swift`), which holds the value being written and lets it go in
  a `defer` (unless a newer write has put its own value there), so a refused write snaps
  back beside the error that says why; a switch that
  confirms first passes `asksFirst:` and its dialog runs `OptimisticWrite.perform`. Text
  fields are the exception, on purpose: a
  rejected password must not sit in the field looking saved.
- **A dialog presented over an optional is `.isPresent($optional)`**, or
  `.isPresent({ … }, dismiss: { … })` when a model owns what is presented
  (`Binding+Presence.swift`). `ViewPlumbingPolicyTests` refuses a hand-written
  `Binding(get: { x != nil }, set: …)`.
- **A sheet is `SheetScaffold`.** Title and subtitle, the content, and a footer that commits,
  in the same places on every sheet. What genuinely differs is a parameter: `SheetCancel`
  (`.dismiss`; `.action` for a sheet held on a model, whose Cancel has to tell the model;
  `.none` with "Done" for a form that saves as it is edited, where a Cancel would promise
  an undo that does not exist) and `scrollsContent: false` for content that scrolls itself,
  a `List`. A sheet that only shows something (the audit record inspector) takes the
  read-only initializer and has a single Done, because a Cancel beside nothing to commit
  offers to undo a change nobody made. A service's form in a sheet is `ConfigureSheet`, which
  is the scaffold around `ServiceFormView`.
- **Sheets declare a minimum and an ideal size, never a fixed one**, so a person can resize
  one under a larger text size. Both are a `SheetSize`, named for what the sheet holds
  (`.form`, `.detail`, `.short`, `.prompt`, and the two sheets with their own chrome,
  `.migration` and `.onboarding`): `SheetScaffold(size:)` takes one, and a sheet that is
  not a scaffold frames itself with `.sheetFrame(_:)`. The main window's minimum height is set by the tallest sheet
  (onboarding, 640 points at its ideal), because a sheet taller than its window draws its
  footer off the bottom, out of reach.
- **⌘, opens Settings and ⌘1 to ⌘9 walk the sidebar** (`NavigationMenuItem` in
  `BlueBubblesApp.swift`); the Go menu lists the pages past the ninth without a shortcut. A menu item that navigates opens the main window first, so a
  shortcut pressed with the window closed brings the page up rather than moving a selection
  nobody can see.
- **An empty state is not shown while the read is still running.** A collection is empty
  before its first result lands, so a page that branches on `isEmpty` alone announces "No
  devices" or "Nothing scheduled" for the whole of the read. `ScreenState` keeps `idle` and
  `loading` apart for this. A list page hands its screen to `ListPage`, which shows
  `LoadingNotice` ahead of the empty case and keeps a failed read away from it; anything else
  branches on `screen.state.isLoading` itself. It is the same rule as the `problem == nil`
  guard, one moment earlier: a read that has not finished is as bad an answer as one that
  failed. `ScreenLoadingStatePolicyTests` scans for a screen that does not say.
  A dashboard card says it another way: `Skeleton` (`Views/Components/Skeleton.swift`)
  draws the card's OWN layout from a placeholder value, grayed and dimmed, and swaps to the
  read in place when it lands, so the content arrives where the skeleton was instead of
  under a spinner of another height. It is ONE view, never a redacted copy over the real
  card, which is two cards' worth of surface and layout for the length of a read. And it
  does not pulse: a pulse repeats for as long as the read runs, which on a Mac with years
  of messages is long. The loading decision still comes from `ScreenState` or, for
  the glance, `HomeModel.isLoading(_:)`; the view decides nothing.
- **And the branching that decides which of those to draw is CLOSED.** A `body` whose
  `else if` chain has no final `else` renders nothing in the state it forgot, and a view with
  nothing to draw takes its modifiers with it: the `.reloads` task never installs, so the page
  does not fill in a moment later either. `SubscriptionSettings` shipped that way and the
  Subscription tab was blank on a working server, because the state it forgot was `idle`,
  which is the state every visit starts in. Decide the state off the view and `switch` on it,
  so the compiler checks the totality — `SubscriptionPolicy.Page` is the shape. For a LIST
  page the switch already exists: `ListPage` (`Views/Components/ListPage.swift`) switches
  over `ListPagePolicy.state` (stopped, switched off, loading, empty, rows), and the page
  supplies only its empty state, its rows and, when it has filters or a pager that stay put
  while it reads, the frame the list area sits in. Scheduled Messages, API & Webhooks, Audit
  Log, Contacts and Firebase's devices are built on it, because a hand-written chain drifts
  (an empty state over a failed read, a branch that draws nothing).
  `ScreenLoadingStatePolicyTests` scans for the open chain, and for a page that composes a
  `ScreenModel` and draws the whole-page stopped notice itself instead of going through
  `ListPage`.
- **A page does not write its own "server not running" state.** `ServerStoppedNotice` is the
  one place that sentence lives and the one place the Start button sits beside it; a page that
  writes the sentence itself offers no button. `ServerStoppedNoticeTests` scans for
  the literal. Its words are the phase's (`ServerAvailability.swift`): the settings door is
  attached before the start delay, so a tab draws live rows during it, and the notice under
  them says the server is starting, with a spinner where the Start button would be, rather
  than "not running" under rows that plainly work. `FeatureDisabledNotice` is the sibling
  for a switched-off feature, with the same kind of placement: `.page` on a `SettingsPage`
  (what `ListPage` draws), `.card` above content that still renders (Firebase), `.inline`
  in a card the page draws (both API & Webhooks cards). The placement is required, so no
  page wraps it in a `ScrollView` of its own again.
- **A control a person can press has a name.** `AccessibilityPolicyTests` refuses an
  image-only label; see the non-negotiables in the root [`AGENTS.md`](../../AGENTS.md).
- **A count and its noun go through `Int.counted(_:)`.** Never `"\(n) thing(s)"`, which
  reads as unfinished copy, and never a hand-written `n == 1 ? "" : "s"`. Phrase around the verb rather than agreeing with it: "Missing 1 required
  permission" needs no `is`/`are`.
- **A footnote's identity is its `Kind`, not its text.** `SettingsFootnote` is
  `Identifiable` by kind, and a row shows at most one of each; keyed by text, two notes
  reading the same collided. Two notes a row can show AT ONCE need separate kinds: a
  rejected write and an unread secret is that pair, which is why `.secret` exists.
- **A secret is read when somebody asks for it, never when the screen appears.** A secure
  field's resting state is bullets it did not read: a `FieldEditor` (the per-field lifecycle
  `SettingRow` and `ServiceFormModel` share) asks `model.settings.presence(…)`, which answers
  stored / absent / unreadable without materializing anything, and both screens draw
  `SecretField`, whose eye performs the read through `FieldEditor.reveal` and whose hiding
  calls `FieldEditor.forget`. One lifecycle and one control, because two copies keep the
  draft, the secret and the "saved" tick in two shapes and drift on when the eye is live;
  `FieldEditorTests` asserts each rule through both doors, and what the prompt says and when
  the eye is live is `SecretFieldPolicy`. It is a LOAD, not a mask toggle,
  and hiding forgets the value again. Two reasons, and the second is the one that bit: on
  the legacy Keychain `kSecReturnData` raises the system access panel when the item's ACL
  does not already trust this binary, and an ad-hoc rebuild invalidates that trust every
  time — so opening the Connection tab cost a panel per secure field; and a value nobody
  asked to see should not sit in a plain `@State` String, which is the rule onboarding has
  always followed (below) and the settings screen was the last place breaking.
  A row that has not read its secret has to SAY so, because bullets it did not read look
  exactly like an empty field: `SettingRowState.secretFootnote`. And "the Keychain refused"
  is never inferred from an empty read — an empty stored value is a real state — it is asked
  for, through `model.settings.isUnreadable(_:)`.
- **Nothing writes a setting on the way out.** A view being torn down is the one place that
  cannot show what a write refused, so a rejected password would sit in a field nobody can
  see, saved as far as anyone could tell. A row or form leaving with an uncommitted edit
  KEEPS it (`model.settings.keepDraft(_:typedOver:for:)`) and takes it back when it
  appears, still under "Not saved yet", unless the stored value has moved since. A sheet's
  Done commits before it closes (`ServiceFormView.commitRequest`), and a refused field keeps
  the sheet open. `ViewPlumbingPolicyTests` refuses a commit or a settings write inside
  `.onDisappear`.
- **A service's form is built from the settings row's controls, and keeps the row's
  lifecycle, `FieldEditor`.** Both map their declaration (`SettingPresentation.Control`,
  `FieldKind`) into one `FieldControl` and draw it with `FieldControlView`, so a path is a
  text field with Choose… on both. `ServiceFormView` follows its manifest's namespace
  (`version(inNamespace:)`), so a reset or another writer shows without rebuilding the form;
  a field holding an edit keeps it across the re-read. A refused write says why under the
  field, as a row does: a switch or picker snaps back, and text keeps what was typed, still
  marked unsaved, so it can be corrected; and a read that fails says so above
  fields it leaves untouchable. The Keychain sentence is `SecretFieldPolicy.note`'s, for
  both. A number outside its declared range is refused under the field
  (`ServiceFormLayout.rangeFailure`), never clamped as it is typed.
- **A preference written from a `didSet` goes through a `PreferenceWriter`**, one write at
  a time and the last value set last, because two tasks racing to the store are not
  promised to land in order. A read-modify-write of a list several switches share
  (`IntegrationsModel.toggle`) starts from what the switches already say, not from the
  last read.

## Setup asks for what is missing, and only that

**The welcome step is the product, not a paragraph.** It draws its own heading
(`OnboardingStep.drawsOwnHeading`): the logo and the name at a size that says which app
this is, the step's sentence, and three points a person wants before pressing Continue
(how long, that nothing is final, that SIP stays on). The shell draws no header above it.

Two rules the onboarding steps are built on, both of them the result of a step that asked
for something it already had or waved past something it did not.

- **The password is kept, not re-asked.** The stored value is never read back into the
  field (that would put a real secret in a plain `@State` for the session) so an empty
  field means "not set" on a fresh install and "set, and not shown" on every other.
  `OnboardingSession.hasStoredPassword` asks the store which, through `model.settings.secret`,
  reading only `isEmpty`. It opens the gate, changes what `PasswordCard` says, and stops
  `savePassword` writing an empty string over a working password. An adopted Electron
  install has a password in the Keychain; the step that demanded a new one would have
  disconnected every client already paired. Deliberately NOT `presence(ofSecretKey:)`, which
  the settings screen uses to avoid materializing a secret: presence answers "is there a
  row", and this gate needs "is there a USABLE password". A secret stored as the empty
  string is present and lets nobody in, and a setup step that waved it through would finish
  with an open server.
- **Contacts is asked for when somebody presses its button on the permissions step**, like
  Automation and Notifications, and the service starting does not ask. Setup finishing with
  it unanswered raises the notice leading to the Permissions tab (`RunningServer.setupFinished`).
  `UnansweredContacts` has the launches that never reach this step.
- **A connection method with no program blocks, with a tick box.** A note beside a live
  Continue is one somebody takes, finishing setup with a tunnel that can never start. It is acknowledged rather than hard-blocked, the same shape
  `permissionsGate` uses and for the same reason: a download can fail for something the
  person cannot fix now, and the connection step has no Skip, so a hard block leaves Quit
  as the only way out. `OnboardingAnchor.requiredProgram` is what `OnboardingView` scrolls
  to when the program turns out to be missing, because the download button is below the
  fold and nothing said there was anything further down.
- **What a connection method still needs is one answer, `ConnectionMethodNeeds`, and setup
  draws all of it.** A program, a blank field, and a step only a person can take. The step is
  the kind that was missed: Tailscale's sign-in link is an alert, the bell that carries it is
  behind setup's sheet, and the step never read it, so a person who had just downloaded the
  program had nothing to press. `model.connectionNeeds(of:)` is the door, the Connection row
  and setup both read it, and `ConnectionMethodSteps` is the one drawing of a step. What stays
  different is how much is drawn: the row is one line and one button per need with a sheet
  behind it, and setup is the service's whole panels, because setup cannot send anyone to
  another page. `SharedComponentPolicyTests` refuses a view reading the steps or `tools.first`
  for itself. A pending step is a note on the gate, never a block: it can arrive after the
  person has moved on, and it can be somebody else's to take.
- **One decision per step, and setup asks only what a person can answer.** The password is
  its own step, in every plan; the connection step joins only when something will connect
  (`needsConnectionMethod`). The port is not asked at all: the default serves nearly
  everyone, and the field is under Settings › Connection. Three methods are shown
  (`ConnectionMethodChoices.featured`) and the rest are behind "More options", opened when
  the chosen one is among them. Local Network for a phone or desktop client is a note on the
  gate (`includesTheApp`), not a block: it is right for a desktop that never leaves the
  house. And the last step ends with the address and the QR code (`PairingCard`, which
  Guides shows too) when the BlueBubbles app is a client, because pairing is what the person
  set the server up to do.
  The Private API step is two switches, one per app; FaceTime's own options are named in a
  line under them and live in Settings.
- **Setup proposes keeping the server up; the stored defaults stay off.** Start at Login and
  the daily update check are off as declared defaults, because a default applies to every
  start, a headless run from a build folder included. Arriving at the last step switches each
  on when it was never set (`OnboardingSession.proposeKeepingTheServerUp`), where its row is
  on screen to be turned off; one the person turned off is an answer and stays off.
- **Nothing on the connection step is a dead button.** Every control on it needs the running
  server, so with none the whole method chooser is a `ServerStoppedNotice`, and the walkthrough
  can be up over one because Stop is in the menu bar. A step's link comes only from a live
  alert, which the service withdraws and `AlertsModel` clears on stop.

## The reference window is the only page in this app that can ask for a request

`APIDocsView` embeds Scalar so the API reference can send live requests, and the page it
loads keeps `connect-src 'none'`: the client's `customFetch` posts to `APIDocsRelay` over a
script-message port and the APP makes the call. That indirection is not decoration. It is
what keeps CSP from having to name a runtime origin, what keeps the `null`-origin CORS
allowance out of the load path, and what stops App Transport Security refusing a plain-HTTP
LAN address. `APIDocsRelayPolicy` holds the rules — where a relayed request may be sent,
which headers a page may not assert, and the response ceiling — off the view, so they are
testable.

If anything else in this app ever needs to render remote-ish content, it goes through the
same shape. A web view with a loosened `connect-src` is not the shortcut it looks like.

## Manifests come from the catalog

Every manifest lookup goes through `IntegrationCatalog` (`manifest(_:)`,
`connectionMethods`, `manifests(in:)`, `manifestDeclaring(tool:)`) and the catalog reads the
built-in list on ONE private line. That is what lets a connection method loaded from
somewhere else reach Home, the connection row, the health strip and onboarding by changing
one line; seven screens keeping their own `BuiltInManifests.all.first { … }` is how a plugin
would be run by the registry and shown by nothing. A glyph is `manifest.symbol`, not a switch
over built-in ids. `IntegrationCatalogTests` refuses a second lookup.

## Being listed and having a switch are two questions

`isUserManageable` answers the second: whether a service has an on/off of its own in
`disabled_services`. Answering both with it hides a service without a switch, and Message
Search failing for want of Full Disk Access would then tell only the log.
`IntegrationCatalog.isListed` is `isUserManageable` or having a `settingControl`, and a service
with one has no switch on its page: `IntegrationDetailView` draws that setting's `SettingRow`
(Message Search draws `MessageSearchSection`, which is that row and the index's state) and
`IntegrationsModel.isEnabled` reads the setting. `BuiltInManifests.alwaysOn` is what stops
`disabled_services` being a second state by hand, and `IntegrationsListingTests` holds the two
lists together. It is a table here because a manifest field would have no other reader.

**A connection method has no switch either, and can still be switched off.** Choosing it is its
control, but the registry reads `disabled_services` for every service, and `--set`, the config
file, the settings API and an import can all put a method there. It then reads as selected and
never starts. So `IntegrationsModel.select` also switches the method on,
`IntegrationsModel.isSelectedButOff` names the state, and `SwitchedOffMethodNotice` draws it
with a Turn On button on the method's page, the Connection row and setup.

**A list set by an override is never written back.** Every switch is one stored list, so a
toggle made under `--set disabled_services=…` would store the whole override and leave those
services off in every later run. `IntegrationsModel.switchesLock` is set while the command line
or the config file holds the list: `toggle` refuses with `IntegrationsLocked`, and the
page freezes the switch and gives the same sentence as the reason. `IntegrationsModelTests`.

**An overridden connection method cannot be chosen over either.** A choice stored under it would
do nothing now and take effect in a later run that nobody connected it with.
`IntegrationsModel.connectionMethodLock` is the same `IntegrationsLocked` for that setting:
`select` refuses, and the menu, Use This, setup's cards and the Tailscale card's switch to Custom
URL are disabled with the reason (`IntegrationsLockLabel`).

What a service is doing is `model.statusLine(for:)`, one door for the list row and the page. The
page's `recovery` section draws the Permissions tab's own `PermissionRow` for what the service
declares and does not have, asks for the live probe cadence while it is on screen, and offers Try
Again where `ServiceStatusSummary.offersRetry` says it can change something. A grant does not
need it: see "How a grant reaches a service" in
[`../../docs/agents/architecture.md`](architecture.md).

## Policy lives off the view

The module's folders say which of these a file is. The root holds the shell: the app and its
delegate, `AppModel`, `RootView`, the facades (`ServerAccess.swift`), the factory, the
attachment list, the shutdown target, termination, launch options and operator attribution.
`Models/` is state with a lifetime (child models, page models, `ScreenModel`,
`ActionRunner`, `FieldEditor`); `Observation/` is what is followed from the server
(`ServiceHealthObservation`, `PrivateAPIObservation`, `AddressObservation`,
`TableChangeCounter`, `BackgroundActivity`); `Policy/` is the decisions below, and the API
reference's request relay (`APIDocsRelayPolicy`), which is security policy rather than a
view, and `ServerPhase` and `StartupStage` with their words; `Navigation/` is `Route`,
`Destination` and the sidebar's rules, the settings tabs and their blocks, and where an
alert's action goes; `Support/` is the binding, pasteboard, `BuiltOnce` and view-door
helpers; `Views/` is views. A
file that decides goes in `Policy/` whatever screen it serves, because a decision that
deserves a test cannot live on the view that uses it.

**The folders span two targets.** `BlueBubblesAppCore` holds every model, policy, navigation
and observation file that imports no SwiftUI and names neither `AppModel` nor the
composition root, under the same folder names, with `asOperator` and the app's alert
identities at its root; `BlueBubblesApp` keeps the views, the shell, and the files that name
`AppModel`, the composition root, a view or Sparkle (`IntegrationCatalog`,
`ConnectionMethodNeeds`, `SettingRowState` and the other policy that answers with a
`SettingsFootnote`, `HomeModel`, `PageModels`, the onboarding session and the rest). The
point is the test: `BlueBubblesAppCoreTests` builds the core and the domain modules and no
view, so a suite that needs only the core lives there and a change to a view never selects
it. A color is SwiftUI's, so `StatusTone` is the core's and its `tint` is the app's
(`Support/StatusTone+Tint.swift`); `ScreenModel` is the core's and the `reloads` modifier the
app's (`Support/ScreenModel+Reload.swift`); `HomeDashboard` is the core's and its connection
tile, which reads the root's `ConnectionActivity`, the app's. The core's declarations are
`package`, because the app and the tests are the only modules that read them.
`Tools/package-graph/check.py` holds the boundary (`app-core-below-the-views` and
`SDK_IMPORTS_REFUSED`); the source scans in `Tests/SourcePolicyTests/` read both targets.

A decision a view makes is an enum or a struct in a `Policy/` folder (the core's, or the app's when it needs SwiftUI), not a static on a `View`; those folders are the list. `ScheduleDraft` is the
schedule sheet's form as one value: whether Save is possible, which GUID it is aimed at and
the request it sends. `SettingRow` builds ONE `SettingRowState` from its `FieldEditor` on
every render and asks it what to commit, what to keep and what to follow; its control is
`FieldControlView` (`SettingControls.swift`), handed the row's bindings and commit.
`SettingsTab.blocks` is each tab as generated sections and bespoke panels in drawing order,
so the page has one exhaustive switch rather than a comparison per tab.
`ServerPrimaryAction` is what the Start button does and says in each phase. `SendLaterGuidance` is the sentence set the
Scheduled Messages page shows about Apple's Send Later, keyed on the macOS major and
`PrivateAPIPresence`; its version floor is `PrivateAPICapability.sendLater.minimumMacOS`,
never a number typed into the app. Touching a SwiftUI `View` type from a test process traps, so a decision
that deserves a test cannot live on the view that uses it. If you find yourself writing a
`static func` on a view that decides something, move it.

**Three shapes hide a decision from a test, and the last two are the ones people miss.** A
`private func` on the view is the obvious one. A type NESTED in a view is the second:
`LogLevelFilter` sat inside `LogsView`, so naming it meant naming the view, and the rules
that `critical` belongs under Error and that a line with no level appears only under All were
asserted by nothing. The third is a rule that MUTATES `@State` rather than answering:
`moveSelection` wrote the new selection in place, so it could not be asked what it would do —
`ChatPickerNavigation.selection(movedBy:in:from:)` returns it and the view does the writing.

A rule that reads the clock is the same problem in a fourth costume. `BlockedClientSummary`
and `ScheduledMessageRow.when` both take `now` as a parameter, which is what makes their
boundaries — a block that has just lapsed, a send eighteen hours out — something a test can
state rather than wait for.

Moving them is not bookkeeping: doing it found that the Scheduled Messages page showed a raw
GUID for every GROUP chat, because the rule split on `";-;"` and a group GUID is `any;+;chat…`.
It now goes through `ChatGUID`, which knows both separators.

**A note value that is a `View` carries main-actor isolation with it.** `SettingsFootnote`
conforms to `View`, so its stored properties are main-actor isolated and a key path to one
cannot be formed anywhere else; `SettingRowStateTests` and `ServiceFormLayoutTests` are
`@MainActor` for that reason alone. The rules themselves are pure. If a decision layer starts
to feel constrained by this, the answer is a plain note value the view renders, not a
`@MainActor` on the rule.
