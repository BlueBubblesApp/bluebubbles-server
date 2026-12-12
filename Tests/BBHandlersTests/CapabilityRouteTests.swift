//  CapabilityRouteTests
//  `GET /api/v2/server/capabilities` through a real router, on the server that most needs to
//  ask it: no helper, no readable chat.db, no license.
//
//  The route declares no `.privateAPI` and no `.chatDatabase`, and is not gated on a tier,
//  because gating the answer to "what is refused here" on the things it reports would be a
//  closed loop. Each stage below is set to refuse, and the route still answers.
//
//  Synthetic values only (`TestDataPolicyTests`).

import BBCore
import BBHandlers
import BBInterfaces
import BBLicenseModel
import BBPrivateAPICatalog
import BBTestHTTP
import Foundation
import Testing

@testable import BBHTTPAPI

@Suite("Capability route")
struct CapabilityRouteTests {

  /// A server with nothing: no helper, no message database, no license.
  private struct NothingConnected: CapabilityReportProviding {
    func capabilityReport() async -> CapabilityReport {
      await CapabilityReport.current(
        helper: nil, messageDatabaseReadable: false, license: .none, macOSMajor: 15)
    }
  }

  @Test("Declared free, with no Private API, chat.db or tier requirement, under messages:read")
  func declaration() throws {
    let group = AdditiveRoutes.capabilities
    let route = try #require(group.routes.first { $0.handlerID == .serverCapabilities })
    let resolved = group.resolve(route)
    #expect(route.method == .get)
    #expect(route.path == "capabilities")
    #expect(group.prefix == "server")
    #expect(!resolved.requirements.contains(.privateAPI))
    #expect(!resolved.requirements.contains(.chatDatabase))
    #expect(resolved.tierFloor == nil)
    #expect(route.scope == .messagesRead)
    #expect(
      AdditiveRoutes.all.contains {
        $0.group.name == group.name && $0.condition == .always
      })
  }

  @Test("Answers 200 with the report while every stage it could be refused by is closed")
  func throughTheRouter() async throws {
    var registry = HandlerRegistry()
    AdminHandlers.registerCapabilities(into: &registry, context: NothingConnected())
    PlaceholderHandlers.fill(into: &registry, groups: RouteTable.groups)

    try await TestHTTPServer.run(
      registry: registry,
      groups: [AdditiveRoutes.capabilities],
      authentication: .alwaysAuthenticates(),
      privateAPI: PrivateAPIStage(isConnected: { false }),
      chatDatabase: ChatDatabaseStage { throw InterfaceError.unavailable("no chat.db") }
    ) { port in
      let reply = try await TestHTTPServer.send(port: port, path: "/api/v2/server/capabilities")
      #expect(reply.status == 200)
      let json = try reply.json()
      #expect(json["error"] == nil)
      let data = try #require(json["data"])
      #expect(data["macos_major"] == .int(15))
      #expect(data["server"]?["messages_helper_connected"] == .bool(false))
      #expect(data["server"]?["message_database_readable"] == .bool(false))
      let rows = try #require(data["capabilities"]?.arrayValue)
      #expect(rows.count == PrivateAPICapability.all.count)
      let polls = try #require(rows.first { $0["id"] == .string("polls") })
      #expect(
        polls["reasons"]
          == .array(
            ["needs_newer_macos", "needs_private_api", "needs_subscription"].map(
              JSONValue.string)))
      #expect(polls["subscription_refusal"] == .string("no_license"))
    }
  }
}
