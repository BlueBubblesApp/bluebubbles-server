//  ContactRouteRequirementTests
//  What the contact routes answer on a server that cannot read chat.db.
//
//  The contact handlers read only `app.db` and the address book, through the one contact
//  interface, so nothing in them needs Full Disk Access, and the reference answers its
//  contact routes without it. What a client sees is therefore the route table's decision
//  alone, and this holds it through a real router: no contact group, v1 or v2, declares
//  `.chatDatabase`, and every one answers on a server whose message database is unreadable.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBInterfaces
import BBPersistence
import BBSerialization
import BBTestHTTP
import Foundation
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("Contact routes without chat.db")
struct ContactRouteRequirementTests {

  /// A server whose message database cannot be read, with a contact index of its own.
  private struct NoFullDiskAccess: InterfaceProviding, ContactInterfaceProviding {
    let contactInterface: ContactInterface
    func interfaces() async -> ServerInterfaces? { nil }
  }

  private static func host() throws -> NoFullDiskAccess {
    NoFullDiskAccess(
      contactInterface: ContactInterface(
        index: ContactIndex(
          database: try AppDatabase.inMemory(contributors: [ContactsSchema.self])),
        avatars: ContactAvatarStore(
          directory: FileManager.default.temporaryDirectory.appendingPathComponent(
            "bb-contact-requirement-\(UUID().uuidString)", isDirectory: true))))
  }

  @Test("No contact route, v1 or v2, declares chat.db")
  func declarations() {
    for group in [RouteTable.contact, AdditiveRoutes.contactList, AdditiveRoutes.contactAvatar] {
      for route in group.routes {
        #expect(
          !group.resolve(route).requirements.contains(.chatDatabase),
          "\(route.method.rawValue) \(group.name) \(route.path)")
      }
    }
  }

  @Test("Without chat.db, the v1 and v2 contact routes answer")
  func throughTheRouter() async throws {
    let host = try Self.host()
    var registry = HandlerRegistry()
    ContactHandlers.register(into: &registry, context: host)
    ContactSyncHandlers.register(into: &registry, context: host)
    PlaceholderHandlers.fill(
      into: &registry,
      groups: RouteTable.groups + [AdditiveRoutes.contactList, AdditiveRoutes.contactAvatar])

    try await TestHTTPServer.run(
      registry: registry,
      groups: [AdditiveRoutes.contactList, AdditiveRoutes.contactAvatar],
      authentication: .alwaysAuthenticates(),
      chatDatabase: .reading(host)
    ) { port in
      let v1 = try await TestHTTPServer.send(port: port, path: "/api/v1/contact")
      #expect(v1.status == 200)
      #expect(try v1.json()["data"] == .array([]))
      #expect(try v1.json()["error"] == nil)

      let query = try await TestHTTPServer.send(
        port: port, method: "POST", path: "/api/v1/contact/query",
        body: Data(#"{"addresses":["someone@example.com"]}"#.utf8))
      #expect(query.status == 200)
      #expect(try query.json()["data"] == .array([]))

      let v2 = try await TestHTTPServer.send(port: port, path: "/api/v2/contact")
      #expect(v2.status == 200)
      #expect(try v2.json()["data"] == .array([]))

      let picture = try await TestHTTPServer.send(
        port: port, path: "/api/v2/contact/nobody/avatar")
      #expect(picture.status == 404, "refused for the contact, not for the database")
    }
  }
}
