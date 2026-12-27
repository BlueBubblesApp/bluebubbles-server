//  ContactAvatarRouteTests
//  An `avatar` uploaded through the v1 contact routes comes back from the v1 contact reads.
//
//  Through the registered handlers, body in and envelope data out, because the field crosses
//  three layers on the way: the handler's batch wrapping, the draft the interface is handed,
//  and the serializer's `avatar` key. Each has a test of its own, and none of them would
//  notice the handler not passing the field on.
//
//  The reference answers a create and an update with an EMPTY `avatar`, and the reads with
//  the picture only when `extraProperties` asks. Both halves are asserted, since a server
//  that helpfully returned the picture on the write would be adding megabytes to every sync.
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

@Suite("Contact avatars over the v1 routes")
struct ContactAvatarRouteTests {

  /// The contact routes need no message database: the host vends the contact interface
  /// and nothing else.
  private struct Host: ContactInterfaceProviding {
    let contactInterface: ContactInterface
  }

  /// The contact routes over an empty index, with the pictures in a directory of their own.
  private final class Routes {
    let registry: HandlerRegistry
    let directory: URL

    init() async throws {
      let appDatabase = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
      directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-contact-avatar-routes-\(UUID().uuidString)", isDirectory: true)

      let host = Host(
        contactInterface: ContactInterface(
          index: ContactIndex(database: appDatabase),
          avatars: ContactAvatarStore(directory: directory)))
      var registry = HandlerRegistry()
      ContactHandlers.register(into: &registry, context: host)
      self.registry = registry
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// The envelope's `data` for one request.
    func data(
      _ id: HandlerID, _ method: HTTPMethod, body: String? = nil,
      query: [String: String] = [:], path: [String: String] = [:]
    ) async throws -> JSONValue? {
      let handler = try #require(registry.handler(for: id))
      let response = try await handler(
        APIRequestContext(
          method: method, path: "/api/v1/contact", queryParameters: query, pathParameters: path,
          headers: ["content-type": "application/json"], body: body.map { Data($0.utf8) }))
      guard case .data(let data, _, _) = response else {
        Issue.record("expected an enveloped answer, got \(response)")
        return nil
      }
      return data
    }
  }

  /// A PNG as far as its leading bytes go.
  private static func picture(_ fill: UInt8) -> String {
    (Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: fill, count: 48))
      .base64EncodedString()
  }

  private static func entry(avatar: String?) -> String {
    let field = avatar.map { #","avatar":"\#($0)""# } ?? ""
    return
      #"{"firstName":"Ada","phoneNumbers":["+12025550143"],"externalId":"client-store-1"\#(field)}"#
  }

  @Test("A picture posted with a contact is on the list, the query and the external lookup")
  func createdPictureIsReadBack() async throws {
    let routes = try await Routes()
    let picture = Self.picture(1)

    let created = try await routes.data(
      .contactCreate, .post, body: Self.entry(avatar: picture))
    // The write answers with the contact and no picture.
    #expect(created?[0]?["avatar"] == .string(""))
    #expect(created?[0]?["sourceType"] == .string("db"))

    let listed = try await routes.data(.contactList, .get, query: ["extraProperties": "avatar"])
    #expect(listed?[0]?["avatar"] == .string(picture))

    let queried = try await routes.data(
      .contactQuery, .post,
      body: #"{"addresses":["+12025550143"],"extraProperties":["avatar"]}"#)
    #expect(queried?[0]?["avatar"] == .string(picture))

    let external = try await routes.data(
      .contactFindByExternalID, .get, query: ["extraProperties": "avatar"],
      path: ["externalId": "client-store-1"])
    #expect(external?["avatar"] == .string(picture))
  }

  @Test("No read carries a picture it was not asked for")
  func pictureIsOptIn() async throws {
    let routes = try await Routes()
    _ = try await routes.data(.contactCreate, .post, body: Self.entry(avatar: Self.picture(2)))

    let listed = try await routes.data(.contactList, .get)
    #expect(listed?[0]?["avatar"] == .string(""))
    let queried = try await routes.data(
      .contactQuery, .post, body: #"{"addresses":["+12025550143"]}"#)
    #expect(queried?[0]?["avatar"] == .string(""))
    let external = try await routes.data(
      .contactFindByExternalID, .get, path: ["externalId": "client-store-1"])
    #expect(external?["avatar"] == .string(""))
  }

  @Test("A batch re-sent without avatars keeps them; an update replaces one")
  func resendAndUpdate() async throws {
    let routes = try await Routes()
    let first = Self.picture(3)
    let second = Self.picture(4)
    let created = try await routes.data(
      .contactCreate, .post, body: "[\(Self.entry(avatar: first))]")
    let id = try #require(created?[0]?["id"]?.stringValue)

    // The same address book again, as a sync sends it: no pictures this time.
    _ = try await routes.data(.contactCreate, .post, body: "[\(Self.entry(avatar: nil))]")
    var listed = try await routes.data(.contactList, .get, query: ["extraProperties": "avatar"])
    #expect(listed?.arrayValue?.count == 1)
    #expect(listed?[0]?["avatar"] == .string(first))

    let updated = try await routes.data(
      .contactUpdate, .put, body: Self.entry(avatar: second), path: ["id": id])
    #expect(updated?[0]?["avatar"] == .string(""))
    listed = try await routes.data(.contactList, .get, query: ["extraProperties": "avatar"])
    #expect(listed?[0]?["avatar"] == .string(second))

    // The batch form of the same route, with the id in the entry and an empty picture.
    let cleared =
      #"[{"id":"\#(id)","firstName":"Ada","phoneNumbers":["+12025550143"],"avatar":""}]"#
    _ = try await routes.data(.contactUpdate, .put, body: cleared)
    listed = try await routes.data(.contactList, .get, query: ["extraProperties": "avatar"])
    #expect(listed?[0]?["avatar"] == .string(""))
  }

  @Test("A picture that is not an image leaves the contact created and the batch clean")
  func refusedPictureKeepsTheContact() async throws {
    let routes = try await Routes()
    let text = Data("not a picture".utf8).base64EncodedString()
    let handler = try #require(routes.registry.handler(for: .contactCreate))
    let response = try await handler(
      APIRequestContext(
        method: .post, path: "/api/v1/contact",
        headers: ["content-type": "application/json"],
        body: Data(Self.entry(avatar: text).utf8)))

    guard case .data(let data, let metadata, _) = response else {
      Issue.record("expected an enveloped answer, got \(response)")
      return
    }
    #expect(data?.arrayValue?.count == 1)
    // No `metadata.errors`: the reference would have taken this contact.
    #expect(metadata == nil)
  }
}
