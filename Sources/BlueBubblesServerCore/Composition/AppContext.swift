//  AppContext
//  The dependency container. There is no global: everything reaches what it needs through
//  a parameter or a capability protocol, so a component states what it depends on and can be
//  constructed, and tested, without the rest.
//
//  It HOLDS, and nothing else. Every member below is a `let`: a collaborator built once, or
//  one of the four that carry the jobs a container must not do itself:
//
//    - `interfaceFactory` builds the interfaces layer from the composition's groups
//      (`InterfaceFactory`), and decides two things a container must not: whether Contacts
//      is switched on, and what reloading push means.
//    - `publications` is what services hand over while they run, and the interfaces cached
//      from it (`RuntimePublications`).
//    - `control` is the registry and the lifecycle, which exist only after this does
//      (`ServiceControl`). A call before they are wired is logged as an error rather than
//      doing nothing in silence.
//    - `collaborators` is what is built on first use (`LazyCollaborators`).
//
//  The read path is the one late value, and `LateReadPath` holds it behind a lock.
//
//  A `final class` and `Sendable`, not an actor: there is no mutable state to isolate, and
//  the compiler refuses a stored `var` on a `Sendable` class, which is the check that keeps
//  it that way. What the capabilities reach is forwarded in `AppContextCapabilities.swift`,
//  one line each; whole-server verbs (restart, process replacement, announcing a new
//  address) live on `ServerLifecycle`.
//
//  `package`, not `public`, and so is every member: the type is the composition root's, and
//  nothing outside this package may name it. A member is `package` only where a protocol in
//  another module it witnesses, or the app's facades (`ServerAccess.swift`, the only file
//  there that reads one), require it; everything else is internal, so what the app can reach
//  is the list below marked `package` and nothing more.
//
//  Constructed from the four groups `ServerComposition` builds: storage, the read path,
//  the shared services and the transport, taken whole rather than as a parameter each.
//
//  See `.claude/docs/architecture.md`.

import BBAppStore
import BBAppleScript
import BBAudit
import BBAuth
import BBContacts
import BBCore
import BBDiagnostics
import BBEvents
import BBHTTPAPI
import BBHTTPClient
import BBHandlers
import BBIMessage
import BBInterfaces
import BBLicenseRuntime
import BBMedia
import BBMetrics
import BBPersistence
import BBProxy
import BBSerialization
import BBServiceKit
import BBSettings
import BBShortcuts
import BBSocketIO
import BBSystem
import BBTooling
import Foundation
import Logging

/// Everything long-lived, assembled once.
package final class AppContext: Sendable {

  // Storage
  package let appDatabase: AppDatabase
  package let settings: SettingsStore
  /// Every secret the server keeps, so never handed out: a consumer is handed the store for
  /// the items it needs (`pushCredentials`, `certificates`), never this.
  let secrets: any SecretStore
  /// Webhook signing secrets; see `WebhookSigningKeyring`.
  let webhookSigningKeys: WebhookSigningKeyring

  // Domain
  package let contacts: ContactIndex
  /// The one contact interface, over `contacts`: the routes, the MCP tools, FindMy and the
  /// app all hold this instance. Built here rather than per call because it holds nothing
  /// that goes stale: it asks `publications` for the ingestor each time it needs one.
  package let contactInterface: ContactInterface
  /// `chat.db` and what is built over it, or nothing yet; see `LateReadPath`. Read per use:
  /// a service reads it in `start()`, because the registry's gate opens it before each
  /// attempt and a retry reuses the instance.
  let readPath: LateReadPath
  /// The message search index, shared by the repository that reads it and the service that
  /// fills it.
  package let searchIndex: SearchIndexStore

  // Delivery
  package let events: EventBus
  /// `server-update`, once per version, whichever path found it. See `UpdateAnnouncer`.
  package let updateAnnouncer: UpdateAnnouncer
  /// Every notification transport, behind one sink.
  ///
  /// Held here rather than built by a service because the transports start independently:
  /// Firebase once its credentials load, ntfy once its settings are read, and they share
  /// one routing policy. Each attaches itself; see `NotificationSink`.
  package let notifications = NotificationSink()
  package let codecs: CodecNegotiator
  /// Connected socket clients, and the Engine.IO sessions carrying them.
  ///
  /// Long-lived and built once: `HTTPService` mounts the transport on its listener and
  /// `SocketService` registers the event sink, so both need the same instance. Building it
  /// per service would give the broadcaster and the transport two different connection
  /// tables, and events would be written to sockets nobody is holding.
  let socketServer: SocketServer
  let engineIO: EngineIOServer
  /// The mounted route surface beyond the v1 table, decided by configuration at build time.
  let additionalRouteGroups: [RouteGroup]

  // Cross-cutting
  package let permissions: PermissionsService
  package let accessControl: AccessControlService
  /// The MCP access tokens: minted, listed, revoked and checked through this one registry.
  package let mcpClients: MCPClientRegistry
  /// FindMy's in-memory state and its gates on reaching Apple.
  let findMy: FindMyRuntime
  /// Follows the system's network path. Started and stopped by `NetworkPathService`.
  let networkPath = NetworkPathObserver()
  /// The live subscription entitlement. Built here rather than by a service because it owns
  /// the license key, which is a secret no service may declare a read of: the service is
  /// handed this and can ask it questions, never the key. See `LicenseServiceHost`.
  package let license: LicenseRuntime
  /// When a client last did anything. See `ClientActivityTracker`.
  let clientActivity: ClientActivityTracker
  /// Per-route request counters. Held HERE rather than defaulted inside the HTTP builder,
  /// because the builder is rebuilt on every HTTP restart and a counter nobody held was a
  /// counter nobody could read. `ServerMetrics` reads it.
  let requestMetrics = RequestMetrics()
  /// What the server is doing, sampled, and a minute at a time for thirty days. Started and
  /// stopped with the server by `RunningServer`; see `ServerMetrics`.
  package let metrics: ServerMetrics
  /// Serves attachments in formats clients can open, caching each conversion. See
  /// `AttachmentConversion`. The one instance: the download converts through it (handed to
  /// `AttachmentInterface` by the factory) and the server's stop waits for its sweep.
  let attachmentConversion: AttachmentConversion
  /// Where uploaded bytes land before a send. A value over a directory; see `UploadStore`.
  package let uploads: UploadStore
  /// Which `tempGuid`s have a send in flight, so a client's retry does not send twice. One
  /// per server, because the point is that two REQUESTS can see each other; see `SendCache`.
  package let sendCache = SendCache()
  /// Machine facts for `server/info`, cached. See `SystemInfoProvider`.
  package let systemInfo: SystemInfoProvider
  package let tokenAuth: TokenAuthService
  /// Shared so the HTTP and socket chains hash the password ONCE between them, and so a
  /// `password` write invalidates both at the same moment.
  let passwordDigests: PasswordDigestCache
  /// The external programs services depend on. One per server, so two services wanting
  /// cloudflared share an install; see `ToolManager`.
  package let tools: ToolManager
  /// The record of every tunnel daemon this server spawns. See
  /// `ServerComposition.SharedServices.daemonLedger`.
  let daemonLedger: DaemonLedger
  package let alerts: AlertCenter
  /// Every outbound HTTP request. See `ServerComposition.SharedServices.http`.
  package let http: any HTTPTransport
  /// Where every audit event is handed in; see `AuditRecorder`.
  package let auditLog: AuditRecorder
  package let logger: Logger
  /// Group chat creation without the Private API. Owned here because it caches whether the
  /// user's shortcut is installed, and the settings page and a `chat.create` arriving at the
  /// same moment must not disagree about it.
  package let groupChatShortcuts: GroupChatShortcutManager
  /// What each webhook's last delivery did. Held here rather than inside `WebhookSink`, so a
  /// restart of the sink does not lose the history the settings page is showing.
  let webhookDeliveries: WebhookDeliveryTracker

  // The four that do the jobs a container does not.
  let interfaceFactory: InterfaceFactory
  let publications: RuntimePublications
  let control: ServiceControl
  let collaborators: LazyCollaborators

  /// Assembled from the four groups `ServerComposition` builds, in the order it builds them.
  ///
  /// The groups are taken whole rather than unpacked into a parameter each: the composition
  /// root already produces them as units, and the interface factory is built from the same
  /// groups rather than from a second list of their members. What is not in a group (the
  /// route surface and the tool manager) is decided by the root from configuration, and
  /// arrives on its own.
  init(
    storage: ServerComposition.Storage,
    readPath: ServerComposition.ReadPath,
    shared: ServerComposition.SharedServices,
    transport: ServerComposition.Transport,
    additionalRouteGroups: [RouteGroup],
    tools: ToolManager,
    openReadPath: (@Sendable () async -> ServerComposition.ReadPath)? = nil
  ) {
    let logger = storage.logger
    self.appDatabase = storage.appDatabase
    self.settings = storage.settings
    self.secrets = storage.secrets
    self.webhookSigningKeys = storage.webhookSigningKeys
    self.logger = logger
    let late = LateReadPath(
      readPath,
      open: openReadPath ?? { [settings = storage.settings, searchIndex = readPath.searchIndex] in
        await ServerComposition.openReadPath(
          settings: settings, logger: logger, searchIndex: searchIndex)
      })
    self.readPath = late
    self.searchIndex = readPath.searchIndex
    self.systemInfo = SystemInfoProvider(
      chatReads: { late.chatDatabase?.chatReads }, logger: logger)
    self.contacts = shared.contacts
    self.permissions = shared.permissions
    self.accessControl = shared.accessControl
    self.mcpClients = shared.mcpClients
    self.license = shared.license
    self.alerts = shared.alerts
    self.http = shared.http
    self.daemonLedger = shared.daemonLedger
    self.groupChatShortcuts = shared.groupChatShortcuts
    self.auditLog = shared.auditLog
    self.events = transport.events
    self.updateAnnouncer = UpdateAnnouncer(events: transport.events)
    self.codecs = transport.codecs
    self.socketServer = transport.socketServer
    self.engineIO = transport.engineIO
    self.tokenAuth = transport.tokenAuth
    self.passwordDigests = transport.passwordDigests
    self.additionalRouteGroups = additionalRouteGroups
    self.tools = tools
    self.metrics = ServerMetrics(store: MetricsStore(database: storage.appDatabase))
    let clientActivity = ClientActivityTracker()
    self.clientActivity = clientActivity

    let factory = InterfaceFactory(
      storage: storage, readPath: late, shared: shared, transport: transport, tools: tools)
    self.interfaceFactory = factory
    self.uploads = factory.uploads
    self.attachmentConversion = factory.attachmentConversion
    self.findMy = factory.findMy
    self.webhookDeliveries = factory.webhookDeliveries
    let publications = RuntimePublications(factory: factory, clientActivity: clientActivity)
    self.publications = publications
    self.contactInterface = factory.contacts(
      ingestor: { await publications.value(.contactsIngestor) })
    self.control = ServiceControl(logger: logger)
    self.collaborators = LazyCollaborators(
      logger: logger,
      faceTimeHelper: { await publications.faceTimeHelperClient() },
      privateAPIRuntime: { await publications.privateAPIRuntime })
  }

  /// Closes the construction cycle, once.
  ///
  /// The registry cannot be constructor-injected, because it is built with this container as
  /// its host. ONE call: two late-binding points that must both fire is two chances to fire
  /// only one, and `isWired` turns "somebody remembered" into something a test can assert;
  /// see `AppContextWiringTests`. The lifecycle is built here because it is the registry it
  /// drives.
  func finishWiring(registry: ServiceRegistry<AppContext>) {
    control.wire(
      registry: registry,
      lifecycle: ServerLifecycle(
        registry: registry,
        events: events,
        pushDelivery: { [publications] in await publications.value(.pushDelivery) },
        alerts: alerts,
        logger: logger
      ))
  }

  /// Opens `chat.db`, if this server came up without it and it can be opened now.
  ///
  /// Called by the registry's permission gate, so a service that passes the gate for Full Disk
  /// Access finds a database behind it; see `ServerComposition.permissionGate`.
  func openReadPathIfNeeded() async {
    guard await readPath.openIfNeeded() else { return }
    // `server/info` may have cached a snapshot with no iMessage account in it.
    await systemInfo.invalidate()
    logger.info("Opened chat.db after Full Disk Access arrived")
  }
}
