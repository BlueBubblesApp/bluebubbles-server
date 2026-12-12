//  MountDecisionTests
//  What decides the router's shape is settled at assembly, and nothing live can move it.
//
//  `ServerComposition.routeGroups(settings:)` reads settings once, when the composition is
//  built. A setting that applies live and is read there would mount a group on its value at
//  launch and leave it that way, whatever the setting says afterwards: switched on, its paths
//  404 until a restart nobody is asked for. So these flip every setting that is NOT
//  `application: .composition` and require the mounted groups not to move, and then show
//  the live FaceTime switch opening and closing its v2 routes on a router that was built once.

import BBAuth
import BBHTTPAPI
import BBPersistence
import BBRouteContract
import BBSettings
import BBTestHTTP
import BBTestSupport
import Foundation
import Testing

@testable import BBHandlers
@testable import BBInterfaces
@testable import BlueBubblesServerCore

@Suite("Mount decisions", .serialized)
struct MountDecisionTests {

  private func mounted(_ settings: SettingsStore) async -> [String] {
    await ServerComposition.routeGroups(settings: settings).map { "\($0.name)|\($0.apiVersion)" }
  }

  /// A value different from `current` that the setting accepts, or nil when there is no
  /// obvious one. Toggles and pickers are the shapes a mount decision could branch on.
  private func alternative(to current: SettingBox, of setting: AnySetting) -> SettingBox? {
    if let flag = current.boolValue { return .bool(!flag) }
    if case .picker(let options) = setting.presentation.control,
      let other = options.first(where: { $0.value != current.stringValue })
    {
      return .string(other.value)
    }
    return nil
  }

  @Test("No setting that applies live changes which groups are mounted")
  func liveSettingsDoNotMount() async throws {
    let settings = try await TestSettings.store()
    let baseline = await mounted(settings)
    var flipped = 0

    for setting in Settings.all where setting.application != .composition {
      let current = await setting.read(settings)
      guard let other = alternative(to: current, of: setting) else { continue }
      // A value the setting refuses is not a configuration a server can be in.
      guard (try? await setting.write(settings, other)) != nil else { continue }
      flipped += 1
      let after = await mounted(settings)
      #expect(
        after == baseline,
        """
        \(setting.key) applies live but changes the mounted route groups. Gate the routes \
        on it with a `RouteGate` instead, or declare it `application: .composition`.
        """)
      try await setting.write(settings, current)
    }
    // The FaceTime switches alone are three; a sweep that flipped nothing proved nothing.
    #expect(flipped >= 20, "only \(flipped) live settings could be flipped")
  }

  /// The sweep above is only worth something if a mount-deciding setting WOULD be seen.
  @Test("A composition-time setting does move the mounted groups")
  func compositionSettingsAreSeen() async throws {
    let settings = try await TestSettings.store()
    let baseline = await mounted(settings)
    try await settings.set(Features.findMy.setting, to: true)
    #expect(await mounted(settings) != baseline)
    #expect(Features.findMy.setting.application == .composition)
  }

  @Test("The FaceTime groups are mounted whatever the FaceTime switches say")
  func faceTimeIsMountedEverywhere() async throws {
    let settings = try await TestSettings.store()
    let names = Set(await ServerComposition.routeGroups(settings: settings).map(\.name))
    #expect(names.contains(AdditiveRoutes.faceTime.name))
    #expect(names.contains(AdditiveRoutes.faceTimeIncoming.name))
  }

  // MARK: - The switch, live, on a router built once

  private struct Host: SettingsProviding, InterfaceProviding, MCPEndpointProviding {
    let settings: SettingsStore
    func mcpEndpoint() async -> (any MCPEndpointServing)? { nil }
    func interfaces() async -> ServerInterfaces? { nil }
    func requireInterfaces() async throws -> ServerInterfaces {
      throw InterfaceError.unavailable("no interfaces in this test")
    }
  }

  /// An answer the route's declaration accepts, so the DEBUG response check passes it: the
  /// declared shape's own example, or an empty object for a route that declares none.
  static func answer(declared: ResponseDeclaration?) -> RouteResult {
    guard let shape = declared?.shapes.first else { return .data(.object([:])) }
    return .encoded(shape.example)
  }

  @Test("Turning FaceTime on opens the v2 routes without a restart, and off closes them")
  func faceTimeSwitchAppliesLive() async throws {
    let host = Host(settings: try await TestSettings.store())
    // The groups exactly as a default server's composition chooses them, mounted once.
    let groups = await ServerComposition.routeGroups(settings: host.settings)
    let handlers = TestHTTPServer.registry(
      groups.flatMap(\.routes).map { route in
        (route.handlerID, { _ in Self.answer(declared: route.response) } as RouteHandler)
      })

    try await TestHTTPServer.run(
      registry: handlers, groups: groups,
      authentication: .alwaysAuthenticates(),
      // The MCP group is among the default groups, and cannot be mounted without its stage.
      mcp: MCPAccessStage(
        clients: MCPClientRegistry(
          store: MCPClientStore(
            database: try AppDatabase.inMemory(contributors: [MCPClientSchema.self]))),
        accessControl: AccessControlService(), exposure: { .thisMac }),
      gates: RouteGates.stage(context: host)
    ) { port in
      func link() async throws -> Int {
        try await TestHTTPServer.send(
          port: port, method: "POST", path: "/api/v2/facetime/link", body: Data("{}".utf8)
        ).status
      }
      // Off by default: the route exists and refuses, naming the setting.
      #expect(try await link() == 403)
      try await host.settings.set(Settings.enableFaceTimePrivateAPI, to: true)
      #expect(try await link() == 200)
      try await host.settings.set(Settings.enableFaceTimePrivateAPI, to: false)
      #expect(try await link() == 403)
    }
  }
}
