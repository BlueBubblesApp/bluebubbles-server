//  MCPRouteFixture
//  The MCP route as the server mounts it, over the real listener, with a stub behind it.
//
//  What the three MCP suites share: the shipping group (`AdditiveRoutes.mcp`), the shipping
//  controller (`MCPHandlers`), the shipping gate (`RouteGates`), the MCP stage over a real
//  token registry, and beside it a v1 surface that takes the server password, because half of
//  what is asserted is that each credential works on its own side only. The one thing that
//  is not the shipping one is the endpoint, which records what reached it.

import BBAuth
import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBPersistence
import BBSettings
import BBTestHTTP
import BBTestSupport
import Foundation

/// Records every request that got past the router's stages, and answers with one body.
actor StubMCPEndpoint: MCPEndpointServing {
  struct Arrival: Sendable {
    let request: MCPEndpointRequest
    let caller: MCPEndpointCaller
  }

  static let body = Data(#"{"jsonrpc":"2.0","id":1,"result":{}}"#.utf8)

  private(set) var arrivals: [Arrival] = []
  private var response = MCPEndpointResponse(
    status: 200, body: StubMCPEndpoint.body, contentType: "application/json")

  func answer(with response: MCPEndpointResponse) { self.response = response }

  func handle(
    _ request: MCPEndpointRequest, caller: MCPEndpointCaller
  ) async -> MCPEndpointResponse {
    arrivals.append(Arrival(request: request, caller: caller))
    return response
  }
}

struct MCPRouteFixture: Sendable {

  static let password = "correct-horse-battery-staple"
  static let path = "/api/v2/mcp"

  /// What the gate and the controller ask: the settings, no interfaces, and an endpoint that
  /// is published or not as the test says.
  struct Host: SettingsProviding, InterfaceProviding, MCPEndpointProviding {
    let settings: SettingsStore
    let endpoint: StubMCPEndpoint
    let isRunning: Locked<Bool>
    func interfaces() async -> ServerInterfaces? { nil }
    func mcpEndpoint() async -> (any MCPEndpointServing)? { isRunning.value ? endpoint : nil }
  }

  let clients: MCPClientRegistry
  let accessControl: AccessControlService
  let auditor = CapturingAuditor<AuthenticationAuditEvent>()
  let endpoint = StubMCPEndpoint()
  /// Whether the MCP service is running, which a test flips while the server is up.
  let isRunning = Locked(true)
  let exposure: Locked<MCPExposure>
  /// The MCP service's Allow Claude Desktop switch, off as it ships.
  let allowsStdioBridge = Locked(false)
  let clock: ManualClock

  /// - Parameter exposure: `.anywhere` unless a suite is about reach, so that a suite about
  ///   credentials is not also about where the test client appears to be.
  init(exposure: MCPExposure = .anywhere) throws {
    let clock = ManualClock()
    self.clock = clock
    self.clients = MCPClientRegistry(
      store: MCPClientStore(
        database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self])),
      clock: clock)
    // Loopback is a trusted proxy by default, and with no forwarding header a trusted proxy
    // names nobody, so nothing could be counted or blocked. Trusting nothing makes the test
    // client an ordinary addressed caller.
    self.accessControl = AccessControlService(
      trust: ProxyTrustPolicy(trustedProxies: [], permanentAllowlist: [], honorForwardedFor: false))
    self.exposure = Locked(exposure)
  }

  func run<Result: Sendable>(_ body: (Int) async throws -> Result) async throws -> Result {
    let host = Host(
      settings: try await TestSettings.store(), endpoint: endpoint, isRunning: isRunning)
    // A v1 route with a real answer beside the MCP one, to present each credential to the
    // other side.
    var registry = TestHTTPServer.registry(.generalPing) { _ in .data(.string("pong")) }
    MCPHandlers.register(into: &registry, context: host)
    let exposure = exposure
    let allowsStdioBridge = allowsStdioBridge
    return try await TestHTTPServer.run(
      registry: registry,
      groups: [AdditiveRoutes.mcp],
      authentication: AuthenticationStage(
        chain: AuthenticationChain(schemes: [PasswordQueryScheme.fixed(Self.password)]),
        accessControl: accessControl, auditor: auditor),
      mcp: MCPAccessStage(
        clients: clients, accessControl: accessControl, auditor: auditor,
        exposure: { exposure.value }, allowsStdioBridge: { allowsStdioBridge.value }),
      gates: RouteGates.stage(context: host),
      body)
  }

  /// A JSON-RPC request to the MCP route.
  func post(
    port: Int, token: String? = nil, headers: [String: String] = [:], path: String = path
  ) async throws -> TestHTTPServer.Reply {
    try await send(port: port, method: "POST", token: token, headers: headers, path: path)
  }

  /// The status alone, for a line that asserts nothing else.
  func status(
    port: Int, method: String = "POST", token: String? = nil, headers: [String: String] = [:],
    path: String = path
  ) async throws -> Int {
    try await send(port: port, method: method, token: token, headers: headers, path: path).status
  }

  func send(
    port: Int, method: String, token: String? = nil, headers: [String: String] = [:],
    path: String = path
  ) async throws -> TestHTTPServer.Reply {
    var headers = headers
    if let token { headers["Authorization"] = "Bearer \(token)" }
    return try await TestHTTPServer.send(
      port: port, method: method, path: path, headers: headers,
      body: method == "POST"
        ? Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8) : nil)
  }
}

extension Locked {
  func set(_ new: State) { withLock { $0 = new } }
}
