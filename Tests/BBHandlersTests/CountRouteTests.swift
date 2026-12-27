//  CountRouteTests
//  Each of the three message count routes counts what its path says.
//
//  The three share one handler body, told apart only by two options: `/message/count/me`
//  counts what the account sent, and `/message/count/updated` brackets the delivered and
//  read dates instead of the sent one. The recorded fixtures compare the shape of the answer
//  and not the number in it, so a route that counted the wrong thing would still match them.
//  Each total here is held to the count of the query that route is meant to ask.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBHTTPAPI
import BBHandlers
import BBIMessage
import BBInterfaces
import BBMedia
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Message count routes", .removingChatDBCopies)
struct CountRouteTests {

  private struct Host: InterfaceProviding {
    let built: ServerInterfaces
    func interfaces() async -> ServerInterfaces? { built }
  }

  /// The handlers over the committed fixture database, and its count reader to compare with.
  private func fixture() async throws -> (HandlerRegistry, CountReads) {
    let path = try CommittedChatDB.copy()
    let database = try ReadOnlyDatabase(path: path.path)
    let profile = try await SchemaProfile.detect(in: database, osMajorVersion: 14)
    let repository = ChatDatabase(database: database, profile: profile)
    let serializer = MessageSerializer()

    var registry = HandlerRegistry()
    ReadHandlers.register(
      into: &registry,
      context: Host(
        built: ServerInterfaces(
          message: MessageInterfaces(
            subscription: .unenforced, chatDatabase: repository, serializer: serializer,
            staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender),
          chat: ChatInterface(
            subscription: .unenforced, chatDatabase: repository, serializer: serializer,
            appleScript: InterfaceFixtures.noSender),
          handle: HandleInterface(chatDatabase: repository),
          attachment: AttachmentInterface(chatDatabase: repository))
      )
    )
    return (registry, repository.countReads)
  }

  private func total(
    _ id: HandlerID, path: String, _ parameters: [String: String], in registry: HandlerRegistry
  ) async throws -> Int? {
    let handler = try #require(registry.handler(for: id))
    let response = try await handler(
      APIRequestContext(method: .get, path: path, queryParameters: parameters))
    guard case .data(let data, _, _) = response else {
      Issue.record("expected a data response, got \(response)")
      return nil
    }
    return data?["total"]?.intValue
  }

  @Test("The bare count counts every message in the window")
  func bareCount() async throws {
    let (registry, counts) = try await fixture()
    let expected = try await counts.messageCount(MessageQuery(minRowID: 2))
    #expect(expected > 0)
    #expect(
      try await total(
        .messageCount, path: "/api/v1/message/count", ["minRowId": "2"], in: registry)
        == expected)
  }

  @Test("count/me counts only what the account sent, in the chat named")
  func sentCount() async throws {
    let (registry, counts) = try await fixture()
    let chat = "iMessage;-;+12025550143"
    let expected = try await counts.messageCount(
      MessageQuery(chatGUID: chat, onlyFromMe: true))
    let everything = try await counts.messageCount(MessageQuery(chatGUID: chat))
    #expect(expected != everything, "the fixture chat has messages in both directions")
    #expect(
      try await total(
        .messageSentCount, path: "/api/v1/message/count/me", ["chatGuid": chat],
        in: registry) == expected)
  }

  @Test("count/updated brackets the delivered and read dates, not the sent one")
  func updatedCount() async throws {
    let (registry, counts) = try await fixture()
    let after = Date(timeIntervalSince1970: 0)
    let expected = try await counts.messageCount(
      MessageQuery(after: after, maxRowID: 1_000, dateField: .updated))
    let created = try await counts.messageCount(MessageQuery(after: after, maxRowID: 1_000))
    // The fixture has sent dates and no delivered or read ones, so the two differ.
    #expect(expected != created)
    #expect(
      try await total(
        .messageCountUpdated, path: "/api/v1/message/count/updated",
        ["after": "0", "maxRowId": "1000"], in: registry) == expected)
  }
}
