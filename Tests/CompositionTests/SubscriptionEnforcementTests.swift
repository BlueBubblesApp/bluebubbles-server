//  SubscriptionEnforcementTests
//  A paid feature is refused by the interface that performs it, whoever asked.
//
//  Every paid route's shipping handler is called directly, past the HTTP stage that would have
//  refused it, on a server with no license. That is what any other way in does: an MCP tool, the
//  app, whatever is added next. A handler that answers anything but `SubscriptionRequired` has
//  reached an interface that gives the feature away.
//
//  The routes come from the route table, so a new paid route is covered by being declared.

import BBHTTPAPI
import BBInterfaces
import BBLicenseModel
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("A paid feature is refused below every entrance")
struct SubscriptionEnforcementTests {

  /// Enough for every paid route to get past reading its request.
  private static func body(file: String) throws -> Data {
    let fields: [String: Any] = [
      "chatGuid": "any;-;someone@example.com", "message": "BB test", "text": "BB test",
      "scheduledFor": Date().addingTimeInterval(86_400).timeIntervalSince1970 * 1000,
      "selectedMessageGuid": "message", "title": "BB test", "options": ["a", "b"],
      "optionIds": ["a"], "url": "https://example.com", "fields": ["a": "b"],
      "balloonBundleId": "com.example.app", "filePath": file, "name": "BB test",
      "description": "a cat", "identifiers": ["a"], "category": 0, "confirm": true,
      "indefinite": true, "address": "someone@example.com", "callUUID": "call",
    ]
    return try JSONSerialization.data(withJSONObject: fields)
  }

  @Test("Every paid route's handler is refused without a license, with no HTTP stage in front")
  func everyPaidHandler() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let registry = await ServerComposition.buildHandlers(
      context: context, authMode: .both, codecs: .legacyOnly())
    let file = try context.uploads.stage(Data("BB".utf8), named: "test.png")
    let body = try Self.body(file: file)
    var driven = 0

    for group in AdditiveRoutes.all.map(\.group) where group.feature != nil {
      // A route that restarts an app on this Mac is never driven by a test. Its work is the
      // server's own (`ApplicationRestartCoordinator`), which the app does for nothing.
      for route in group.routes where !route.disruptsHost {
        let handler = try #require(registry.handler(for: route.handlerID))
        let request = APIRequestContext(
          method: route.method, path: route.path,
          pathParameters: [
            "guid": "any;-;someone@example.com", "id": "a", "group_uuid": "a", "call_uuid": "a",
          ],
          headers: ["content-type": "application/json"], routeTemplate: route.path, body: body)
        do {
          _ = try await handler(request)
          Issue.record("\(route.handlerID.rawValue) ran without a license")
        } catch let refused as SubscriptionRequired {
          #expect(refused.refusal == .noLicense)
          #expect(refused.required == group.feature?.minimumTier)
        } catch {
          Issue.record("\(route.handlerID.rawValue) was refused for something else: \(error)")
        }
        driven += 1
      }
    }
    #expect(driven >= 45, "only \(driven) paid routes were driven")
  }

  /// v1 is free forever, and three of its routes share an interface with paid ones.
  @Test("The three v1 FaceTime routes are never asked for a license")
  func v1FaceTimeIsFree() async throws {
    let context = try await AppContextFixture.make()
    let v1 = await context.faceTimeInterface().v1
    // No helper is connected, so each stops there: past where a license would have been asked.
    await #expect(throws: InterfaceError.self) { try await v1.newSession() }
    await #expect(throws: InterfaceError.self) { try await v1.answer(callUUID: "a") }
    await #expect(throws: InterfaceError.self) { try await v1.leave(callUUID: "a") }
  }
}
