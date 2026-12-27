//  ServerAccess
//  The doors from a SwiftUI view into the running server, grouped by what a screen is doing.
//
//  Each door is narrow: a screen that wants the tool manager gets the tool manager, not the
//  Keychain. They are grouped rather than listed flat on `AppModel`: a flat list on the model
//  every view holds grows by a line per server capability, and every screen then reads as
//  though it might touch any of them.
//
//  The doors are sorted into groups by job, one struct each. The point is not access control:
//  a view could always reach `server?.context` if it tried, and the service layer is where
//  real entitlements live. The point is that `AppModel` is not the place every new capability
//  lands, and that a reader can see at a glance which part of the server a screen is talking
//  to.
//
//  Deliberately NOT protocol-typed the way a service's `Host` is. A service names
//  `any SettingsProviding & AlertProviding` and cannot see anything else, which works because
//  a service is constructed once with what it needs. A SwiftUI view is re-evaluated constantly
//  and reaches state through `@Observable`; putting that behind existentials would fight the
//  framework for a benefit that is organizational only. Grouping gets the readable half of
//  that idea without the fight.
//
//  Each of these is a struct built fresh on every access, holding one optional reference. Read
//  it, use it, let it go; do not store one across a view's lifetime, or it will be pointing at
//  a server that has since restarted.
//
//  **A write through a facade runs as the operator.** The facade method opens `asOperator`
//  itself (`SubscriptionAccess.refresh()`, `MessagingAccess.schedule(_:)`), so a screen that
//  calls one cannot forget to; `OperatorAttributionPolicyTests` holds each to it.
//
//  **No door hands back the context itself.** The reference each facade holds is private, and
//  a door typed as a capability protocol returns a forwarder, never the `AppContext` as an
//  existential: `as? AppContext` on one would otherwise recover the whole container from a
//  door meant to open one thing. `AppModel` builds the facades; `FrontEndPlumbingPolicyTests`
//  refuses a door whose body is the bare context.
//
//  See `docs/agents/architecture.md`.

import BBAppStore
import BBAudit
import BBAuth
import BBContacts
import BBDiagnostics
import BBFaceTime
import BBHTTPClient
import BBIMessage
import BBInterfaces
import BBLicenseModel
import BBLicenseRuntime
import BBMedia
import BBMetrics
import BBPrivateAPI
import BBPushKit
import BBSettings
import BBShortcuts
import BBSystem
import BBTooling
import BlueBubblesAppCore
import BlueBubblesServerCore
import Foundation

/// Who may connect, how they prove it, and the certificate the server presents.
struct SecurityAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  /// The blocklist, the allowlist and the rate limiter.
  var accessControl: AccessControlService? { context?.accessControl }

  /// Device tokens and enrollment. Constructs nothing under `auth_mode = password`, so this
  /// being present does not mean token auth is switched on.
  var tokenAuth: TokenAuthService? { context?.tokenAuth }

  /// TLS material, as a narrow collaborator rather than as the secret store.
  ///
  /// The rule the HTTP service follows: a screen that installs a certificate is handed
  /// something that can read and write TLS material and nothing else. The secret store
  /// itself is not public outside the composition root, because it would give a settings
  /// view the whole Keychain.
  var certificates: CertificateKeychainStore? { context?.certificates }

  /// Which keychain holds the server's secrets, resolved by a probe the first time it is
  /// asked (`KeychainSecretStore.location()`), never the default a keychain reports before
  /// its first write. Nil with no server; the probe runs off the main actor.
  func secretStorageLocation() async throws -> SecretStorageLocation? {
    try await context?.secretStorageLocation()
  }

  /// The audit table, as the repository rather than the recorder: the page reads and
  /// exports, and a read that throws is what `ScreenModel` needs to say it failed.
  var auditEvents: AuditRepository? { context?.auditEvents }

  /// Records that the audit log was exported: the one record the page writes, because an
  /// export is a copy of the log leaving the machine.
  ///
  /// Built here rather than in the view, so the record's kind, actor and metadata keys are
  /// decided beside the other doors and a view names the action, not the record. Through the
  /// recorder's protocol rather than the actor, so nothing here can arm or disarm it.
  func recordExport(count: Int, filtered: Bool, unreadable: Int) {
    let recorder: (any AuditRecording)? = context?.auditLog
    recorder?.record(
      AuditEvent(
        kind: .exported,
        actor: .operator,
        source: .app,
        summary: "\(count.counted("audit record")) exported as CSV.",
        metadata: [
          "format": .string("csv"),
          "record_count": .int(count),
          "filtered": .bool(filtered),
          "unreadable_count": .int(unreadable),
        ]
      ))
  }
}

/// iMessage itself: reading it, sending through it, and whether the Private API is attached.
struct MessagingAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  var contacts: ContactIndex? { context?.contacts }
  /// The server's one contact interface, the instance the routes and the MCP tools use.
  /// Present whenever the server is, Full Disk Access or not: contacts are not in chat.db.
  var contactInterface: ContactInterface? { context?.contactInterface }
  var scheduling: ScheduleInterface? { context?.schedule }
  /// The converted-attachment cache: its size, and emptying it.
  var attachmentCache: AttachmentConversion? { context?.attachmentConversion }

  /// Schedules a message, as the operator. Throws `ServerNotRunning` with no server, and the
  /// interface's own refusal otherwise, whose sentence says what to change.
  @discardableResult
  func schedule(_ message: ScheduleInterface.NewMessage) async throws -> ScheduledMessage {
    let scheduling = try scheduling.orServerNotRunning()
    return try await asOperator { try await scheduling.create(message) }
  }
  var groupChatShortcuts: GroupChatShortcutManager? { context?.groupChatShortcuts }

  /// The Private API runtime the container holds now, resolved per read: the service that
  /// owns it publishes and withdraws it as it starts and stops.
  var privateAPIRuntime: PrivateAPIRuntime? {
    get async { await context?.privateAPIRuntime }
  }

  /// The message search index, for the row that reports on it.
  ///
  /// The STORE rather than the service: what the settings row needs is the state of the
  /// file, and the app has no business looking up a concrete service — the registry owns
  /// services, not the other way round. Rebuilding is a flag this sets and the indexer acts
  /// on, for the same reason.
  var searchIndex: SearchIndexStore? { context?.searchIndex }

  var isHelperConnected: Bool {
    get async { await context?.isHelperConnected ?? false }
  }

  /// Resolved per call, all three, because what is behind them is replaced while the server
  /// runs. A stored copy would go on talking to a helper that
  /// has since been re-injected.
  func interfaces() async -> ServerInterfaces? { await context?.interfaces() }
  func faceTime() async -> FaceTimeCoordinator? { await context?.faceTime() }
  func ownMessagingAddress() async -> String? { await context?.ownMessagingAddress() }
}

/// How events leave the server: webhooks and push.
struct DeliveryAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  /// The runtime side of webhooks: delivery history and the test send. Registering and
  /// removing them is `AppModel.serverAdmin`, which is the same API a client uses.
  var webhooks: WebhookDirectory? { context?.webhooks }

  /// Firebase provisioning, as a capability rather than as the context it lives on.
  ///
  /// Handed to `FirebaseSetupModel`, which is the one part of the app with real signatures
  /// to constrain: it took `AppContext?` on twelve methods and used exactly this. A
  /// forwarder rather than the context, so the capability is all it is.
  var push: (any PushSetupProviding)? { context.map(PushSetup.init) }

  /// The registered push devices, as the table rather than as the delivery path's view of
  /// it.
  ///
  /// Deliberately NOT `DeviceDirectory`, which is the same table wearing the sender's
  /// failure policy: its methods swallow what goes wrong, because a notification must not
  /// fail because the device list could not be tidied. A screen needs the opposite -- a
  /// read that throws, so `ScreenModel` can say the read failed instead of drawing an empty
  /// list over it.
  var pushDevices: DeviceRepository? { context?.devices }
}

/// `PushSetupProviding` and nothing else. Private, so a cast cannot name it either.
private struct PushSetup: PushSetupProviding {
  let context: AppContext
  func pushInterface() async -> PushInterface { await context.pushInterface() }
}

/// This server's own subscription: what it is entitled to, and the two things a person does
/// about it.
///
/// A fourth GROUP rather than another flat member on `AppModel`, which is what the rule in
/// `AGENTS.md` asks for. It is not `security`: that group is about who may connect to this
/// server and how they prove it, and a subscription is about what this server has paid for.
/// Putting them together would make one group mean two things.
///
/// **There is no way to read the license key through this.** `LicenseRuntime` has no method
/// that returns one, on purpose: the key is a secret, and the page that sets it never needs to
/// read it back. See `LicenseStore`.
struct SubscriptionAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  /// What this server is entitled to, right now. Cheap: an actor hop over a stored value.
  func report() async -> SubscriptionReport? {
    guard let context else { return nil }
    return SubscriptionReport(status: await context.license.status())
  }

  /// Exchanges the stored key for a fresh token, now, rather than waiting for the daily
  /// timer.
  ///
  /// A person pressing a button is not a poll. This is what makes entering a key feel like it
  /// did something: the service's schedule would otherwise get to it up to a day later.
  ///
  /// Runs as the operator, like every write through a facade: the exchange can store a new
  /// token, which the audit log records.
  @discardableResult
  func refresh() async -> RefreshOutcome? {
    guard let license = context?.license else { return nil }
    return await asOperator { await license.refresh() }
  }

  /// Removes the license from this Mac, as the operator.
  func remove() async throws {
    guard let license = context?.license else { return }
    try await asOperator { try await license.clear() }
  }
}

/// How clients reach this server, where that needs a question asked of the Mac rather than a
/// setting read.
struct ConnectionAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  /// Whether a Tailscale somebody else runs is up here. Nil with no server, because the
  /// program that asks is the tool manager's.
  var tailscaleOnThisMac: TailscaleOnThisMacLookup? { context?.tailscaleOnThisMac }
}

/// How the server has been doing: the history behind Home's charts.
///
/// A fifth GROUP, for the reason `SubscriptionAccess` is a fourth: none of the others is
/// about this. The LIVE numbers are not read through here; they arrive on `AppModel.metrics`
/// (a `MetricsModel`) from the server's own stream. This is the door for the reads a page makes on purpose: a
/// longer window than the hour the server keeps in memory, and the uptime timeline.
struct MonitoringAccess {

  private let context: AppContext?

  init(context: AppContext?) { self.context = context }

  var metrics: ServerMetrics? { context?.metrics }
}

/// What the app's own child models are attached to while a server comes up, and the admin
/// interface the model hands out flat.
///
/// The other groups are optional because they are read off the running server, which is nil
/// until every service is up; these are read off the composition being brought up, before
/// that, so they are not. Built only by `AppModel` from the composition it is starting, and
/// the one place besides the groups above that reads the container's members: the model
/// itself reads none (`FrontEndPlumbingPolicyTests`).
struct AttachmentSources {

  private let context: AppContext

  init(context: AppContext) { self.context = context }

  var settings: SettingsStore { context.settings }
  var alerts: AlertCenter { context.alerts }
  var updateAnnouncer: UpdateAnnouncer { context.updateAnnouncer }
  var http: any HTTPTransport { context.http }
  var permissions: PermissionsService { context.permissions }
  var hasMessageAccess: Bool { context.hasMessageAccess }
  var tools: ToolManager { context.tools }
  var webhooks: WebhookDirectory { context.webhooks }
  var admin: AdminInterface { context.admin }
  var pushDevices: DeviceRepository { context.devices }
  var auditEvents: AuditRepository { context.auditEvents }
  var contacts: ContactIndex { context.contacts }
  var accessControl: AccessControlService { context.accessControl }
  var mcpClients: MCPClientRegistry { context.mcpClients }
  var metrics: ServerMetrics { context.metrics }

  /// The Private API runtime and its changes, as a forwarder rather than the context, for the
  /// reason `DeliveryAccess.push` is one.
  var privateAPIRuntimes: any PrivateAPIRuntimeProviding { RuntimeFollow(context: context) }

  /// Hands the server the app's updater, which owns Sparkle; see `UpdateInstalling`.
  func setUpdateInstaller(_ installer: any UpdateInstalling) async {
    await context.setUpdateInstaller(installer)
  }
}

/// `PrivateAPIRuntimeProviding` and nothing else. Private, so a cast cannot name it either.
private struct RuntimeFollow: PrivateAPIRuntimeProviding {
  let context: AppContext
  var privateAPIRuntime: PrivateAPIRuntime? { get async { await context.privateAPIRuntime } }
  func privateAPIRuntimeChanges() -> AsyncStream<PrivateAPIRuntime?> {
    context.privateAPIRuntimeChanges()
  }
}
