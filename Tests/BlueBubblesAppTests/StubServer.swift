//  StubServer
//  A server `AppModel.start` can bring up in a test process: real composition types over
//  in-memory storage, no listener, no services, nothing that reaches past the process.
//
//  What it builds is a real `RunningServer` around a real `AppContext`, so `start` runs the
//  sequence it runs in the app: every attach, every follow, the start and the stop. What it
//  leaves out is what a test must not touch: the Mac-wide instance lock, the real `app.db`
//  and Keychain, the installation's daemon ledger (whose reap would end a real server's
//  tunnels), `chat.db`, and every service, so nothing binds a port or relaunches Messages.
//  Every route gets a placeholder controller, because `RunningServer.start` refuses to start a
//  table with one missing.
//
//  The shape of `CompositionTests`' `AppContextFixture`, which that target cannot share with
//  this one; see that file for why each piece is what it is.

import BBAudit
import BBAuth
import BBContacts
import BBDiagnostics
import BBEvents
import BBHTTPAPI
import BBIMessage
import BBLicenseRuntime
import BBPersistence
import BBProxy
import BBServiceKit
import BBSettings
import BBSocketIO
import BBSystem
import BBTestCore
import BBTestSupport
import BBTooling
import Foundation
import Logging

@testable import BlueBubblesApp
@testable import BlueBubblesServerCore

/// A refusal a stub step throws, so a test can tell its own failure from any other.
struct StubRefusal: Error, Equatable {
  let step: String
}

enum StubServer {

  /// In-memory storage: what `ServerFactory.prepareStorage` hands back in a test.
  static func storage() async throws -> ServerComposition.Storage {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let secrets = InMemorySecretStore()
    return ServerComposition.Storage(
      logSink: logSink, logger: Logger(label: "bluebubbles.test.app"), appDatabase: database,
      secrets: secrets, settings: try await TestSettings.store(database: database, secrets: secrets)
    )
  }

  /// An assembled server over `storage`, with the services `register` adds and no others.
  static func build(
    over storage: ServerComposition.Storage,
    register: @Sendable (ServiceRegistry<AppContext>) async -> Void = { _ in }
  ) async throws -> RunningServer {
    let socketServer = SocketServer()
    let tokenAuth = TokenAuthService()
    let passwordDigests = PasswordDigestCache(load: { nil })
    let network = FakeHTTPTransport.unreachable()
    let context = AppContext(
      storage: storage,
      readPath: ServerComposition.ReadPath(
        chatDatabase: nil, serializer: nil,
        searchIndex: SearchIndexStore()),
      shared: ServerComposition.SharedServices(
        alerts: AlertCenter(),
        // Unreachable: a composed test server never reaches the network unless a
        // suite hands it a transport that answers.
        http: network,
        permissions: PermissionsService(probe: UnreachablePermissionProbe()),
        accessControl: AccessControlService(),
        mcpClients: MCPClientRegistry(store: MCPClientStore(database: storage.appDatabase)),
        contacts: ContactIndex(database: storage.appDatabase),
        auditLog: AuditRecorder(),
        license: LicenseRuntime(
          store: LicenseStore(settings: storage.settings),
          client: EntitlementClient(
            endpoint: "https://example.invalid", serverVersion: "test",
            transport: network),
          machine: "test-machine"
        ),
        daemonLedger: DaemonLedger(
          file: FileManager.default.temporaryDirectory
            .appendingPathComponent("bb-app-daemons-\(UUID().uuidString).json")),
        scriptSender: InterfaceFixtures.noSender,
        groupChatShortcuts: InterfaceFixtures.noShortcuts,
        machine: { InterfaceFixtures.machine }
      ),
      transport: ServerComposition.Transport(
        authMode: .password,
        codecs: .legacyOnly(),
        tokenAuth: tokenAuth,
        passwordDigests: passwordDigests,
        events: EventBus(),
        socketServer: socketServer,
        engineIO: EngineIOServer(
          server: socketServer,
          chain: { await tokenAuth.chain(passwordProvider: { await passwordDigests.digest() }) }
        )
      ),
      additionalRouteGroups: [],
      tools: ToolManager(
        store: ToolStore(
          root: FileManager.default.temporaryDirectory
            .appendingPathComponent("bb-app-tools-\(UUID().uuidString)", isDirectory: true)
        ),
        transport: network,
        discovery: ToolDiscovery(prefixes: [])
      ),
      openReadPath: { ServerComposition.ReadPath(searchIndex: SearchIndexStore()) }
    )
    let registry = ServiceRegistry<AppContext>(host: context)
    await register(registry)

    var handlers = HandlerRegistry()
    for id in handlers.missing(for: RouteTable.groups) {
      handlers.register(id) { _ in throw StubRefusal(step: "route \(id.rawValue)") }
    }
    return RunningServer(
      context: context, logSink: nil, registry: registry,
      propagation: SettingsPropagation(
        settings: storage.settings, registry: registry, accessControl: context.accessControl),
      handlers: handlers, routeGroups: [], options: ServerComposition.Options(),
      logger: Logger(label: "bluebubbles.test.app"))
  }

  /// One log file for the whole test process, in the temporary directory.
  private static let logSink = FileSink(
    url: FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-app-tests-\(ProcessInfo.processInfo.processIdentifier).log")
  )
}

/// What a test's `HostEffects` were asked to do.
@MainActor
final class RecordedEffects {
  var isAgentProcess = false
  var terminations: [Int32] = []
  var locks = 0
  var dockApplications = 0
  /// How many new copies of the app a relaunch opened.
  var openedInstances = 0
  /// What opening a new copy throws, when a test wants LaunchServices to refuse.
  var openRefusal: (any Error)?
  var quits = 0
  /// How many times an installation was erased, and what erasing throws when a test wants
  /// the Keychain to refuse.
  var erasures = 0
  var eraseRefusal: (any Error)?

  var effects: HostEffects {
    HostEffects(
      isAgentProcess: { [weak self] in self?.isAgentProcess ?? false },
      exitProcess: { [weak self] in self?.terminations.append($0) },
      applyDock: { [weak self] _, _, _ in self?.dockApplications += 1 },
      openFindMy: {},
      lockScreen: { [weak self] in self?.locks += 1 },
      systemUptime: { 3_600 },
      openNewInstance: { [weak self] in
        if let refusal = self?.openRefusal { throw refusal }
        self?.openedInstances += 1
      },
      quit: { [weak self] in self?.quits += 1 },
      eraseInstallation: { [weak self] in
        if let refusal = self?.eraseRefusal { throw refusal }
        self?.erasures += 1
      }
    )
  }
}
