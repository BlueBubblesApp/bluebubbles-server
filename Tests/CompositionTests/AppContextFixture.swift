//  AppContextFixture
//  A real `AppContext`, cheap enough for a test to build.
//
//  There was no way to construct one, and that is why two wiring bugs shipped invisibly: the
//  contacts ingestor and the update installer were both late-binding points that NOTHING ever
//  called, so `contact/refresh` refused on servers with Contacts granted and the update
//  endpoint claimed the server was headless when it was not. Neither is visible to the
//  compiler, and neither was reachable by a test, so neither was caught.
//
//  Everything here is in-memory or defaulted. No chat.db: `messages`, `serializer` and
//  `schemaProfile` are nil, which is a supported configuration (no Full Disk Access) and the
//  one that needs no fixture data.
//
//  See `Sources/BlueBubblesServerCore/Composition/AppContext.swift`.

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
import BBSerialization
import BBSettings
import BBSocketIO
import BBSystem
import BBTestCore
import BBTestSupport
import BBTooling
import Foundation
import Logging

@testable import BlueBubblesServerCore

enum AppContextFixture {

  /// An unwired context: built, but `finishWiring` has not run.
  /// - Parameter withMessageAccess: supplies an EMPTY message repository and serializer, so
  ///   `interfaces()` returns something instead of nil. The default stays nil because that is
  ///   the no-Full-Disk-Access configuration and the one most of these suites want; pass true
  ///   for a test about the interfaces themselves rather than about the container.
  /// - Parameter chatDatabase: a real `chat.db` to read, for a test that needs rows rather
  ///   than merely a non-nil repository. `withMessageAccess` gives the empty one, which is
  ///   right for a test that only needs the capability to be present.
  /// - Parameter openReadPath: what `openReadPathIfNeeded` opens. Left out, it would look for
  ///   the real `chat.db` of whoever is running the suite.
  /// - Parameter password: the password the context's authentication chain accepts. Left out,
  ///   none can be read, so every authenticated request is refused: right for a container
  ///   that is never served, and the reason a suite that sends a request through the composed
  ///   router names one.
  /// - Parameter additionalRouteGroups: the additive groups the context's HTTP service
  ///   mounts. Left out, none: only the v1 table is served.
  static func make(
    withMessageAccess: Bool = false, chatDatabase: ReadOnlyDatabase? = nil,
    password: String? = nil, additionalRouteGroups: [RouteGroup] = [],
    openReadPath: @escaping @Sendable () async -> ServerComposition.ReadPath = {
      ServerComposition.ReadPath(searchIndex: SearchIndexStore())
    }
  ) async throws -> AppContext {
    let database = try AppDatabase.inMemory(contributors: AppSchema.contributors)
    let secrets = InMemorySecretStore()
    let settings = try await TestSettings.store(database: database, secrets: secrets)

    let socketServer = SocketServer()
    let tokenAuth = TokenAuthService()
    let passwordDigests = PasswordDigestCache(load: { password.map { SecureString($0) } })

    let logger = Logger(label: "bluebubbles.test")

    // Three read paths, and only the middle one needs explaining. A real database is for a
    // test that walks ROWS — the indexer's cursor, a query plan — where the empty repository
    // would assert that a loop terminates and nothing else. `withMessageAccess` remains the
    // right choice for a test that only needs the capability to be non-nil.
    let readPath: ServerComposition.ReadPath
    if let chatDatabase {
      // 14: Sonoma, the deployment floor and the schema the committed fixtures came from.
      let profile = try await SchemaProfile.detect(in: chatDatabase, osMajorVersion: 14)
      readPath = ServerComposition.ReadPath(
        database: chatDatabase, profile: profile,
        chatDatabase: ChatDatabase(database: chatDatabase, profile: profile),
        serializer: MessageSerializer(),
        searchIndex: SearchIndexStore()
      )
    } else {
      readPath = ServerComposition.ReadPath(
        database: nil,
        profile: withMessageAccess ? InterfaceFixtures.emptyProfile : nil,
        chatDatabase: withMessageAccess ? try InterfaceFixtures.chatDatabase() : nil,
        serializer: withMessageAccess
          ? MessageSerializer()
          : nil,
        searchIndex: SearchIndexStore()
      )
    }

    let network = FakeHTTPTransport.unreachable()
    let auditLog = AuditRecorder()
    return AppContext(
      storage: ServerComposition.Storage(
        logSink: logSink, logger: logger, appDatabase: database, secrets: secrets,
        settings: settings
      ),
      readPath: readPath,
      shared: ServerComposition.SharedServices(
        alerts: AlertCenter(),
        // Unreachable: a composed test server never reaches the network unless a
        // suite hands it a transport that answers.
        http: network,
        permissions: PermissionsService(),
        accessControl: AccessControlService(),
        mcpClients: MCPClientRegistry(
          store: MCPClientStore(database: database),
          auditor: AuditMCPClientBridge(recorder: auditLog)),
        contacts: ContactIndex(database: database),
        auditLog: auditLog,
        // Unlicensed and pointed at nothing reachable, which is what a shipped build looks
        // like today: no key, so every status is `.none`, and the gate is `.unenforced`
        // while `LicensePublicKey` is empty regardless.
        license: LicenseRuntime(
          store: LicenseStore(settings: settings),
          client: EntitlementClient(
            endpoint: "https://example.invalid", serverVersion: "test",
            transport: network),
          machine: "test-machine"
        ),
        // A throwaway, never the installation's: see `SharedServices.daemonLedger`.
        daemonLedger: DaemonLedger(
          file: FileManager.default.temporaryDirectory
            .appendingPathComponent("bb-daemons-\(UUID().uuidString).json")),
        scriptSender: InterfaceFixtures.noSender,
        groupChatShortcuts: InterfaceFixtures.noShortcuts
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
      additionalRouteGroups: additionalRouteGroups,
      // A temporary root and an empty prefix list, deliberately. The default `ToolManager`
      // reads and WRITES the real `~/Library/Application Support/bluebubbles-server/Tools`
      // and, since a scan can spawn processes, would probe whatever this developer's Mac
      // happens to have installed. A test that depends on the machine it runs on is a test
      // that fails for one person.
      tools: ToolManager(
        store: ToolStore(
          root: FileManager.default.temporaryDirectory
            .appendingPathComponent("bb-fixture-tools-\(UUID().uuidString)", isDirectory: true)
        ),
        transport: network,
        discovery: ToolDiscovery(prefixes: [])
      ),
      openReadPath: openReadPath
    )
  }

  /// One log file for the whole test process, in the temporary directory.
  ///
  /// The storage group carries the sink because `GET /server/logs` tails it, and a sink
  /// opens its file when built, so one per fixture would leave a file behind for every
  /// test that asked for a context.
  private static let logSink = FileSink(
    url: FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-tests-\(ProcessInfo.processInfo.processIdentifier).log")
  )
}
