# Decisions: services, connection methods and unattended running

Why services declare what they do, how connection methods recover, how external tools arrive,
and how the server comes back on a Mac nobody is watching. The service model itself is
[`architecture.md`](../architecture.md); the job of adding one is the `add-a-service` skill.

The index, and how a superseded decision is marked, is [`decisions.md`](../decisions.md).

## Services, connection methods and the tools they run

**External binaries are declared, never fetched by hand.** ngrok, cloudflared, zrok and Tailscale
contain no downloading code; each declares a `ManagedToolDescriptor` and asks `AppContext.tools`
for a path. Tailscale's comes from MacPorts' package server, because Tailscale ships no
standalone macOS daemon: a third `ToolSource`, read without `port`, whose Ed25519 signature on
each archive is checked against a key this application ships and so stands in for the
Developer ID signature MacPorts' builders do not apply (see
[below](#tailscale-comes-from-macports-not-homebrew)).
A downloader compiled into a service is a capability a plugin could never have, and built-ins and
third-party services are meant to be the same kind of thing. Four rules the code enforces:

- **Install the *recommended* version, not the newest.** A newer vendor build is shown, never
  pushed, never notified about. The only notification is the recommendation itself moving,
  because that means somebody tested it.
- **Never update a tool automatically.** The tool is usually the tunnel; the tunnel is the only
  route to the machine; the user is not at the machine. Check, report, offer.
- **Verify before adopting.** Checksum where published, Developer ID signature where the vendor
  signs, pin the team after first install. The `current` symlink moves last.
- **Keep the offline path.** A user configuring a tunnel frequently has no working connection:
  that is often why.

**A daemon never outlives the server unnoticed.** macOS cannot tie a child's life to its
parent's. `Process` starts the child as the leader of a process group of its own (measured, and
pinned by a test), which is what lets `DaemonProcess.stop` end the daemon's children with it, but
nothing signals that group when the server dies without stopping it. Every spawn is therefore written to `DaemonLedger`
(`daemons.json` under Application Support) with its pid and executable, and forgotten when it
stops; the next start terminates anything still alive from a previous process, and the quit
path SIGTERMs whatever the shutdown deadline abandoned. Before a signal is sent the pid is
checked against the recorded executable: a pid is reused, an entry is not. Measured before
this existed: sixteen orphaned `cloudflared` processes after a day of relaunches, each holding
a quick tunnel to a server that was gone.

**A connection method may still be coming up when `start()` returns, and may wait on a person
without failing.** Tailscale has to be signed in, and serving over HTTPS or Funnel needs a
feature the tailnet's owner switches on once; each can be pending on somebody who is not at
the Mac. The provider throws `ProxyError.pending`, which `TunnelSupervisor` treats as "not
yet" rather than "failed", and carries on in the background with the daemon UP, because
restarting it would invalidate the very sign-in link the person was just sent, and because the
registry starts services one after another, so a `connect()` that waits a minute for a browser
holds every service behind it. What the person has to do reaches the service through
`ProxyObserver.attentionRequired`, a generic event carrying a title, a body, a link and a key,
which `ProxyService` turns into one alert the same way for every connection method, so a
third-party tunnel with a browser sign-in can say it too. Nothing retries a tunnel that is waiting, and the health report carries the reason.
The notice is an alert keyed under `ProxyAttentionAlerts.dedupeKeyPrefix(for:)`, which is what
lets the method's own integrations page show it beside the form, and it is WITHDRAWN: through
`AlertCenter.dismiss(dedupeKeyPrefix:)`, which the drawer follows via `dismissals()`, when the
next step arrives, when the address is published, or when the service stops. A sign-in link
that stays on screen after the sign-in is an instruction to do it again, so read is not enough.

**A connection method whose provider is down keeps trying; one that is misconfigured does
not.** `makeProvider` answers with a `ProxyStart` that says whose fault a refusal is. A
missing token or file waits for the person, because the edit that fixes it restarts the
service and a retry would only repeat the notice. A missing program waits too, but is
FOLLOWED: installing one writes no setting, so nothing would restart the method, and the
notice says it starts on its own. An outage on the provider's end (zrok's
API unreachable, a tunnel that cannot connect) is retried by `ProxyService` itself, fast and
then every five minutes for as long as the method is selected, the pace a running tunnel
already keeps when its daemon will not stay up. The registry's restart budget is not used for
it because it ends after about eleven minutes, and an outage longer than that left the server
unreachable until somebody restarted it.

**A service declares the capabilities it uses, not the container that holds them.** Every
service used to take `AppContext` (roughly thirty members spanning storage, domain, delivery
and cross-cutting concerns) in order to touch a median of four. The handlers had solved this
already, taking `some AlertProviding & InterfaceProviding & UploadStoring`, so the two halves
of the same application disagreed about what a dependency was. The signature is the whole
point: `any ScopedSettingsProviding` says what the service needs, cannot be constructed without
saying it, and can be exercised by a test that stands up one struct rather than two databases
and a registry.

What made it awkward was one constraint rather than a principle. `ServiceRegistry<Host>` is
generic over a single host and `register(_:)` required `S.Host == Host`, so narrowing a
service made it unregisterable. `register(_:from:)` takes a projection instead: `{ $0 }` at
the call site, which keeps the compiler checking that the host can supply what the service
asked for, and moves the error to the wiring where it is actionable. Every service declares a
Host; none takes `AppContext`, and the protocol that used to hand one over is deleted.

Two shapes, and the choice between them is what the members ARE rather than how many.
Independent things a service happens to need compose as capabilities: `any
ScopedSettingsProviding & ToolProviding`. One job's worth of plumbing gets a purpose-built host struct the root
projects into: `HTTPService` needs twelve members that are, between them, everything required
to stand up the listener, and a protocol naming all eleven would have been `AppContext` under
another name. `HTTPServiceHost` names the job, and the service is now constructible in a test
from eleven values instead of from a whole server.

The direction nobody had described is the return path. Three services CONSTRUCT something
while they run and hand it to the container: the contacts ingestor, the push service, the
Private API client, which makes `AppContext` a late-binding rendezvous point and not only a
dependency container. Those capabilities are internal to `BlueBubblesServerCore` deliberately:
a handler that could publish a Private API client, or withdraw the live one, would be a bug
that compiles. Width is now diagnostic rather than hidden: `PushDeliveryService` needs nine
capabilities, and that list is the evidence it is doing four jobs, which "takes `AppContext`"
never was.

**Every service declares every setting it touches, and there is no trusted tier.** The scope
check used to be waived for built-ins, on the reasoning that a service compiled into this
binary can open `app.db` directly so containing it would be theater. The reasoning is sound
and the conclusion did not follow. Containment was never what the entitlement list is for:
it is what a PERSON is shown when deciding whether to trust a service, and a service reading
settings it never declared makes that list a description of a different program. The bypass
is gone; a built-in is checked exactly like a plugin, and every core read now goes through
`ScopedSettings`. A service is handed the scope and never the store
(`ScopedSettingsProviding`), because a check a service could step around by holding the store
was a convention rather than a check.

Two things fell out that look like regressions and are not. A setting with no `presentation`
now appears on the permissions list as its raw storage key (`last_fcm_restart` rather than a
sentence) and that is the better outcome: `push` previously left two reads undeclared
*because* they would have rendered raw, which is a list under-reporting what the service does
in order to look tidy. And `getOrDefault` was replaced by `valueOrDefault`/`trySet`, which
return the default but LOG at error level; the old one swallowed an entitlement failure
silently, which is the silent-inertness bug the model exists to end wearing the model's own
clothes.

**A service's own field is a typed handle, and an undeclared read does not compile
(2026-11-27).** Own fields were read by string through `own`/`ownFlag` and parsed at each read,
and four mechanisms kept the strings honest: enum mirrors of every manifest, a test holding
the mirrors to the manifests, a literal-key scan, and a regex scan with hand-kept owner tables.
Each field is now a `ManifestField` on a per-manifest field set, read by key path, so a field
the set lacks is a compile error; the manifest names its set and `ManifestValidator` compares
the set (enumerated by reflection, so there is no list to forget) with the form at launch; the
parse lives in the handle and `ManifestFieldParseTests` pins every stored spelling. The mirrors,
the literal scan and the own-field half of the regex scan are deleted. The core-setting half
stays: a `Setting` has no root type for a key path, so a core read is still checked at the read
and by `ServiceSettingsDeclarationTests`.

The honest limit is unchanged and worth restating: for in-process services this keeps the
manifest truthful, it does not sandbox anything. It becomes a real boundary only for the
out-of-process plugins [the direction](architecture.md#direction-not-commitments) describes. That is precisely why the built-ins have to be right
now: they are the worked examples a plugin author copies, and the rules they exercise today
are the rules that will be load-bearing when untrusted code runs.

**A service's macOS permissions live on its manifest.**
They used to be a protocol requirement (PermissionDependentService, since deleted), which made them the last
thing a service declared outside the manifest, and it could not be shown to a user, because
the UI renders manifests. The protocol is deleted; `Service.requiredPermissions` derives from
`manifest.permissions` the way `id` and `dependencies` already did.

The registry acts on it: a service whose `.required` permission is missing is not started,
and reports itself inactive with the reason (`ServiceRegistry+Lifecycle.swift`). What it is
not is a boundary between services. macOS grants TCC permissions to an application, not to
code within it: once the user gives BlueBubbles Full Disk Access, every line in the process
has it, including a service that never declared it. Saying so plainly is better than implying
a boundary that does not exist. What the declaration is FOR is the decision a user makes
before enabling something, and, when third-party plugins arrive, the approval screen. That
makes accuracy a correctness property beyond the start gate: a manifest that
under-declares is a manifest that lies to the person deciding whether to trust it.

Three details that are load-bearing. `.recommended` is distinct from `.required` because
refusing has a cost worth stating: Contacts off means phone numbers instead of names, not a
service that fails. The `purpose` sentence is mandatory and validated, because the app-wide
catalog can say what Full Disk Access IS but only the service can say which of the things it
allows this one actually does. And `ServicePermission` is a struct, not an enum: permissions
will gain attributes, and a struct absorbs them without breaking exhaustive switches written
against an older version.

### Tailscale comes from MacPorts, not Homebrew

The daemon has to come from a package manager's build, and the two candidates differ in what
they still build. Homebrew's registry has no Intel macOS bottle after 1.102.3 and no Sonoma
bottle for either architecture after the same release, so on Homebrew an Intel Mac can never
take an update and the pin can never move without stranding it. MacPorts builds for macOS 12
and later on both architectures (an Intel build can lag its Apple Silicon one by days, and the
oldest macOS's usually lands first), and signs every archive with a
`signify` key whose public half is compiled into `MacPortsRepository.archiveKeys`. That is a
stronger check than Homebrew's, whose digest arrived from the same registry as the bytes.

Two properties of MacPorts' server shape the code, and both are written into
`MacPortsArchives`: it keeps only the last few versions of a port, so a recommended version
goes stale within weeks and the fallback to the newest is a normal path; and its builders do
not finish together, so "latest" is the newest version with an archive for THIS Mac's
architecture. For the same reason Tailscale is the one pinned tool with no pinned digests: the
signature already rests on something that did not arrive with the download, and a digest pin
would refuse every install the first time MacPorts rebuilt a version.

The Homebrew source was removed rather than kept beside it. Nothing used it, and a `ToolSource`
case is part of the manifest surface, whose every case has to be resolved, validated
and tested; one that nothing exercises is a contract kept for nobody. Git history has it.

## A transient failure must never become a permanent one

Three paths turned a temporary problem into a permanent, silent outage. They were independent
bugs with one shape: something that could only go wrong *once* was treated as terminal, on a
server whose defining property is running unattended on a Mac its owner is away from.

**The HTTP listener died silently.** The run task's `catch` called `BindingSignal.fail`, which
resumes whoever is waiting on the bind — and after `start()` has returned there is nobody
waiting, so the error was assigned to a stored property nothing read again. No log line, no
alert. The process stayed alive with nothing on the port and every client got connection
refused, for ever. `health` did flip to `not listening`, but **nothing polls health on a
headless install**, so the one artifact anyone gets is the log, and the log said nothing.
It now logs at `error` unconditionally and reports through `onUnexpectedExit`, which
`HTTPService` turns into a critical alert.

Reporting is gated on **having bound**, not on a "we asked for this" flag alone. A bind failure
resumes the waiter and ends the run task from the same `catch`, so the two race, and gating on
the flag reported "the listener stopped on its own" for a port that was merely taken — a second,
vaguer notice for a problem `start()` already throws a precise error about.

**A tunnel is retried for as long as its method is selected, by one supervisor.** A tunnel
that gave up after a budget was dead for the rest of the process: network back, nothing trying,
`server_address` still holding a URL that resolved to nothing. So a failure decides the
**interval**, never whether to continue: `ProxyRetryPace`, fast while an outage might be a blip
and then every five minutes, with the person told once when the fast retries are spent and the
notice withdrawn when an address arrives.

Every way a connection method can be down goes through the same `TunnelSupervisor` and the same
pace: a provider refusing, a tunnel that will not connect, a daemon that dies, a session restart
that does not come back. They used to be five retry layers (the registry's restart policy, a
start retry, the daemon's reconnect loop, the session refresh's retry, and a network-return
restart from `NetworkRecoveryService`) that did not know about each other, so the network
return tore down a reconnect already in progress, a replaced program started the method beside
a retry in flight, and two of them raised the "has stopped" notice. Now a provider reports a
drop and does nothing else, the registry never sees a start fail, and a returning network is an
event the supervisor handles: it hastens a method waiting out its pace and leaves one that is
connected or reconnecting alone. `NetworkRecoveryService` reads `ServiceRecovery`, which a
connection method answers `.none`, never `ServiceHealth`, which says "not connected" while the
tunnel reconnects because that is what the row should show.
A replaced program is an event to the supervisor too, never a restart through the registry's
lane: the request would come from the service's own tool watch, and the restart's `stop()`
awaits that watch, so it would wait on itself.

A successful connect does not reset the pace unless the connection then stays up for
`ProxyRetryPace.settledAfter`: a flapping tunnel (cloudflared rate-limited comes up long enough
to announce itself) would otherwise get fresh fast retries per flap, an endless cycle of
announcements.

**One failed Firebase write stranded every sleeping client.** `ServerAddressAnnouncer` recorded
the address as announced *before* attempting the durable write, and `PushService.publish`
swallowed the throw with a log line. So a three-second blip during an ngrok URL rotation meant
every phone that was asleep woke, read a stale `serverUrl`, and never found the server again —
until the next server restart, which on an unattended install may be weeks. `publish` now
returns whether it landed and the announcer retries on a stepped schedule until it does, or
until a newer address supersedes it. Cancellation is the whole superseding mechanism; a
generation counter was tried as a second guard and removed again, because mutating the check
away changed no test.

The socket half deliberately does **not** retry: an event nobody was connected for is gone
either way, and re-emitting `new-server` would tell connected clients the server moved when it
did not.

## Liveness is a different question from health

Supervision covered `start()` and nothing after it: once `start()` returned cleanly a service
was "up" for the life of the process, however dead its own work became. A pump whose stream
ended, or that an error escaped, left the feature silently gone — and `ChangeDetectionService`
was the worst case, logging its own exit at `debug` (below the default level) while `health`
went on reporting `.running`. The symptom is "messages stopped arriving" with nothing in a log
bundle to find.

**Polling `health` is not the fix, and the reason is worth writing down.** Re-entering
supervision on `.failed` was the first suggestion. Acting on anything short of `.failed` is
actively wrong: `SocketService` is `.degraded` whenever no client is connected and
`ProxyService` is `.inactive` when a tunnel is switched off. Both are ordinary Tuesdays, and a
supervisor acting on them would restart a working server all day. `.failed` itself is now
reported (a dead listener, a dropped tunnel, change detection with its pump gone, a service
the registry gave up on), and `NetworkRecoveryService` restarts those when the network
returns; that is a recovery keyed on an event, not a poll.

So `Service.isAlive` is its own question: *is the thing you started still running?* It has a
protocol-extension default of `true`, and a service overrides it when its feature dies with
its own task: change detection, scheduled messages, the search index, contacts, the license
refresh, permissions monitoring, tool updates, network recovery, the audit sweep, and the HTTP
listener. Each holds that work in an `OwnedTask`, which clears its own handle when its body
returns, so `isRunning` is the answer.

**The Private API deliberately does not override it.** Its event pump ends only when the
runtime it reads from is stopped, so a dead pump is not a state it reaches on its own, and a
helper that disconnects is the runtime's to reconnect, reported as `.degraded`. A revival
would stop and start the whole service, which re-injects Messages and FaceTime: a relaunch of
the user's own apps on a timer, to repair something that was not broken. `stop()` waits for
the pump last, after the runtime that feeds it has stopped, so the wait is bounded.

**The cost budget is the reason it is a separate property rather than a richer `health`.** The
poll runs for the life of the server, so a tick is one actor hop per running service reading a
`Task?` for nil: no syscall, no file system, no database, no subprocess, no allocation beyond
the hop. Polling `health` would not have been: `WebhookDeliveryService.health` runs a database
query, so a `health` poll would have put real work on a permanent timer. This server has had two such loops already — a `tailscale` fork
every two minutes and a half-megabyte-stack thread every sixty seconds — and neither was
noticed until an audit went looking. `ServiceLivenessTests` asserts the per-tick read count so
a future change cannot quietly make a tick expensive.

Revival is bounded at three per service, because this path never goes through a `start()` that
threw and so bypasses `RestartPolicy` entirely; without a bound, a service that dies the moment
it starts would be restarted once a minute for ever. A DELIBERATE start, stop or restart clears
the budget; the poll's own revivals go through a private `revive` that does not, or the budget
would refresh itself every time it was spent and bound nothing.

## Unattended means the app with no Dock icon, supervised by a launch agent in its bundle

A headless Mac does not need the CLI, and the CLI having no supervisor is not a gap to fix. The
reasons only line up once they are written down together.

**A launch daemon cannot work at all.** Messages.app requires a GUI session, so no packaging
choice lets a daemon drive it — the same constraint that limits a Mac to one unattended
account, since macOS logs only one user in automatically. A daemon is the only thing that would buy login-free
operation, and it is unavailable. Everything below is therefore a choice between things that
all require the same GUI session.

**launchd is the supervisor, through an agent the bundle ships.** A process cannot restart
itself after it dies, so something else has to. A second app that watches this one is a
process that can itself die, that has to be told a quit from a crash, and whose own login-item
registration Background Task Management can lose. launchd already restarts a job on an
unsuccessful exit and leaves a successful one down, so the plist at
`Contents/Library/LaunchAgents/` (`Packaging/com.BlueBubbles.BlueBubbles-Server.agent.plist`),
registered through `SMAppService.agent(plistName:)`, is the whole policy: a quit is exit 0, a
deliberate restart is `LaunchAgentContract.restartExitCode`, and a crash needs nobody's
cooperation. `ThrottleInterval` spaces starts at least thirty seconds apart, counted from the
previous start, so a server that has run for a while comes back at once and only a crash loop
is slowed.

**An agent registered from inside the bundle is named after the app; a standalone plist is
not.** A plist dropped into `~/Library/LaunchAgents` is not registered through `SMAppService`,
so Background Task Management has no bundle to name it from and falls back to the signing
certificate's Organization field — the developer's legal name for an individual enrollment.
Measured on macOS 27 (2026-11-04) with a probe app carrying `Contents/Library/LaunchAgents/<label>.plist`
(its bundle program set to the app's own executable, `KeepAlive` with `SuccessfulExit` false),
registered through `SMAppService.agent(plistName:)`. The "App Background Activity" notification
and the System Settings > General > Login Items row both read "<App>.app", in the same section
and style as a `SMAppService.loginItem` helper. `register()` answered `.enabled` at once and
launchd started it with the plist's program arguments. A `SIGKILL` and an `exit(1)` were each restarted;
an `exit(0)` stayed down; `launchctl kickstart` started it on demand.
Sonoma 14.6.1 and Sequoia 15.6.1 (measured the same day, same probe, in VMs) matched on every
point, and answered the attribution question as well: an Apple Event to Finder sent from the
agent-started process raised the Automation prompt in the app's name on both. So TCC credits the
app for a process launchd starts directly. Not yet measured: Tahoe.

**launchd supervises only what it started, so a hand-opened copy hands over.** A copy a person
opened, or the one an update relaunched, is not the agent's process, and a crash there would
bring nothing back. At startup such a copy asks launchd about the agent's job (`launchctl
print`, milliseconds, never the minutes a `SMAppService.status` read can take), and when the
agent is registered and idle it leaves a marker saying a person is watching, kickstarts the
agent and exits before taking the single-instance lock. The agent's copy reads the marker and
behaves as a person's: no startup delay, no minimizing, brought forward. A copy launched with
its own command line never hands over, because the agent starts the app with fixed arguments.
`XPC_SERVICE_NAME` is how a process knows it is the agent's: measured, it is the label exactly
for the agent and `application.<bundle id>.<numbers>` for a copy LaunchServices opened, while
the parent is launchd in both. Registering starts the agent at once, beside the copy that
registered it, so the agent's copy that finds the lock held exits 0 and launchd leaves it down.

**A quit that is killed before it finishes stays down as well.** launchd cannot tell a Force
Quit from a crash, so a person who pressed Quit, watched the shutdown hang and force-quit got
the app straight back. `KeepAlive` cannot express "unless somebody asked": its conditions are
alternatives, so nothing added beside `SuccessfulExit` makes it restart less. The app says
it instead. `applicationShouldTerminate` in the agent's process writes
`LaunchAgentContract.quitRequestURL` before the shutdown starts, `applicationWillTerminate`
removes it, and the copy launchd starts next consumes it and exits 0 before taking the lock.
The marker carries the boot time and the audit session, and a copy from another boot or login
ignores it. Without that, a shutdown killed at a restart would leave a server that does not
come back after the reboot. A quit begun by a termination signal writes none, because
`launchctl kickstart -k` is a SIGTERM followed by a restart launchd was asked for. Two cases
are left as they were, on purpose: a Force Quit with no Quit before it comes back, because
nothing runs before a `SIGKILL`; and a crash during a quit a person asked for stays down, which
is what they asked for.

**The app is already the headless story.** `--headless` sets `.accessory` — no Dock icon, menu
bar and status item intact — and `hide_dock_icon` reaches the same policy from a setting. The
agent starts the app with no `--headless`, so the supported unattended setup is the agent plus
`hide_dock_icon`: supervision works, Login Items says BlueBubbles, and the alert drawer stays one
click from the status item, which is what makes alerts *unobserved* rather than unreachable.

The CLI keeps its place for CI and for anything with no WindowServer. It is not the
recommendation for a Mac in a cupboard, and the agent does not run it: it starts the app's own
executable.

## Startup never waits on a health read

On a Mac with little memory and a spinning disk, a synchronous `SMAppService` call can take
tens of seconds. The registry used to await a full health snapshot around every service it
started, and Launch at Login's `health` made that call, so from the moment Launch at Login was
running every gap between two starts was as long as one or more of those calls, though each
service's own `start()` took milliseconds. Startup ran to many minutes, and the socket service,
which keeps clients' sessions alive, came up most of the way through it.

The structure is what changed, rather than that one getter:

- **No lifecycle operation awaits a health read.** A transition calls
  `requestHealthPublication`, which returns at once; one publisher task reads and publishes, and
  requests made while it reads cost one more pass, not one each. `SlowHealthStartupTests` holds a
  getter shut for the whole of startup and fails if `startAll()` does not finish anyway.
- **A `health` getter returns state; it does not go and find it out.** `LaunchAtLoginService`
  reconciles on its own task and reports a change through `serviceHealthDidChange`. Its
  `start()` returns before the reconciliation does, and its health says running rather than
  starting meanwhile (`LaunchAtLoginService.healthBeforeReconciling`): nothing depends on it,
  and a registration has taken more than ten minutes on a Mac with a spinning disk, during
  which a `.starting` row held the startup bar open and was reported as a hang. It reads the
  status again only while waiting for an approval, never on a timer otherwise: each read is
  another Background Task Management round trip.
- **A call that blocks on another process runs on a thread of its own.** The cooperative pool
  has a thread per core, two on a two-core Mac, so two slow `SMAppService` calls on it stall
  every other task in the server. `BlockingCallPolicyTests` holds `SMAppService` to
  `LaunchAtLogin.offThePool`.

A per-service deadline on each read was considered and not needed. With the lifecycle off the
read path, a slow getter delays only the snapshot it is in, and the getter that was slow no
longer does work.

## A registration macOS calls enabled is trusted, not repaired

`SMAppService.status` answers `.enabled` when Background Task Management holds a record, and
the record is not always sound. Two ways were measured. Registered from a copy that was then
deleted, a login item's record made launchd fail to spawn it every ten seconds
(`posix_spawn((null))`, `EX_CONFIG`) on macOS 27, while `status` from a fresh copy answered
`.enabled`; Sequoia logs the same loop as "BTMItem is missing fullPath". And on Sequoia launchd
can hold a login item's job whose Background Task Management record is gone: every spawn fails
with "copy_bundle_path … Invalid or missing Program" (`78: EX_CONFIG`) and is retried every ten
seconds, while `status` answers `.enabled` throughout.

Nothing an app can read separates those from a working registration reliably, and a repair on
a guess made things worse: re-registering straight after unregistering did not clear the
second state, and repeated on every start it churns the records it means to fix. What
healed it was a person switching the setting off and, some time later, on again. So
`LaunchAtLogin.decide` leaves an `.enabled` registration alone, the row shows `status`, and
switching the setting off and on is the remedy. What the server does instead is not create the
bad record in the first place: a copy running from a disk image or a translocated path refuses
to register at all, since that is how a record comes to point at nothing.

## A service's lifecycle is one state machine (2026-11-27)

**Each service's lifecycle is one value, and a pure function decides every change to it.**
The registry kept each service's state in ten collections (the instance, the start in flight,
why it was not running, the give-up, the switched-off set, the revival count, the supervisor,
the lane, the startup flag and what it deferred), written from six files. Each fix was one more
place to keep them agreeing, and two that slipped were real: a canceled start left its instance
registered with nothing to stop it, and a service given up on stayed in the instance table, so
a later start was a no-op. Now each service has one `Slot`, its state is a `ServiceMachine`
whose instance lives inside the phases that have one, and every change is an event to a pure
transition function the registry only carries out, the shape `TunnelMachine` already had for
connection methods. Whether it holds its dependents off stays a field beside the phase rather
than being read from it, because the two move at different moments (a switched-off service
refused for a missing permission still holds its dependents off), and keeping that behavior
was the point.

**The lane is not `OneAtATime`.** Both are FIFOs, but the lane fixes the order in the same step
as the call reaches the actor, and nothing a caller does to its task cancels or drops an
operation; `OneAtATime` orders by a claim made off the actor and drops a waiter that is
canceled. A supervised retry's wait is `retrying` with the policy's `retrySchedule`, and
whether there is another attempt is the machine's decision.

**A health reason is typed** (`ServiceHealth.Reason`), so `isRoutine` switches on the case.
It had matched the words against a list of three sentences, so rewording one changed what a
screen hid, and a service's own sentence that happened to match was hidden too. The words every
screen shows are unchanged.

## A capability with one consumer is a host value, and a published runtime is a key (2026-11-28)

Supersedes, in part, "Two shapes" above: the composition is kept for capabilities several
services share (the scope, the logger, the health reporter, the interfaces), and a member
only one service reads is no longer a protocol. Ten protocols had exactly one consumer each,
`AppContext` their only conformer, and each cost a declaration, a conformance and a forwarder
for nothing a stored member does not give; worse, the service's tests had nothing to build but
the whole container, so sixty-five of the sixty-eight service constructions in the suite went
through `AppContextFixture`; nineteen now build from `ServiceHostFixture`, and those left are
suites about the join, which is what the container is for.
Ten services now take a host value with an `init(_ context: AppContext)` projection beside
them, and a test about one of them builds it from `ServiceHostFixture`.

The five publishing protocols are one, `RuntimePublishing`, over a typed `RuntimeKey`. Each
runtime had been wired in seven places: a publish-and-withdraw protocol, its conformance, a
publish and a withdraw and a getter on `RuntimePublications`, a field on one struct value, and
a reader. And the `didSet` on that value cleared the cached interfaces on every write,
including the MCP endpoint and the update installer, which the bundle never reads. The cache
now records the keys it read while it was built and is cleared only by a write to one of
them, so the rule is measured rather than kept as a list beside the builder.

## A picked interface is stored by name, and the listener follows its address (2026-12-12)

**`bind_address` and the Local Network method's `address` store an interface's NAME when it
is picked from the list**, and `AddressSelection` resolves it to the interface's current IPv4
address at every start and every network change. Both pickers had stored the address, so a
Wi-Fi toggle that moved the DHCP lease left the listener pinned to an address the Mac no
longer had: refused, and retried for ever, while the network the person picked was up with a
new address. Rebinding was held back on the ground that it would contradict a value the user
typed, but nobody typed it: they picked "Wi-Fi", and the address was ours.

What stays strict: an address typed with `--set` is held to the letter and refused while the
Mac lacks it; a VPN's entry stores its address, because macOS numbers `utun` interfaces as they
come up and Tailscale's address is the stable part; and the listener never moves to another
interface, so Wi-Fi picked and Ethernet plugged in still listens on Wi-Fi.

**Following needs its own recovery answer, `ServiceRecovery.restartToFollowAddress`**, which
`NetworkRecoveryService` acts on for a route change as well as a return.
`restartWhenNetworkReturns` stays return-only, because restarting whatever is broken on every
route change is the outage the recovery service exists not to cause; a follow is answered only
after the service checked that its address moved. **A start with no address waits** (started,
alive, failed health, an alert) rather than throwing: a start the registry gives up on is
retried only on a return, and a Mac on Ethernet whose Wi-Fi comes back sees a route change, not
a return. The cost is that the connection methods, which depend on the listener, start while it
waits; they reach nothing until it binds, as they reached nothing while it was given up on.
