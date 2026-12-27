//  HTTPService
//  The REST API and the socket transport, on one listener.
//
//  This is the one service whose host is a purpose-built value rather than a composition of
//  capabilities. The things it needs are not independent capabilities that one service
//  happens to want: they are, between them, everything required to stand up the
//  listener, and a protocol naming all of them would be `AppContext` under another name.
//  `HTTPServiceHost` names the job instead. It is also what lets this service be constructed
//  in a test from values rather than from a whole server.

import BBAudit
import BBAuth
import BBBuiltIns
import BBCertificates
import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBHTTPServer
import BBHandlers
import BBHostInfo
import BBLicenseModel
import BBServiceKit
import BBSettings
import BBSocketIO
import BBSystem
import Hummingbird
import Logging

/// Everything needed to build and run the listener, and nothing else.
///
/// `isHelperConnected` is a function rather than a value because it changes over the life of
/// the process as the injected helper connects and drops. `handlers` is a value: the
/// composition builds them before it registers this service, and hands them over then.
struct HTTPServiceHost: Sendable {
  /// Narrowed to what `BuiltInManifests.http` declares: port, bind address, TLS and the
  /// published address the certificate's SAN needs.
  let settings: ScopedSettings
  let alerts: AlertCenter
  let logger: Logger
  let accessControl: AccessControlService
  /// Where the MCP route's stage looks a presented token up.
  let mcpClients: MCPClientRegistry
  /// Who may reach the MCP route, asked per request.
  let mcpExposure: @Sendable () async -> MCPExposure
  /// Whether the MCP route answers the stdio bridge, asked per request.
  let mcpAllowsStdioBridge: @Sendable () async -> Bool
  let tokenAuth: TokenAuthService
  let passwordDigests: PasswordDigestCache
  let engineIO: EngineIOServer
  let additionalRouteGroups: [RouteGroup]
  let clientActivity: ClientActivityTracker
  /// The container's counters, so a restart of this service keeps counting into the same
  /// ones rather than starting a fresh set nobody reads.
  let requestMetrics: RequestMetrics
  /// Told when the listener dies on its own: `health` flips to "not listening" the moment it
  /// does, and the registry re-reads health only on report.
  let healthReporter: any HealthChangeReporting
  /// TLS material out of the Keychain.
  ///
  /// A narrow collaborator rather than the secret store itself, and that is the manifest
  /// model working as intended: a secret is never declarable, so a service that needs one
  /// asks the host for the specific job instead of being handed the Keychain. This one can
  /// read and write TLS material and nothing else.
  let certificates: CertificateKeychainStore
  /// The audit log, as the two things the listener feeds it: refusals from the auth stage
  /// and a record per finished request. Narrow on purpose, like `certificates`: the service
  /// records; it never reads the table.
  let audit: AuditRequestBridge
  /// The route controllers, built by the composition before the services are registered.
  let handlers: HandlerRegistry
  /// Resolved per request, never captured; see the call site.
  let isHelperConnected: @Sendable () async -> Bool
  /// Whether the FaceTime helper is registered and switched on, checked for FaceTime routes.
  let isFaceTimeHelperConnected: @Sendable () async -> Bool
  /// The switches routes declare with `requiring:`, evaluated per request against the live
  /// settings, so turning one off closes its routes without a restart.
  let routeGates: RouteGateStage
  /// The `.chatDatabase` stage, asked per request for the same reason: Full Disk Access is
  /// granted while the server runs.
  let chatDatabase: ChatDatabaseStage
  /// Whether a paid feature may be used, asked per request for the same reason: a key is
  /// entered, and a subscription lapses and is renewed, while the server runs.
  ///
  /// The gate rather than the license runtime: this service has no business refreshing
  /// anything, which is `LicenseService`'s job.
  let subscription: SubscriptionGate
  /// This Mac's addresses with their interfaces, both families, read fresh on every call:
  /// what `bind_address` comes to (`AddressSelection.resolve(in:)`). A test hands over a
  /// list it wrote.
  let networkInterfaces: @Sendable () -> [(name: String, address: String)]
}

extension HTTPServiceHost {
  /// The composition root's projection. The only place that knows this service's host is
  /// assembled from the container.
  init(
    _ context: AppContext, handlers: HandlerRegistry,
    networkInterfaces: @escaping @Sendable () -> [(name: String, address: String)] = {
      SystemInfo.interfaces(.ipv4) + SystemInfo.interfaces(.ipv6)
    }
  ) {
    self.init(
      settings: context.scopedSettings(for: HTTPService.manifest),
      alerts: context.alerts,
      logger: context.logger,
      accessControl: context.accessControl,
      mcpClients: context.mcpClients,
      // The MCP service's own setting, read per request, so a change is in force on the
      // next one. Weak for the reason `routeGates` is; a request that outlives the container
      // gets the narrowest answer.
      mcpExposure: { [weak context] in await context?.mcpExposure() ?? .thisMac },
      mcpAllowsStdioBridge: { [weak context] in await context?.mcpAllowsStdioBridge() ?? false },
      tokenAuth: context.tokenAuth,
      passwordDigests: context.passwordDigests,
      engineIO: context.engineIO,
      additionalRouteGroups: context.additionalRouteGroups,
      clientActivity: context.clientActivity,
      requestMetrics: context.requestMetrics,
      healthReporter: context,
      certificates: context.certificates,
      audit: AuditRequestBridge(recorder: context.auditLog),
      handlers: handlers,
      isHelperConnected: { [weak context] in await context?.isHelperConnected ?? false },
      isFaceTimeHelperConnected: { [weak context] in
        await context?.isFaceTimeHelperConnected ?? false
      },
      routeGates: RouteGateStage { [weak context] gate in
        // Weak: the container owns this service. A request that outlives the container is one
        // arriving while the server is torn down.
        guard let context else { throw ServiceUnavailable("The server is shutting down") }
        try await RouteGates.check(gate, context: context)
      },
      chatDatabase: ChatDatabaseStage { [weak context] in
        // Weak for the reason `routeGates` is.
        guard let context else { throw ServiceUnavailable("The server is shutting down") }
        _ = try await context.requireInterfaces()
      },
      subscription: context.license.gate(),
      networkInterfaces: networkInterfaces
    )
  }
}

actor HTTPService: Service, ConfigurableService {
  static let manifest = BuiltInManifests.http
  /// The manifest's reads (port, bind address, TLS) plus the password, which this service
  /// does not read (authentication is delegated) but must restart on, to kick clients that
  /// authenticated with the old one.
  static var watchedSettings: Set<String> {
    manifestWatchedSettings.union([Settings.password.key])
  }
  static let restartPolicy = RestartPolicy.backoff(
    base: .seconds(1), max: .seconds(30), attempts: 10
  )

  typealias Host = HTTPServiceHost

  private let host: HTTPServiceHost
  private let listener = HTTPListener()
  /// Re-checks whether the self-signed certificate has entered its renewal window. See
  /// `startCertificateWatch`.
  private let certificateWatch = OwnedTask()

  /// What `bind_address` said at the last start, and the address it came to then: what a
  /// network change is compared against. `bound` is nil while waiting.
  private var selection = AddressSelection.everyInterface("0.0.0.0")
  private var bound: String?
  /// Started, with no listener, because the interface or address `bind_address` names has
  /// no address right now. Not a failed start: a network change that gives it one restarts
  /// this service (`recovery`), which a start the registry gave up on would wait for a
  /// whole network return to see.
  private var isWaitingForAddress = false

  init(host: HTTPServiceHost) { self.host = host }

  /// How often the certificate expiry is re-checked. Daily: the window is thirty days, so
  /// anything finer buys nothing and anything coarser risks stepping over it.
  private static let certificateCheckInterval = Duration.seconds(24 * 60 * 60)

  /// Reports a self-signed certificate that has entered its renewal window.
  ///
  /// Renewal itself happens at `start`, and is reached nowhere else — so a server left up
  /// for eleven months served an expired certificate, and the failure is total and silent on
  /// the server side: every client stops connecting and nothing here says why.
  ///
  /// This REPORTS rather than renews. Swapping the material under a bound listener is a
  /// restart in everything but name, and the restart the user then makes is what renews,
  /// through the path that already works. The alert says that, so the remedy is the next
  /// step rather than a puzzle.
  private func startCertificateWatch() {
    certificateWatch.runPeriodically(
      every: Self.certificateCheckInterval, after: Self.certificateCheckInterval
    ) { [host] in
      guard let expiry = await TLSProvisioning.isDueForRenewal(settings: host.settings)
      else { return }
      await host.alerts.raise(
        UserAlert(
          severity: .warning,
          title: "The server's TLS certificate is about to expire",
          body: "It expires on \(expiry.formatted(date: .abbreviated, time: .omitted)). "
            + "Restart the server and a new one is generated automatically. Without that, "
            + "clients stop being able to connect.",
          source: .tlsRenewalAlerts,
          diagnostics: Diagnostics(code: "tls.renewal_due", domain: .tls),
          dedupeKey: .tlsRenewalDue
        )
      )
    }
  }

  func start() async throws {
    let port = try await host.settings.get(Settings.socketPort)
    let (router, corsPolicy) = try await makeRouter()
    let socket = Self.mountSocket(on: router, engine: host.engineIO, policy: corsPolicy)

    // TLS wraps the channel the websocket upgrade is built on, so `https://` and
    // `wss://` are the same decision: there is no way to end up with an encrypted API
    // and a plaintext socket on one port.
    let tls = await TLSProvisioning.material(
      settings: host.settings,
      store: CertificateStore(),
      keychain: host.certificates,
      alerts: host.alerts,
      logger: host.logger
    )

    // Resolved before binding, because the failure it prevents is confusing. An address
    // that is not this Mac's makes `bind(2)` fail with `EADDRNOTAVAIL`, which reads as
    // "the port is taken" to everyone who has ever seen it.
    //
    // With no address to bind it WAITS rather than falling back to 0.0.0.0, matching the
    // TLS decision: someone who narrowed the bind did it deliberately, and silently
    // listening on every interface instead would widen their exposure without asking.
    // Recovery does not need the UI; `--set bind_address=0.0.0.0` works from the command
    // line.
    selection = AddressSelection(stored: try await host.settings.get(Settings.bindAddress))
    guard let address = selection.resolve(in: host.networkInterfaces()) else {
      bound = nil
      isWaitingForAddress = true
      await raiseAddressMissing(port: port)
      return
    }
    isWaitingForAddress = false

    try await startListener(
      router: router, bindAddress: address, port: port, socket: socket, tls: tls)
    bound = address
    // Whatever said the address was missing is not true of this start.
    await host.alerts.dismiss(dedupeKeyPrefix: .httpBindAddressMissing)

    // Started only after the listener is up, so a failed bind does not leave a timer
    // running for a service that never came up.
    startCertificateWatch()
  }

  /// The REST API's router, built per start. The CORS policy comes back beside it because the
  /// socket mounted on the same listener answers under the same one.
  ///
  /// Internal rather than private so a test can serve the router this service builds, stages
  /// and bridges included, and observe what a request through it records.
  func makeRouter() async throws -> sending (Router<BBRequestContext>, CORSPolicy) {
    // The auth chain is built HERE rather than being long-lived, because it depends on
    // `auth_mode` and on the password, and both can change while the server runs. A
    // chain captured at construction would keep authenticating against a password the
    // user has since changed.
    let digests = host.passwordDigests
    let chain = await host.tokenAuth.chain(
      passwordProvider: { await digests.digest() }
    )

    let isHelperConnected = host.isHelperConnected
    let isFaceTimeHelperConnected = host.isFaceTimeHelperConnected
    let clientActivity = host.clientActivity
    let audit = host.audit
    // Read once, here, which is why a change to it restarts this service rather than taking
    // effect live: the policy is baked into the router's middleware when the router is built.
    let allowedOrigin = try await host.settings.get(Settings.corsAllowedOrigin)
    let corsPolicy = CORSPolicy(configured: allowedOrigin)

    let builder = HTTPAPIBuilder(
      configuration: HTTPAPIConfiguration(allowedOrigin: allowedOrigin),
      authentication: AuthenticationStage(
        chain: chain, accessControl: host.accessControl,
        auditor: AuditAuthenticationBridge(recorder: audit.recorder)
      ),
      // The SAME access controller and auditor as the stage above, and a chain of its own:
      // a caller blocked on any route is blocked on the MCP route and a wrong token counts
      // toward the same block, while the server password authenticates nothing there.
      mcp: MCPAccessStage(
        clients: host.mcpClients, accessControl: host.accessControl,
        auditor: AuditAuthenticationBridge(recorder: audit.recorder),
        exposure: host.mcpExposure, allowsStdioBridge: host.mcpAllowsStdioBridge),
      privateAPI: PrivateAPIStage(
        isConnected: {
          // Resolved at call time, not captured: the Private API may connect, drop and
          // reconnect while the HTTP server keeps running, so a boolean taken here would be
          // wrong within seconds.
          //
          // Through the CONTAINER, which is the same question `server/info` answers: one
          // path to one fact. Looking the service up by type would return nil silently on a
          // miss, which lands here as "no helper", so a rename or a deregistration would make
          // every Private-API route refuse while `server/info` went on reporting the helper
          // as connected.
          await isHelperConnected()
        },
        isFaceTimeConnected: {
          await isFaceTimeHelperConnected()
        }),
      gates: host.routeGates,
      chatDatabase: host.chatDatabase,
      license: LicenseStage(
        gate: host.subscription, auditor: AuditLicenseRefusalBridge(recorder: audit.recorder)),
      metrics: host.requestMetrics,
      onClientActivity: {
        clientActivity.note()
      },
      onRequestCompleted: { record in
        audit.requestCompleted(record)
      },
      // Its own label, not the host's root logger: the access line and every HTTP error
      // are what a reader filters by subsystem for.
      logger: Logger(label: "bluebubbles.http")
    )

    let router = try builder.buildRouter(
      registry: host.handlers,
      additionalGroups: host.additionalRouteGroups
    )
    return (router, corsPolicy)
  }

  private static func mountSocket(
    on router: Router<BBRequestContext>, engine: EngineIOServer, policy corsPolicy: CORSPolicy
  ) -> SocketIOTransport {
    // Mounted on the same listener as the REST API, as today: one port, both surfaces.
    // The polling endpoints go on the router; the upgrade is handled at the channel.
    // The SAME policy the REST middleware got. The socket has no port of its own — it is
    // mounted on this listener — so an operator who narrows the origin and finds the event
    // stream still answering every page would be right to call that a bug. BBSocketIO takes a
    // closure rather than the policy type so it gains no dependency on BBHTTPAPI for one
    // value; this is the composition root's job, and it is the one place that sees both.
    let socket = SocketIOTransport(
      engine: engine, corsHeaders: Self.socketCORSHeaders(policy: corsPolicy)
    )
    socket.mount(on: router)
    return socket
  }

  private func startListener(
    router: sending Router<BBRequestContext>,
    bindAddress: String,
    port: Int,
    socket: SocketIOTransport,
    tls: CertificateStore.Material?
  ) async throws {
    // A listener that dies is not a log line either. `health` does flip to "not listening",
    // but nothing polls health on a headless install, so on the deployment this server is
    // built for the state reached nobody at all: the process alive, the port empty, every
    // client refused, and no notice anywhere. Two things reach out: the alert, and a health
    // report, so the app's rows agree with the alert the moment it is raised.
    let alerts = host.alerts
    let healthReporter = host.healthReporter
    try await listener.start(
      router: router, host: bindAddress, port: port, socket: socket, tls: tls,
      onUnexpectedExit: { error in
        await healthReporter.serviceHealthDidChange(Self.id)
        await alerts.raise(
          UserAlert(
            severity: .critical,
            title: "The server stopped accepting connections",
            body: "The API is no longer listening, so no client can reach this Mac. The "
              + "server itself is still running and will try to start the listener again "
              + "within a minute. If it does not come back, restart the server from the "
              + "Connection page.",
            source: .http,
            diagnostics: error.map {
              Diagnostics(
                code: "http.listener_stopped",
                domain: .http,
                underlyingDescription: String(describing: $0)
              )
            },
            actions: [.openSettings(.settings)],
            dedupeKey: .httpListenerStopped,
            // Re-established by the next start either way, and a copy of this surviving a
            // restart would say the server is unreachable while it is serving.
            isDurable: false
          )
        )
      }
    )
  }

  /// The socket transport's CORS headers under one policy.
  ///
  /// A named static rather than a closure written inline, so a test can exercise the thing
  /// that actually runs. The alternative is a test that rebuilds the same three lines and
  /// passes while the wiring is wrong, which is the one useless shape for this.
  ///
  /// The allow-origin default is cleared before the policy writes its own: `defaultCORSHeaders`
  /// carries the wildcard this transport has always sent, and leaving it in place would mean a
  /// narrowed policy that allows nobody still answered `*`.
  static func socketCORSHeaders(policy: CORSPolicy) -> @Sendable (String?) -> HTTPFields {
    { origin in
      var headers = SocketIOTransport.defaultCORSHeaders
      headers[.accessControlAllowOrigin] = nil
      CORSPolicy.apply(policy, origin: origin, to: &headers)
      return headers
    }
  }

  /// Says why the listener is not up, and that it comes up on its own.
  ///
  /// Raised rather than thrown: the service stays started and waits (`isWaitingForAddress`),
  /// so the network change that gives the interface an address is what starts the listener,
  /// not a person.
  private func raiseAddressMissing(port: Int) async {
    let available = host.networkInterfaces()
      .filter { !$0.address.contains(":") }
      .map { "\($0.address) (\($0.name))" }
    let (title, missing) =
      switch selection {
      case .interface(let name):
        (
          "The network the server listens on has no address",
          "the \(name) interface, which has no address right now"
        )
      // Every interface and loopback always resolve, so only an address reaches here.
      case .address(let value), .everyInterface(let value), .loopback(let value):
        (
          "This Mac no longer has the address the server listens on",
          "\(value), which this Mac does not have right now"
        )
      }
    host.logger.warning(
      "Not listening: the bind address has no address on this Mac",
      metadata: ["port": .stringConvertible(port)])
    await host.alerts.raise(
      UserAlert(
        severity: .error,
        title: title,
        body: "The server is set to listen on \(missing); it usually means that network is "
          + "off or changed. The server starts listening as soon as it has one. Available "
          + "addresses: " + (available.isEmpty ? "none" : available.joined(separator: ", "))
          + ". To listen somewhere else, change Listen On under Configure HTTP Settings on "
          + "the Connection page.",
        source: .http,
        actions: [.openSettings(.settings)],
        dedupeKey: .httpBindAddressMissing,
        // The interface list is read fresh on every start, so this answer is only ever
        // true of the start that raised it; a start that binds withdraws it.
        isDurable: false
      )
    )
  }

  func stop() async {
    await certificateWatch.stop()
    await listener.stop()
  }

  /// Watched, but consumed live: a change to one of these must NOT rebuild the listener.
  ///
  /// `server_address` is watched because `TLSProvisioning` puts the published address in a
  /// generated certificate's SAN. It is also WRITTEN by whichever connection method is
  /// running, on every connect and every reconnect, and the five reverse proxies declare a
  /// dependency on this service, so restarting on it restarted them, each restart
  /// reconnected the tunnel, and the reconnect published the address again. Measured on a
  /// Cloudflare quick tunnel: the listener was torn down and cloudflared respawned about
  /// twenty times a second, indefinitely, until the process was killed.
  ///
  /// `ServiceManifest.watchedSettingKeys` already subtracts the keys a service WRITES, for
  /// exactly this reason: "a restart on each publish is a loop", and the registry does not
  /// route a write back to the service that made it (`SettingsChange.writers`). Both only see
  /// a service looping on its OWN write. This is the same loop one hop out, through a
  /// dependent, where the writer and the restarter are different services and neither
  /// declaration is wrong on its own: the publish names the connection method as its writer,
  /// so it reaches this service untouched. `PublishedAddressLoopTests` pins that.
  ///
  /// Restarting would not apply a new address in any case: a certificate is generated once
  /// and persisted, and `TLSProvisioning` reuses the stored one on every later start.
  private static let liveKeys: Set<String> = [Settings.serverAddress.key]

  /// Whether a change rebuilds the listener.
  ///
  /// Static and pure, so it can be asserted without assembling a host: the listener's
  /// address, port and TLS are read once in `start`, so this decision IS whether a setting
  /// takes effect before the next launch. `HTTPListenerReconfigurationTests` holds it.
  ///
  /// Intersected with what this service watches BEFORE the exemption is applied: a batch
  /// that writes `server_address` alongside a key belonging to some other service must not
  /// be read as "something restart-worthy changed".
  ///
  /// Everything else this service watches rebuilds the listener, and the default direction
  /// is deliberate: a read added to the manifest later restarts until someone decides
  /// otherwise. A password change must kick connected clients: they authenticated with the
  /// old one, and leaving them connected means a revoked password still works until they
  /// happen to reconnect.
  static func reloadAction(for change: SettingsChange) -> ReloadAction {
    let relevant = change.changedKeys
      .intersection(watchedSettings)
      .subtracting(liveKeys)
    return relevant.isEmpty ? .none : .restart
  }

  func apply(_ change: SettingsChange) async throws -> ReloadAction {
    Self.reloadAction(for: change)
  }

  /// **`.failed`, not `.degraded`, and the distinction is load-bearing.** `.degraded` means
  /// running but not fully functional — a tunnel that is connected and rate limited. An HTTP
  /// server that is not listening is not running at all: every client is refused, and there
  /// is nothing partial about it.
  ///
  /// The registry only asks a service for its health while an instance EXISTS, and
  /// `performStop` clears the instance, so reaching this branch means the service is
  /// supposed to be listening and is not. That is a failure by any reading.
  ///
  /// `APIReachability` maps `.degraded` to `.reachable` on the reasoning that a degraded
  /// service "still answers requests, so the address is real": true for a rate-limited
  /// tunnel, false for a dead listener, which would show a reachable address for a server
  /// refusing every connection.
  var health: ServiceHealth {
    get async {
      if isWaitingForAddress {
        return .failed(reason: "waiting for its network to have an address")
      }
      return await listener.isRunning ? .running : .failed(reason: "not listening")
    }
  }

  /// What a network change should do for the listener; the table is `recovery(for:)`.
  var recovery: ServiceRecovery {
    get async {
      await Self.recovery(
        for: selection, bound: bound, isListening: listener.isRunning,
        resolvedNow: selection.resolve(in: host.networkInterfaces()))
    }
  }

  /// Whether a network change should restart the listener, decided from what `bind_address`
  /// says, what it came to at start and what it comes to now. Static and pure so the table
  /// is asserted without a listener (`BindAddressFollowTests`).
  ///
  /// - An interface follows its address. Listening on an address the interface no longer
  ///   has, or not listening while it has one, is `.restartToFollowAddress`, which a route
  ///   change acts on as well as a return. An interface with no address at all is left
  ///   alone: a restart could bind nothing, and the change that gives it one is the cue.
  /// - An address is held to the letter. Not listening while this Mac holds it again is the
  ///   same follow; while it does not, there is nothing to do.
  /// - Every interface and loopback cannot move: a listener that is down is restarted when
  ///   the network returns, as any failure is.
  static func recovery(
    for selection: AddressSelection, bound: String?, isListening: Bool, resolvedNow: String?
  ) -> ServiceRecovery {
    switch selection {
    case .interface, .address:
      guard let resolvedNow else { return .none }
      if !isListening { return .restartToFollowAddress }
      return resolvedNow == bound ? .none : .restartToFollowAddress
    case .everyInterface, .loopback:
      return isListening ? .none : .restartWhenNetworkReturns
    }
  }

  /// A listener that exited on its own is revived by the liveness poll, within its budget,
  /// rather than waiting for somebody to read the alert and restart the server. One that is
  /// waiting for its address is alive: reviving it would only wait again.
  var isAlive: Bool { get async { isWaitingForAddress ? true : await listener.isRunning } }
}
