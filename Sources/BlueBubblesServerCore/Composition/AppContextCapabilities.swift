//  AppContextCapabilities
//  Which capabilities `AppContext` satisfies, and where each one is answered.
//
//  The protocols live in BBInterfaces, BBHandlers and `ServiceCapabilities.swift`, because
//  the controllers, the services and the SwiftUI app compose them. The conformances live
//  here, because `AppContext` is the composition root's type, and this file is the whole of
//  what connects the two.
//
//  Each member is ONE line handing the question to whoever answers it: a `let` on the
//  container, the interface factory, the publications, the service control or the lazy
//  collaborators. A body that decides something does not belong here; it belongs on the
//  collaborator, where a test can reach it without a container. An empty conformance means
//  a stored `let` already satisfies it, so a conformance that stops compiling means a
//  capability gained a requirement nothing answers.
//
//  A service with a host value (`ProxyServiceHost`, `MCPServiceHost` and the rest) is not
//  answered here: its projection reads the container's members directly, so a capability
//  only it would compose has no conformance to keep.

import BBAppStore
import BBAudit
import BBAuth
import BBBuiltIns
import BBContacts
import BBFaceTime
import BBHandlers
import BBIMessage
import BBInterfaces
import BBLicenseModel
import BBMetrics
import BBPersistence
import BBPrivateAPI
import BBPrivateAPIContract
import BBPushKit
import BBSerialization
import BBServiceKit
import BBSettings
import BBSystem
import Foundation

// MARK: - Answered by a stored `let`

extension AppContext: SettingsProviding {}
extension AppContext: AlertProviding {}
extension AppContext: LoggerProviding {}
extension AppContext: ContactIndexProviding {}
extension AppContext: ContactInterfaceProviding {}
extension AppContext: UploadStoring {}
extension AppContext: PermissionsProviding {}
extension AppContext: AccessControlProviding {}
extension AppContext: TokenAuthProviding {}
extension AppContext: SendDeduplicating {}
extension AppContext: UpdateAnnouncing {}
extension AppContext: HTTPTransportProviding {}
// `CodecProviding` is not listed: `ServerStatusProviding` refines it.
extension AppContext: EventPublishing {}
extension AppContext: NotificationSinkProviding {}
extension AppContext: AppDatabaseProviding {}
extension AppContext: AuditRecorderProviding {}
extension AppContext: SearchIndexProviding {}

/// Read-only, and narrower than the runtime on purpose: the handlers and the app may ask
/// what the entitlement IS, and may not refresh it or reach the key behind it.
extension AppContext: LicenseStatusProviding {
  package func licenseStatus() async -> LicenseStatus { await license.status() }
}

// MARK: - The read path

extension AppContext: MessageSourceProviding {
  package var chatDatabase: ChatDatabase? { readPath.chatDatabase }
  package var serializer: MessageSerializer? { readPath.serializer }
}

extension AppContext {
  /// Whether chat.db is open. Optional because Full Disk Access may not be granted yet, and
  /// the server has to start anyway so the user can reach the page that fixes it.
  package var hasMessageAccess: Bool { readPath.chatDatabase != nil }
  /// This Mac's own iMessage address, for the Shortcut test send. Nil when unknown.
  package func ownMessagingAddress() async -> String? {
    try? await readPath.chatDatabase?.chatReads.ownAddress()
  }
}

// MARK: - Built by the interface factory

extension AppContext: InterfaceProviding {
  package func interfaces() async -> ServerInterfaces? { await publications.interfaces() }
}

extension AppContext: AdminInterfaceProviding {
  package var admin: AdminInterface { interfaceFactory.admin }
}

extension AppContext: ScheduleProviding {
  package var schedule: ScheduleInterface { interfaceFactory.schedule }
}

extension AppContext: PushCredentialProviding {
  package var pushCredentials: PushCredentialStore { interfaceFactory.pushCredentials }
}

extension AppContext: DeviceDirectoryProviding {
  package var deviceDirectory: DeviceDirectory { interfaceFactory.deviceDirectory }
}

extension AppContext: GenmojiProviding {
  package var genmoji: GenmojiInterface { interfaceFactory.genmoji }
}

extension AppContext: FaceTimeProviding {
  package func faceTimeInterface() async -> FaceTimeInterface {
    interfaceFactory.faceTime(
      coordinator: await faceTime(), helper: await publications.faceTimeHelperClient(),
      callHistory: { [collaborators] in await collaborators.callHistory() })
  }
  package func faceTime() async -> FaceTimeCoordinator { await collaborators.faceTime() }
}

extension AppContext: ApplicationRestarting {
  /// Restarting Messages or FaceTime with the helper re-injected.
  package func applicationRestart() async -> ApplicationRestartCoordinator {
    await collaborators.applicationRestart()
  }
}

extension AppContext: FindMyProviding {
  package func findMyInterface() async -> FindMyInterface {
    interfaceFactory.findMy(
      helper: await publications.privateAPIClient(), contacts: contactInterface)
  }
}

extension AppContext: AccountProviding {
  package func accountInterface() async -> AccountInterface {
    interfaceFactory.account(helper: await publications.privateAPIClient())
  }
}

extension AppContext: StickerLibraryProviding {
  /// The sticker library over the store and the helper connected right now: the reads, and
  /// the writes a deletion is resolved and confirmed against.
  package func stickerInterface() async -> StickerInterface {
    interfaceFactory.stickers(
      helper: await publications.privateAPIClient(),
      repository: await collaborators.stickerLibrary())
  }
}

extension AppContext: GenmojiLibraryProviding {
  package func genmojiLibrary() async -> GenmojiLibraryInterface {
    interfaceFactory.genmojiLibrary(
      repository: await collaborators.stickerLibrary(), stickers: await stickerInterface())
  }
}

extension AppContext: PushSetupProviding {
  /// Built per call: the push service is published only once its service has started.
  package func pushInterface() async -> PushInterface {
    interfaceFactory.push(
      service: await publications.value(.pushDelivery),
      reloadPush: { [control] in await control.restartPush() })
  }
}

extension AppContext {
  /// The device table, for the app's push page. No capability vends it: a client registers
  /// through `DeviceDirectory.register(name:identifier:)`.
  package var devices: DeviceRepository { interfaceFactory.devices }
  /// The registered webhooks: their targets, the test button, and the delivery history.
  package var webhooks: WebhookDirectory { interfaceFactory.webhooks }
  /// The audit log's table, for the page that reads it.
  package var auditEvents: AuditRepository { interfaceFactory.auditEvents }
  /// The TLS material, for the HTTP service and the Security page. The narrow door in place
  /// of the secret store, which is not reachable from outside this module.
  package var certificates: CertificateKeychainStore { interfaceFactory.certificates }
  /// Which keychain holds the secrets, for the Security page: an answer about the store, in
  /// place of the store, which is not reachable from outside this module.
  package func secretStorageLocation() async throws -> SecretStorageLocation {
    try await interfaceFactory.secretStorageLocation()
  }
  package var tailscaleOnThisMac: TailscaleOnThisMacLookup {
    interfaceFactory.tailscaleOnThisMac
  }
}

// MARK: - Published while the server runs

extension AppContext: RuntimePublishing {
  func publish<Value>(_ value: Value, at key: RuntimeKey<Value>) async {
    await publications.publish(value, at: key)
  }
  func withdraw<Value>(_ key: RuntimeKey<Value>) async { await publications.withdraw(key) }
}

extension AppContext {
  /// The Private API, resolved per call. A function rather than a property, because the
  /// helper connects, drops and reconnects while the server runs: a reference captured once
  /// would be stale within minutes of a helper restart.
  package func privateAPIClient() async -> (any PrivateAPI)? {
    await publications.privateAPIClient()
  }
}

extension AppContext: PrivateAPIRuntimeProviding {
  /// Held so the restart endpoints can relaunch an app WITH its helper inserted.
  package var privateAPIRuntime: PrivateAPIRuntime? {
    get async { await publications.privateAPIRuntime }
  }
  package func privateAPIRuntimeChanges() -> AsyncStream<PrivateAPIRuntime?> {
    publications.privateAPIRuntimeChanges()
  }
}

/// Each of the three facts from the capability that answers it everywhere else: the published
/// client, whether the interfaces over chat.db exist, and the license.
extension AppContext: CapabilityReportProviding {
  package func capabilityReport() async -> CapabilityReport {
    await CapabilityReport.current(
      helper: await privateAPIClient(), messageDatabaseReadable: await interfaces() != nil,
      license: await licenseStatus())
  }
}

extension AppContext: MCPEndpointProviding {
  /// What `MCPService` published, or nil while it is not running, which closes the route's
  /// gate.
  package func mcpEndpoint() async -> (any MCPEndpointServing)? {
    await publications.value(.mcpRuntime)?.endpoint
  }

  /// Who may reach the MCP route, as the running service's setting says now. This Mac only
  /// while the service is not running: nothing is behind the route then, and the narrowest
  /// answer is the one that tells a caller from outside nothing.
  func mcpExposure() async -> MCPExposure {
    await publications.value(.mcpRuntime)?.exposure() ?? .thisMac
  }

  /// Whether the MCP route answers the stdio bridge, as the running service's setting says
  /// now. No while the service is not running.
  func mcpAllowsStdioBridge() async -> Bool {
    await publications.value(.mcpRuntime)?.allowsStdioBridge() ?? false
  }
}

extension AppContext: AssistantScheduleAdmitting {
  func assistantScheduleRefusal(
    clientID: String, chatGUID: String?, at now: Date
  ) async -> AssistantScheduleRefusal? {
    await MCPService.scheduledSendRefusal(
      of: clientID, chatGUID: chatGUID, host: MCPServiceHost(self), now: now)
  }

  func sendForAssistant(
    _ request: MessageSender.SendTextRequest,
    _ send: @Sendable () async throws -> MessageSender.SendOutcome
  ) async throws {
    guard let runtime = await publications.value(.mcpRuntime) else {
      _ = try await send()
      return
    }
    try await runtime.followScheduledSend(request, send)
  }
}

extension AppContext: UpdateInstallerProviding {
  package var updateInstaller: (any UpdateInstalling)? {
    get async { await publications.value(.updateInstaller) }
  }
}

extension AppContext: ServerStatusProviding {
  package var isHelperConnected: Bool { get async { await publications.isHelperConnected } }
  package func connectionMethodName() async -> String {
    await interfaceFactory.connectionMethodName()
  }
}

extension AppContext: MessageReindexerProviding {
  func messageReindexer() async -> (any MessageReindexing)? {
    await publications.value(.messageReindexer)
  }
}

extension AppContext {
  /// The FaceTime helper's client, when its switch is on.
  func faceTimeHelperClient() async -> (any PrivateAPI)? {
    await publications.faceTimeHelperClient()
  }
  /// Whether the FaceTime helper is registered and its switch is on.
  var isFaceTimeHelperConnected: Bool {
    get async { await publications.isFaceTimeHelperConnected }
  }
  /// Supplied by the hosting application, which owns the updater; see `UpdateInstalling`.
  package func setUpdateInstaller(_ installer: any UpdateInstalling) async {
    await publications.publish(installer, at: .updateInstaller)
  }
}

// MARK: - The registry and the lifecycle

extension AppContext: HealthChangeReporting {
  func serviceHealthDidChange(_ id: ServiceIdentifier) async {
    await control.serviceHealthDidChange(id)
  }
}

extension AppContext: PermissionGrantRouting {
  func permissionsGranted(_ permissions: Set<PermissionID>) async {
    await control.permissionsGranted(permissions)
  }
}

extension AppContext: ServiceRecoveryDriving {
  func serviceRecovery() async -> [ServiceIdentifier: ServiceRecovery] {
    await control.serviceRecovery()
  }
  func restartService(_ id: ServiceIdentifier) async { await control.restartService(id) }
}

extension AppContext: ServerControlling {
  /// Hands a restart to the lifecycle's own task; see `ServerLifecycle.schedule`.
  package func scheduleRestart(_ kind: ServerRestart, after delay: Duration) async {
    await control.scheduleRestart(kind, after: delay)
  }
}

extension AppContext: HelperCoordinatorStopping {
  func stopHelperCoordinators() async { await collaborators.stopCoordinators() }
}

extension AppContext {
  /// Stores and announces a connection method's address. The announcement goes through the
  /// lifecycle, which is wired after this container is built; an address published before
  /// then is still stored, and the early announcement is logged as an error.
  var serverAddressPublisher: ServerAddressPublisher {
    ServerAddressPublisher(
      settings: settings,
      announce: { [control] address in await control.announce(serverAddress: address) },
      logger: logger)
  }
  /// Whether `finishWiring(registry:)` has run.
  var isWired: Bool { control.isWired }
  /// The whole-server verbs. Nil only before wiring.
  var lifecycle: ServerLifecycle? { control.lifecycle }
}

// MARK: - Scoping and sampling

extension AppContext: ScopedSettingsProviding {
  /// The settings store narrowed to one service's manifest: what every service is handed in
  /// place of `settings`.
  func scopedSettings(for manifest: ServiceManifest) -> ScopedSettings {
    ScopedSettings(
      store: settings, manifest: manifest, secretKeys: BuiltInManifests.secretKeys,
      logger: logger)
  }
}

extension AppContext {
  /// Where `ServerMetrics` reads each live number. Resolved per sample rather than captured,
  /// because the Private API runtime is published and withdrawn while the server runs.
  func metricSources() -> ServerMetrics.Sources {
    ServerMetrics.Sources(
      socketClients: { [socketServer] in await socketServer.connectionCount },
      socketEventsSent: { [socketServer] in await socketServer.eventsBroadcast },
      lastClientActivity: { [clientActivity] in clientActivity.last },
      requests: { [requestMetrics] in await requestMetrics.snapshot() },
      helpers: { [publications] in
        await publications.privateAPIRuntime?.state.connectedProcesses ?? []
      }
    )
  }
}
