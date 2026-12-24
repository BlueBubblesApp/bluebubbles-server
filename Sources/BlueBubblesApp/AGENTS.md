# BlueBubblesApp

The SwiftUI application: the settings window, onboarding, and the menu bar. It hosts the
server; it does not reach into it.

This file is the rules. Each section ends with a link to the matching section of
[`docs/agents/app.md`](../../docs/agents/app.md), which holds the measurement, the failure or
the history behind the rule; read that before arguing with one. The wider picture is
[`docs/agents/architecture.md`](../../docs/agents/architecture.md).

## Reach the server through a facade, never `AppContext`

- `AppContext` is private to the composition root. A view reads state off `AppModel`; the model
  reaches server capabilities through the grouped facades in `ServerAccess.swift`
  (`model.security`, `model.messaging`, `model.delivery`, `model.subscription`,
  `model.monitoring`, `model.connection`), built only by `AppModel.swift`; what a child model
  is attached to while the server comes up is `AttachmentSources`. The model reads no member
  of the context itself. No door returns the context, even typed
  as a protocol (`as? AppContext` recovers the container); a protocol-typed door returns a
  private forwarder (`PushSetup`). Only `settings` and `serverAdmin` sit flat on the model;
  a new capability goes in a group. **`AppModel.server` is private**: what a view needs of the
  running server is a door or a verb on the model (`finishSetup()`,
  `restartService(_:)`). `FrontEndPlumbingPolicyTests`.
- **Settings have one door, `model.settings` (`Models/SettingsModel.swift`), and it is not an
  optional.** With no server every call THROWS `ServerNotRunning`, which `DiagnosticText`
  renders, so a write with no server never flips back silently. Its writes run as the
  operator, so a view does not wrap them in `asOperator`. `ViewPlumbingPolicyTests` refuses
  `SettingsStore`, `settingsStore` and `.changes()` under `Views/`.
- **A change the app makes to the server runs inside `asOperator`**
  (`OperatorAttribution.swift`): a settings write, an access-control change, a webhook or
  scheduled message, an import, a license exchange. **A write a facade or a child model
  offers opens it itself** (`model.subscription.refresh()`, `model.messaging.schedule(_:)`,
  `model.accessControl.unblock(address:)`), so the call site cannot forget. The app's own
  bookkeeping is `.system(component: "app")`. `OperatorAttributionPolicyTests` fails the build
  on a write that is neither, and on a door whose writer stops opening one. Every change on
  `model.accessControl` and the webhook writes on `model.webhooks` (`register`, `update`,
  `remove`) are doors too, and so are `create`, `update` and `revoke` on
  `model.mcpClients`.
- **A one-off action's busy flag and outcome are an `ActionRunner`** (`Models/ActionRunner.swift`),
  `ScreenModel.perform` without the re-read: it runs its body as the operator, so a button
  cannot forget, and it is named `runner` or `…Runner`, which is how
  `OperatorAttributionPolicyTests` finds it. Never a hand-written `isWorking` beside an `outcome`; a read's own flag is
  `ScreenModel.isReading`. What an action did is an `ActionOutcome`, a banner that outlives
  the action a `StampedOutcome`, and a count a page reports (`ContactsPageModel.status`) is a
  `.done`. `PageModelPolicyTests` refuses an `is…ing` set around an `await` in a view.
- **A page that sequences server calls has a page model in `Models/`**, an `@Observable`
  class over the doors it needs, so a test drives the sequence. `PageModels` (`model.pages`)
  builds every one, wired once and asserted in `PageModelsTests`; the view holds it
  `@BuiltOnce`, never `State(initialValue:)`, which built one per redraw
  (`ViewPlumbingPolicyTests`). The set is `PageModels`' members; `ServiceFormModel` is a
  typical one. A read that is the content is a
  `ScreenModel` and its decision is in `Policy/` (`MessageSearchStatus`,
  `ConversationPickerContent`). A view's `private func … async` that awaits `model.` twice is
  the shape this replaces; `PageModelPolicyTests` refuses it, with a named allowlist. A
  program panel's buttons run on `ToolsModel`'s own tasks (`ToolsModel.start`), never a
  button's `Task {}`.
- **State with its own lifetime is a child model in `Models/`**, each `ServerAttachable`, and
  **attach and teardown are one list** (`ServerAttachments.swift`): `attachments.attach(child)
  { $0.attach(…) }` records the detach in the same call, and `detachAll()` undoes every entry
  in reverse on every way out. `FrontEndPlumbingPolicyTests` refuses a child attached or
  detached by hand. `SparkleUpdater` is the one child that outlives the server, and
  `UpdaterPolicy` decides off the object whether it starts at all.
- **`AppModel` holds lifecycle and navigation, and nothing a child could hold.** Its server
  comes from an injected `ServerFactory` (the lock, storage, the migration status, the build)
  and its effects on the process and the Mac go through `HostEffects`, so `start` runs in a
  test against `StubServer`; `AppModelStartTests` pins the attach order, every failure path
  and the stop, and `RelaunchTests` the relaunch (`HostEffects.openNewInstance` and `quit`).
  A child a test has to fake takes a protocol (`ServiceHealthSource`,
  `PrivateAPIRuntimeProviding`) or doors (`HomeReads`, whose `live` is the one place naming
  the server types behind Home's reads).
- **Navigation is one door, `navigate(to:)`, taking a `Route`** (`.page`, `.settings`,
  `.service`). `selection` and `settingsTab` are `private(set)`; `detailPath` is settable only
  because a `NavigationStack` writes it. A sub-page nothing links to keeps
  its path as the page's `@State` (`FirebaseView`).

→ [app.md § Reach the server through a facade](../../docs/agents/app.md#reach-the-server-through-a-facade-never-appcontext)

## Views take what they read

- **A shared component never takes `AppModel`**: a child model, a value, or a door from
  `Support/ViewDoors.swift` (`ServerControl`, `FeatureControl`, `ShareableAddress`), so a
  `#Preview` builds it with no server (`ServerControl.inert`). A section takes the child
  models it reads; a view building a child's page model is handed `PageModels`. A page
  (Home, Integrations, Settings, setup's steps) holds `AppModel` as a composition point.
- **Live state handed down is read through a closure in the child's body**
  (`ServerControl.phase`), never a copy a parent might not refresh.
- **One way in: explicit.** `let model`, `@Bindable` only where `$model.` binds; never the
  environment (`ViewPlumbingPolicyTests`). `PageModelPolicyTests` counts a handed-in child.

→ [app.md § Views take what they read](../../docs/agents/app.md#views-take-what-they-read)

## The server starts from the delegate, because a window is not guaranteed

- `AppDelegate.applicationDidFinishLaunching` owns startup; `AppModel.beginStart` owns the
  attempt, and `start` is private, so no Start button, wizard or `restart` can begin a second
  attempt beside one in flight. A `Window` scene does not always open (`--headless --set k=v`
  leaves AppKit a leftover argument and no window), and a `.task` belongs to its view, which
  any user can close mid-start. `LaunchStartupOwnershipTests` refuses a scene that starts the
  server.
- **A copy run from a disk image or a translocated path offers to move itself first**, in
  `startOrHandOver`, after the hand-over to the launch agent and before `beginStart`, so a
  copy that moves has taken no lock. Whether to ask and the words are
  `MoveToApplicationsOffer`; the copy is `ApplicationMover`, tested in temporary folders.
- **A quit asks `model.shutdownTarget`.** The model's own `server` is private and nil until
  every service is up; `ShutdownTarget` holds the composition from the moment they begin.
  `ShutdownTargetTests`.

→ [app.md § The server starts from the delegate](../../docs/agents/app.md#the-server-starts-from-the-delegate-because-a-window-is-not-guaranteed)

## There are two page shapes, and the difference is whether the content scrolls itself

- Nearly every page is a `SettingsPage`: a scroll view over cards. A page built around a
  `Table` is a `TablePage`, the same `PageFrame` without the scroll view; a table inside a
  scroll view has no height of its own.
- **Every page is one width, `maximumPageWidth`**, and neither shape takes one of its own:
  two widths put the centered column at two x positions, and the content steps sideways as
  the selection moves.
- **A page opens with one line, not a card of paragraphs**: `PageIntro`, with the
  paragraphs behind its info button. Never `fixedSize(vertical:)` on text over a
  `TablePage`.
- **`TablePage` paints the window background, and that is not decoration**: without it the
  detail column is a transparent hole, the card's fill sits over the desktop and the sidebar
  samples the desktop through it.
- **Glass is for what floats over content; content sits on `contentSurface`**
  (`ContentSurface.swift`). Every card is a `ContentCard`; a section, tile, field or results
  box takes `contentSurface`. The app's glass is the system's toolbar and sidebar, and
  `prominentGlassButton` for a button on the sidebar or the bare window. **No bar floats
  over a scrolling page**: a page's sections are sidebar rows and its actions are toolbar
  items (`LogsView`).

→ [app.md § There are two page shapes](../../docs/agents/app.md#there-are-two-page-shapes-and-the-difference-is-whether-the-content-scrolls-itself)

## The Contacts page reads a page at a time, and the database does the work

- Search, sort, filtering and counting are SQL (`ContactIndex.search`); the page holds one
  page of contacts. The search waits for typing to pause (`SearchDraft`, drawn by
  `PausedSearchField`); the card is `PagedTableCard`, shared with the Audit Log.
- Sorting belongs to the query; the total comes from the SAME read as the rows; and
  `PageCursor.clamp` runs on every change of total, because the set can shrink to one page
  while the `Pager` is off screen.
- The page is the ONLY caller passing `including: .all`: a switch you cannot see is a
  switch you cannot undo.
- **Delete Client Contacts removes `.local` rows only** (`ContactIndex.removeClientContacts`),
  and the pictures those contacts uploaded, behind a confirmation naming the count. The address book (iCloud, Google, On this Mac) is
  all `.macOS` and is never a candidate; Refresh can re-read it, nothing can re-read a client.

→ [app.md § The Contacts page reads a page at a time](../../docs/agents/app.md#the-contacts-page-reads-a-page-at-a-time-and-the-database-does-the-work)

## ntfy is an integration, and "event sink" is not the same as "notification"

- ntfy is `BuiltInManifests.ntfy` + `NtfyDeliveryService`, configured by manifest fields in its
  own namespace. Its four old core keys are `isInternal`, read only by
  `NtfySettingsAdoption.run` (once, moving them across) and the in-use check; the
  declarations stay so no stored value is stranded.
- **ntfy ships switched OFF** (`BuiltInManifests.disabledByDefault`), seeded into
  `disabled_services` once rather than folded into `ServiceEnablement.isEnabled`; the seed
  skips an install already using it.
- `FieldKind.eventSubscription` exists because a `multiSelect` cannot express `*`.
- **The Notifications tab is `NotificationDeliverySection`**, listing what
  `NotificationDeliveryRouting` names (push and ntfy), not `manifests(in: .eventSink)`, which
  would put webhooks on a page about notifications.

→ [app.md § ntfy is an integration](../../docs/agents/app.md#ntfy-is-an-integration-and-event-sink-is-not-the-same-as-notification)

## The devices page is Firebase's, and it shows push registrations

- Two device lists share nothing: `BBAppStore`'s `device` table (one row per FCM token, from
  `POST /api/v1/device`) and `BBAuth`'s `EnrolledDevice` registry (token-auth enrollment). The
  page is `FirebaseDevicesView`, a sub-page of `FirebaseDetail`, drawn only once there is a
  service account, because a token is issued BY a project.
- The list is FOLLOWED, not re-read on a timer (`TableVersionsModel`);
  `Tests/BBInterfacesTests/PushDeviceStreamTests` pins that a registration and a removal each
  reach a follower. The enrollment list has no screen; `TokenAuthService.devices()` says why.

→ [app.md § The devices page is Firebase's](../../docs/agents/app.md#the-devices-page-is-firebases-and-it-shows-push-registrations)

## Who opened the app decides what the app does to its own window

- macOS cannot tell a login from a double-click, so the launch agent says: its plist passes
  `LaunchAgentContract.automaticLaunchArgument`, `LaunchOptions.wasLaunchedAutomatically` reads
  it back (unless a person's copy handed over: `LaunchAgentContract.consumePersonHandover`), and
  `AppBehaviorPolicy` decides (`startDelay(_:isUnattended:)`,
  `shouldStartMinimized(configured:isUnattended:isHeadless:isAwaitingSetup:)`). A launch
  without the argument is a person. `isAwaitingSetup` is not optional: both setup sheets are
  modal on the main window.
- **The window minimizes as soon as that can be answered, and comes back if it was wrong.**
  `AppModel.decideStartMinimized` runs after the migration gate;
  `AppBehaviorPolicy.mainWindowNeedsPerson` and `AppModel.reconcileMainWindow` (from the
  phase's `didSet` and both sheet models' `onPresentationChanged`, never a view) restore it;
  `StartMinimizedWindow` holds what the path has done so a window the person minimized stays
  minimized. Locking the screen and opening FindMy stay in `applyStartupBehavior`, after
  `.running`, because neither can be undone.
- `StartupStage` names each step of a start, and `ServiceStateModel` is attached BEFORE
  `built.start()` so the service in flight is named too.

→ [app.md § Who opened the app decides](../../docs/agents/app.md#who-opened-the-app-decides-what-the-app-does-to-its-own-window)

## Live state is followed, never polled

- **Every follow is a child model's**, on its own `OwnedTask`, its followed values
  `private(set)`, attached through the one list: `model.serviceState` (`ServiceStateModel`:
  each service's health, the Private API runtime's state, the client address),
  `model.tools` (`ToolsModel`: every program's status, and the tool buttons),
  `model.accessControl` (`AccessControlModel`), `model.tableVersions` (`TableVersionsModel`:
  the device, audit and contact counters), `model.mcpClients` (`MCPClientsModel`: the access-token
  table's counter and the endpoint's newest refusal), `model.webhooks`, `model.metrics`, `model.logs`. A table a
  page reads itself is COUNTED, through `TableChangeCounter`. `AppModel`'s one follow is the
  Dock settings, stopped by its own entry on the list.
- **A stop waits for what it stops.** A child model's `detach` `await`s its `OwnedTask`'s
  `stop()` before it clears. `OwnedTaskPolicyTests` refuses a `detach` that only cancels.
- **A view never polls and never subscribes on its own.** No `.task`/`.onDisappear` pairs with
  counters, no timers. The log page reads `logs.lines`, which `LogsModel` follows from
  `FileSink.follow(tail:)` while the page is showing; lines arrive as `LogLine` carrying their
  level, never parsed from text. **The tail is published by a throttle, never a debounce**: at
  most once per `LogsModel.publishInterval`, and no line later than that, because a busy
  server never pauses for a debounce to fire (`LogsModelTests`).
- Which services are on is `IntegrationsModel` (its `refresh` is private); settings are
  `SettingsModel`, read as `model.settings.version(of: keys)` or `version(inNamespace:)`, keyed
  into a `.task(id:)`. Read a version only for keys the view follows: reading is subscribing.
- **If something moves on the server without a stream, add the stream on the server**
  (`ServiceRegistry.healthChanges()`, `PrivateAPIRuntime.states()`,
  `PrivateAPIRuntimeProviding.privateAPIRuntimeChanges()`, `WebhookDeliveryTracker.changes()`,
  `AccessControlService.changes()`, `AppDatabase.observe` are the pattern). Do not add a timer,
  and do not re-read and compare on some other stream's schedule. A value that lapses on the
  clock is the server's to announce (`AccessControlService.scheduleExpiry`).

→ [app.md § Live state is followed, never polled](../../docs/agents/app.md#live-state-is-followed-never-polled)

## A read that can fail shows that it failed

- A page whose content IS a server read composes a `ScreenModel` (`ScreenModel.swift`) and
  switches on its state. When `try?` is allowed is the root `AGENTS.md` rule ("A `try?` says
  where the failure goes"), and the comment beside one names which case it is.
- **A read is keyed on the server phase, never a bare `.task`.** A page with a `ScreenModel`
  writes `.reloads(screen, following: model)`, adding `alsoOn:` for rows written by something
  other than the page; a page with its own read writes `.task(id: model.phase.isRunning)`.
  `ScreenReloadPolicyTests` refuses the bare form.

→ [app.md § A read that can fail shows that it failed](../../docs/agents/app.md#a-read-that-can-fail-shows-that-it-failed)

## Home is a dashboard, and every summary on it is decided off the view

- What a card SAYS is `HomeDashboard`, tested in `HomeDashboardTests`. Live numbers arrive
  from `ServerMetrics` on the server; Home keeps no clock. One stream lands on three
  properties of `MetricsModel` moving at three rates (`snapshot`, `ring`,
  `newMessageMinute`); a section reads the slowest one that answers its question. Longer
  history is `model.monitoring`.
- **Two depths, and Basic is the default** (`HomeModel.Detail`, persisted as
  `Settings.homeDetail`); Advanced sections read `chat.db` only while on screen.
- **Basic is `HomeStatusHeader` over `MasonryColumns`.** The header is ONE card: the
  headline (`HomeDashboard.headline(phase:stage:uptime:)`), the status cells and
  `HomeConnectionSummary`; a new at-a-glance answer is a cell there, never a tile beside it.
  A summary card goes in the columns, which keep each card its own height
  (`MasonryArrangement`); a figure is a `HomeFigure`, label left and value right.
- **A Swift Charts chart costs a large block of graphics memory each time it is drawn
  again**: when its data or SIZE changes, or a neighbor pushes it along; not when a
  neighbor merely changes, and not on scroll. Basic's cards change width with the window,
  so Basic draws none: a small series there is shapes (`HomeFailedSignInsBars`,
  `HomeDashboard.bars`). Advanced pays it while on screen. A
  figure that moves on every sample is not drawn live; a relative age goes through
  `HomeDashboard.relative`, the app's ONE relative age, which `SharedComponentPolicyTests`
  enforces module-wide. A `ProgressView()` spinner is exempt: it is its own layer.
- **Nothing in a body reads `.now`.** Clock readings go through `HomeDashboard.minute`,
  placeholders are built once (`Glance.sample`, `HomeActivity.sample`,
  `HomeServerHistory.sample`), and every chart is its own `Equatable` view under
  `.equatable()`.
- **What Home has read lives on `HomeModel`, not in `@State`, and its reads go through
  `HomeReads`**, the doors it needs, handed over once the server is up; it holds no
  `AppModel`. **A visit reads only what is stale**: per card (`Glance.Card`, `Visit.key(for:)`, `ReadFreshness`,
  `HomeModel.maximumAge`), through `ScreenModel.reload(for:unlessFresherThan:)`. The age is
  measured when the person arrives, never on a schedule. `ScreenModelTests`,
  `ReadFreshnessTests`.
- **A first read is a skeleton of the card, and each card reveals on its own**
  (`Skeleton`, `Glance.hasArrived`). A failed read draws `-`; a Refresh never re-skeletons a
  value on screen. Placeholders live on the data types and take `now`; `HomePlaceholderTests`
  pins that the skeleton is the loaded height. Charts take `chartFrame(height:)`.

→ [app.md § Home is a dashboard](../../docs/agents/app.md#home-is-a-dashboard-and-every-summary-on-it-is-decided-off-the-view)

## Views

Each rule names the component or the decision type, and the test that holds it. The reasons,
the measurements and what each shape replaced are in
[app.md § Views](../../docs/agents/app.md#views).

- **No `AnyView`.** A slot takes a generic parameter with a `@ViewBuilder` initializer and an
  `EmptyView` default (`SettingsSection(_:subtitle:content:trailing:)` in `SettingsLayout.swift`).
- **Rows are identified by the model's id, never by offset.** No `ForEach(…, id: \.offset)`;
  a notice's fixed paragraphs (`NoticeCard`) are the one exception, and say why in place.
- **A selection that has to span rows is one text view**: the log viewer is `LogTextView`, one
  `NSTextView`, edited through `LogDocumentUpdate` rather than rebuilt.
- **A bespoke settings control is a `CustomSettingControl` case**, switched exhaustively in
  `SettingCustomControl`; `CustomSettingControlTests` holds the cases and the registry together.
- **A settings tab is a list of `SettingsBlock`s** (`SettingsTab.blocks`): generated sections
  and bespoke `SettingsPanel`s in drawing order, switched exhaustively once by `SettingsView`.
  Placing a panel is a line in `SettingsTabs.swift`, never a `settingsTab ==` on the view;
  `SettingsTabTests` proves each panel is placed exactly once.
- **A generated control is a `FieldControl`** (`Policy/FieldControl.swift`), mapped from both
  `SettingPresentation.Control` and `FieldKind` and drawn by one `FieldControlView`
  (`SettingControls.swift`), so a kind is added once and looks the same on a settings row and
  a service form; a path is a text field with Choose… on both. `FieldControlTests`.
- **A row whose switch is off is grayed out by its declaration** (`SettingPresentation.requires`),
  FOLLOWING that key through `model.settings.version(of:)`; `Settings.blockingRequirement`
  names the outermost switch that is off.
- **A setting drawn by a bespoke screen is marked `isInternal`, and the screen declares its
  list off the view** (`HTTPSettingsPanel`, `HTTPSettingsPanelTests`); its rows are `SettingRow`.
- **What the Start button does and says is `ServerPhase.primaryAction`**, a title per
  placement, done by `AppModel.performPrimaryAction`; `RootView`, the menu bar and
  `ServerStoppedNotice` all ask it. The sidebar's is prominent only when
  `ServerPrimaryAction.isProminent`: Stop is a plain button. `PresentationRulesTests`.
- **The window title is the page, and the toolbar is the page's.** `BrandHeader` names the
  product; anything that is the same on every page goes in ONE toolbar item
  (`CommunityLinks`) or a menu, not a button each.
- **Motion is `Motion.swift`'s, never a `withAnimation` at a call site**: `arrives(as:)`
  for a page or tab, `rollsFigure` for a figure, `ChangingSymbol` for a state's symbol;
  each reads Reduce Motion. **Animate with layers, never with a redraw**: opacity, scale,
  position, a transition between two views, rolling digits and a symbol's bounce are free;
  a symbol morph, an opacity content transition, a canvas view and a drawing group each cost
  a large block of graphics memory per run. A hover highlight is `rowHover()`, unanimated.
- **A row that names a kind of thing draws an `IconTile`**, colored by `IconHue` (a
  service's category, never its state; no hue is a `StatusTone`'s color) and neutral when
  the thing is off. `IconHueTests`. The accent color stays the system's (`Branding.tint`
  says why).
- **A sidebar row's heading is `Destination.group`**, and
  `SidebarDestinations.sections(visible:)` groups without reordering, so ⌘1 to ⌘9 still
  count down the rows. `SidebarDestinationsTests`.
- **Settings' tabs are sidebar rows under Settings, there while Settings is in front**
  (`SidebarDestinations.items(in:selection:)`, `SidebarItem`); the page draws no tab
  selector. They follow the selection, never a disclosure, and in Settings the selected row
  is the tab. The sidebar's two strips are bars the list scrolls under, not bare insets.
- **A state's color is a `StatusTone` (`StatusTone.swift`)**: `.informational`, `.good`,
  `.attention`, `.problem`. The rule that answers with one lives off the view
  (`ServerPhase.tone`, `AuditRowSummary.tone`). `SharedComponentPolicyTests` refuses `.red`,
  `.orange`, `.green` and `.yellow` under `Views/` outside a chart.
- **A symbol over an explanation is `NoticeCard`**, its color a `StatusTone`,
  `.informational` by default; `NoticeBody` where the caller owns the container.
- **Shared views live in `Views/Components/`**, one per file and named for the view, measured
  in `SettingsMetrics.swift`. List that folder before drawing a card, a capsule, a notice, a
  copyable value, a picker or an empty state: the set is the folder, not a list here.
- **A service's status line is `ServiceStatusLine`**, its words `ServiceStatusSummary`'s.
- **A row that names an integration is `ManifestRow`**; the caller owns what pressing it does.
- **A file drop target is `DropZone`, and it always has a Choose button**; a whole page that
  accepts drops uses `acceptsFileDrop`. `SharedComponentPolicyTests` refuses `isProblem`, a
  `chevron.right` image and `.onDrop(` outside the component that owns each.
- **A card that opens with a headline is `TitledCard`**, spaced by
  `SettingsMetrics.cardStackSpacing`.
- **A failure said in one line is `ErrorLine`**; what a one-off button did is an
  `ActionOutcome` drawn by `ActionOutcomeLine`; a settings row's note is `SettingsFootnote`.
- **The address a person types into a client is `ServerAddressRow`**; `ClientAddress.forThisMac`
  is only for a request made from this Mac.
- **Rows divided by a line are `DividedForEach`; a tick box over a set is
  `Binding(contains:in:)`.**
- **A section with nothing in it says so with `SectionEmptyText`**; a whole empty page is a
  `ContentUnavailableView` or the `ListPage` empty slot. `SharedComponentPolicyTests` refuses a
  hand-written `Text("No …")` elsewhere under `Views/`.
- **A measurement is a token from `SettingsMetrics.swift`** (`cardCornerRadius`,
  `tileCornerRadius`, `fieldCornerRadius`, `rowCornerRadius`, `iconColumnWidth`,
  `cardStackSpacing`); a one-off geometry is a named constant in its control's file.
  `DesignTokenPolicyTests`.
- **A copy to the clipboard is `Pasteboard.copy(_:)`.** `SharedComponentPolicyTests` refuses
  `NSPasteboard` anywhere else.
- **A case is identity; its title is a computed property** (`Destination`, `SettingsTab`,
  `SettingSection`, `ScheduleRecurrence`, `LogLevelFilter`, `ScheduleDraft.Recipient`). A
  status read off a record goes through its enum (`ScheduledMessageStatus(rawValue:)`); a
  wire value lives on its own property with a comment naming the contract
  (`Repeats.intervalType`). `SettingsTabTests` proves every section is placed exactly once.
- **A destructive action confirms when it destroys something a person made; it is one click
  when it undoes the server's own bookkeeping.** While a mutation is in flight the button is
  disabled (`screen.isPerforming`).
- **A switch shows its new position while the write is in flight**:
  `Binding.optimistic(current, pending:, write:)` (`OptimisticWrite.swift`), with `asksFirst:`
  for one that confirms. Text fields are the exception: a rejected password must not look saved.
- **A dialog presented over an optional is `.isPresent($optional)`** (`Binding+Presence.swift`).
  `ViewPlumbingPolicyTests` refuses a hand-built presence binding.
- **A sheet is `SheetScaffold`**, with `SheetCancel` and `scrollsContent:` as parameters; a
  service's form in a sheet is `ConfigureSheet`. **Sheets declare a `SheetSize`, never a fixed
  one** (`SheetScaffold(size:)`, `.sheetFrame(_:)`); the main window's minimum height is the
  tallest sheet's.
- **A labeled control is a `SettingsRow`, in a sheet as on a page**, and the row says nothing
  about widths: it measures its control and gives the explanation the rest
  (`SettingsRowWidths`). `SettingsWideRow` is for a control that needs the full width.
- **⌘, opens Settings and ⌘1 to ⌘9 walk the sidebar** (`NavigationMenuItem`); a menu item that
  navigates opens the main window first.
- **An empty state is not shown while the read is still running.** `ScreenState` keeps `idle`
  and `loading` apart; a list page hands its screen to `ListPage`; a dashboard card is a
  `Skeleton`, one view, never pulsing. `ScreenLoadingStatePolicyTests`.
- **The branching that decides which state to draw is CLOSED**: decide off the view and
  `switch` on it (`SubscriptionPolicy.Page`, `ListPagePolicy.state`). An `else if` chain with
  no `else` renders nothing in the state it forgot, and takes its `.reloads` task with it.
- **A page does not write its own "server not running" state.** `ServerStoppedNotice`, with
  its words from `ServerAvailability.swift`; `FeatureDisabledNotice` is the sibling for a
  switched-off feature, with a required placement. `ServerStoppedNoticeTests`.
- **A control a person can press has a name.** A label containing text (`Button("Remove")`,
  `Label("Refresh", systemImage:)`) is accessible by construction. A label that is only an
  image is not: it renders correctly, it has a tooltip, and to VoiceOver it is an unnamed
  button, which a tooltip cannot fix because it needs a pointer. Add `.accessibilityLabel`
  naming the ACTION. `AccessibilityPolicyTests` fails the build otherwise. Two related habits
  that no test can check: a row of `Text`s that describes one thing takes
  `.accessibilityElement(children: .combine)` so it is one stop rather than five, and a
  decorative symbol beside text that already says the same thing takes
  `.accessibilityHidden(true)`.
- **A count and its noun go through `Int.counted(_:)`.**
- **A footnote's identity is its `Kind`, not its text** (`SettingsFootnote`).
- **One field's lifecycle is a `FieldEditor`** (`Models/FieldEditor.swift`), for a settings
  row and a service form field alike: read, reveal, forget, save, keep a draft, the tick.
  Never a second copy on a view. `FieldEditorTests` asserts each rule through both doors.
- **A secret is read when somebody asks for it, never when the screen appears.** A
  `FieldEditor` asks `model.settings.presence(…)` and both screens draw `SecretField`, whose
  eye LOADS through `FieldEditor.reveal` and whose hiding calls `FieldEditor.forget`;
  `SecretFieldPolicy` decides its words. "The Keychain refused" is asked for (`model.settings.isUnreadable(_:)`), never
  inferred from an empty read.
- **Nothing writes a setting on the way out.** A row leaving with an edit keeps it
  (`model.settings.keepDraft(_:typedOver:for:)`); a sheet's Done commits before it closes
  (`ServiceFormView.commitRequest`). `ViewPlumbingPolicyTests` refuses a commit or write in
  `.onDisappear`.
- **A service's form is built from the settings row's controls (`FieldControlView`)** and
  follows its namespace (`version(inNamespace:)`, typed by `ServiceIdentifier`); a number outside its range is refused under
  the field (`ServiceFormLayout.rangeFailure`), never clamped.
- **A preference written from a `didSet` goes through a `PreferenceWriter`**, one write at a
  time; a read-modify-write over a shared list (`IntegrationsModel.toggle`) starts from what
  the switches already say. So does any state a model pushes to the server per change
  (`PermissionsModel`'s watching flag), and its `detach()` awaits `settled()`.

## Setup asks for what is missing, and only that

- **The password is kept, not re-asked.** `OnboardingSession.hasStoredPassword` asks
  `model.settings.secret` for `isEmpty`, deliberately not `presence(ofSecretKey:)`: a secret
  stored as the empty string is present and lets nobody in.
- **Contacts is asked for when somebody presses its button**; setup finishing with it
  unanswered raises the notice (`RunningServer.setupFinished`).
- **A connection method with no program blocks, with a tick box**, acknowledged rather than
  hard-blocked; `OnboardingAnchor.requiredProgram` is where the view scrolls.
- **What a connection method still needs is one answer, `ConnectionMethodNeeds`**, through
  `model.connectionNeeds(of:)`, drawn once by `ConnectionMethodSteps`.
  `SharedComponentPolicyTests` refuses a view reading the steps or `tools.first` itself.
- **Nothing on the connection step is a dead button**: with no server the method chooser is a
  `ServerStoppedNotice`.
- **A step that opens with its own heading says so** (`OnboardingStep.drawsOwnHeading`), and
  the shell draws none above it. The welcome is the one.

→ [app.md § Setup asks for what is missing](../../docs/agents/app.md#setup-asks-for-what-is-missing-and-only-that)

## The reference window is the only page in this app that can ask for a request

`APIDocsView` embeds Scalar with `connect-src 'none'`; the client's `customFetch` posts to
`APIDocsRelay` over a script-message port and the APP makes the call, under `APIDocsRelayPolicy`.
Anything else that renders remote-ish content goes through the same shape.
→ [app.md § The reference window](../../docs/agents/app.md#the-reference-window-is-the-only-page-in-this-app-that-can-ask-for-a-request)

## Manifests come from the catalog

Every manifest lookup goes through `IntegrationCatalog` (`manifest(_:)`, `connectionMethods`,
`manifests(in:)`, `manifestDeclaring(tool:)`), which reads the built-in list on ONE private
line. A glyph is `manifest.symbol`. `IntegrationCatalogTests` refuses a second lookup.
→ [app.md § Manifests come from the catalog](../../docs/agents/app.md#manifests-come-from-the-catalog)

## Being listed and having a switch are two questions

`isUserManageable` answers the second; `IntegrationCatalog.isListed` is that or having a
`settingControl`, and a service with one draws that setting's `SettingRow` instead of a switch.
`BuiltInManifests.alwaysOn` keeps `disabled_services` from being a second state by hand;
`IntegrationsListingTests` holds the two lists together. What a service is doing is
`model.statusLine(for:)`, one door for the row and the page; a grant does not need Try Again
(see "How a grant reaches a service" in
[`architecture.md`](../../docs/agents/architecture.md)).
→ [app.md § Being listed and having a switch](../../docs/agents/app.md#being-listed-and-having-a-switch-are-two-questions)

## Policy lives off the view

- **The folders are roles.** The root is the shell (the app, `AppModel`, `RootView`,
  `ServerAccess.swift`, the factory, the attachment list, termination, launch options,
  `OperatorAttribution.swift`); `Models/` is state with a lifetime, and `PageModels`;
  `Observation/` what is followed from the server; `Policy/` the decisions, `ServerPhase`
  and `StartupStage` and `APIDocsRelay.swift` among them; `Navigation/` where the window can
  go (`Destination`, `Route`, the settings tabs); `Support/` the binding, pasteboard,
  `BuiltOnce` and view-door helpers; `Views/` the views. A new decision goes in `Policy/`.
- **Two targets**: a SwiftUI-free file naming no `AppModel` or root is `BlueBubblesAppCore`'s.

Touching a SwiftUI `View` type from a test process traps, so a decision that deserves a test
cannot live on the view that uses it. Decisions are enums and structs (`IntegrationCatalog`,
`ConnectionMethodNeeds`, `AppBehaviorPolicy`, `ScheduleDraft`, `SettingRowState`,
`ListPagePolicy`, `SecretFieldPolicy`, `OptimisticWrite` and the rest; the list is in app.md).
If you find yourself writing a `static func` on a view that decides something, move it.

- **Three shapes hide a decision from a test**: a `private func` on the view; a type NESTED
  in a view (`LogLevelFilter` once sat inside `LogsView`); and a rule that MUTATES `@State`
  rather than answering (`ChatPickerNavigation.selection(movedBy:in:from:)` returns the
  answer and the view writes it).
- **A rule that reads the clock takes `now` as a parameter** (`BlockedClientSummary`,
  `ScheduledMessageRow.when`).
- **A note value that is a `View` carries main-actor isolation with it**; `SettingRowStateTests`
  and `ServiceFormLayoutTests` are `@MainActor` for that reason alone. The answer to a rule
  constrained by this is a plain note value, never `@MainActor` on the rule.

→ [app.md § Policy lives off the view](../../docs/agents/app.md#policy-lives-off-the-view)

## Where do I add…?

| To add | Go to |
|---|---|
| A page in the app | `Sources/BlueBubblesApp/Views/`: reach state through `AppModel` and its facades, never `AppContext`; live state is followed from the server's streams, never polled; a read that can fail goes through `ScreenModel`; manifests come from `IntegrationCatalog`. The rules and their tests are the rest of this file |
| A page in the app that is built around a `Table` | `TablePage` (`Views/Components/SettingsLayout.swift`), never `SettingsPage`. `SettingsPage` is a `ScrollView`, and a `Table` inside one has no height of its own: it loses its own scrolling and the row recycling that makes a long list cheap. Both wrap the same `PageFrame`, so the centered column is identical either way. `TablePage` also paints the window background, which the scroll view was silently providing everywhere else — without it the detail column is a transparent hole: the card's fill sits over the desktop, and the SIDEBAR beside it samples the desktop through it |
| What a page shows when the server is not running | `ServerStoppedNotice` (`Sources/BlueBubblesApp/Views/`) with a `placement:` (`.page`, `.section` or `.card`) and the `purpose:` as the tail of "Start the server to …". It carries the Start button; a hand-written "Server not running" fails `ServerStoppedNoticeTests` |
| An address or identifier a user will copy | `CopyableValue` (`Sources/BlueBubblesApp/Views/`), never a `Text` beside a hand-written `NSPasteboard` button. Pass the empty string for "no value yet" and say which kind of nothing it is in `placeholder:`. Several lines to paste (a command, a block of configuration) are a `CopyableSnippet`, which shows the text whole. A value that is a secret is shown and copied and nothing else: the file that holds it names no logger (`MCPTokenSecrecyPolicyTests`) |
| A setup (onboarding) step | `Sources/BlueBubblesApp/Onboarding/OnboardingFlow.swift`: a case in `OnboardingStep.ID`, an entry in `OnboardingCatalog.steps` with its `isIncluded` rule and `gate`, and a view case in `Views/Onboarding/OnboardingSteps.swift` (the switch is exhaustive). Build the view from the settings screens that already exist; never a second copy of a control |

## Tests that will catch you

A suite is named for the type it tests (`ScheduleDraft`, `ScheduleDraftTests`). It lives in
`Tests/BlueBubblesAppCoreTests/` when it needs only the core, and in `Tests/BlueBubblesAppTests/`
otherwise; `CompositionTests` does not link this target. The scans that read this module's
source are in `Tests/SourcePolicyTests/`, and a failing one names its rule and its fix.
`python3 Tools/package-graph/affected-tests.py --run` runs what a change can reach.
