//  ShippingHandlerRegistryTests
//  The registry the server ships with has a controller for every route it mounts.
//
//  Nothing fills a missing controller in production, so `RunningServer.start` refuses to
//  start while one is missing. That makes this the test that keeps the server starting: it
//  builds the shipping registry in every configuration that changes what is mounted and
//  requires the mount check to find nothing, so a route added to the table without its
//  controller fails here rather than at somebody's launch.

import BBEvents
import BBHTTPAPI
import BBSettings
import Testing

@testable import BlueBubblesServerCore

@Suite("Shipping handler registry")
struct ShippingHandlerRegistryTests {

  /// Every combination of the inputs a `MountCondition` reads.
  private static let configurations: [(AuthMode, CodecNegotiator, Set<String>)] = {
    let everyFlag = Set(Features.all.map(\.id))
    var all: [(AuthMode, CodecNegotiator, Set<String>)] = []
    for mode in [AuthMode.password, .token, .both] {
      for codecs in [CodecNegotiator.legacyOnly(), .full(preference: .sealedV2)] {
        for features in [Set<String>(), everyFlag] {
          all.append((mode, codecs, features))
        }
      }
    }
    return all
  }()

  @Test("Every mounted route has a controller, in every configuration")
  func noRouteLacksAController() async throws {
    let context = try await AppContextFixture.make()
    for (mode, codecs, features) in Self.configurations {
      let groups = await ServerComposition.routeGroups(
        authMode: mode, codecs: codecs, features: features)
      let registry = await ServerComposition.buildHandlers(
        context: context, authMode: mode, codecs: codecs)
      let missing = registry.missing(for: RouteTable.alwaysMounted + groups)
      #expect(
        missing.isEmpty,
        """
        \(mode) / \(codecs.serverPreference.rawValue) / flags \(features.sorted()): \
        no controller for \(missing.map(\.rawValue))
        """)
    }
  }

  /// A handler handed the interfaces (`register(_:reading:_:)`) relies on its route having
  /// refused a request the database cannot serve, so the route has to say `.chatDatabase`:
  /// otherwise the 503 is the handler's again rather than the table's.
  @Test("Every handler that reads chat.db sits on a route that declares it, in every configuration")
  func everyDatabaseReadIsDeclared() async throws {
    let context = try await AppContextFixture.make()
    for (mode, codecs, features) in Self.configurations {
      let groups = await ServerComposition.routeGroups(
        authMode: mode, codecs: codecs, features: features)
      let registry = await ServerComposition.buildHandlers(
        context: context, authMode: mode, codecs: codecs)
      let undeclared = registry.undeclaredRequirements(for: RouteTable.alwaysMounted + groups)
      #expect(
        undeclared.isEmpty,
        "\(mode): routes read chat.db without declaring it: \(undeclared.map(\.rawValue))")
    }
  }
}
