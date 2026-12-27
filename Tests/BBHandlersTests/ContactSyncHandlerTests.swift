//  ContactSyncHandlerTests
//  The v2 contact routes as a client meets them: the list's 304 and its metadata, a
//  picture's tag and its 304, the upload's refusals, and the shapes the document declares.
//
//  Driven over a real index and a picture store in a directory of this test's own. What the
//  interface decides is `ContactSyncInterfaceTests`; here it is what only the handler does:
//  reading `If-None-Match`, choosing the tag, refusing `extraProperties`, and answering a
//  current picture without opening its file.

import BBContacts
import BBCore
import BBHTTPAPI
import BBInterfaces
import BBOpenAPI
import BBPersistence
import Foundation
import GRDB
import Testing

@testable import BBHandlers

private let picture =
  Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 64)

private struct Fixture {
  let index: ContactIndex
  let directory: URL
  let contacts: ContactInterface

  init() async throws {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    index = ContactIndex(database: database)
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-contact-routes-\(UUID().uuidString)", isDirectory: true)
    contacts = ContactInterface(index: index, avatars: ContactAvatarStore(directory: directory))
    try await index.upsert([
      ContactRecord(
        id: "local-1", source: .local, firstName: "Sam", nickname: "S", birthday: "1990-01-01",
        phoneNumbers: ["+12025550143"], emailAddresses: ["someone@example.com"]),
      ContactRecord(
        id: "local-2", source: .local, firstName: "Alex", phoneNumbers: ["+12025550144"]),
      ContactRecord(
        id: "macos:book-1", source: .macOS, firstName: "Robin", externalID: "book-1",
        phoneNumbers: ["+12025550145"], hasAvatar: true),
    ])
  }

  func cleanUp() { try? FileManager.default.removeItem(at: directory) }

  func list(
    query: [String: String] = [:], ifNoneMatch: String? = nil
  ) async throws -> RouteResult {
    try await ContactSyncHandlers.contactListV2(
      APIRequestContext(
        method: .get, path: "/api/v2/contact", queryParameters: query,
        headers: ifNoneMatch.map { ["If-None-Match": $0] } ?? [:]),
      contacts: contacts.reader)
  }

  func avatar(_ id: String, ifNoneMatch: String? = nil) async throws -> RouteResult {
    try await ContactSyncHandlers.contactAvatar(
      APIRequestContext(
        method: .get, path: "/api/v2/contact/\(id)/avatar", pathParameters: ["id": id],
        headers: ifNoneMatch.map { ["if-none-match": $0] } ?? [:]),
      contacts: contacts.reader)
  }

  func upload(_ id: String, body: Data?) async throws -> RouteResult {
    try await ContactSyncHandlers.contactAvatarUpload(
      APIRequestContext(
        method: .put, path: "/api/v2/contact/\(id)/avatar", pathParameters: ["id": id],
        body: body),
      contacts: contacts.writer)
  }
}

/// A listing's rows, metadata and validators, or nil with an issue recorded.
private func listing(
  _ result: RouteResult, sourceLocation: SourceLocation = #_sourceLocation
) -> (rows: [JSONValue], metadata: [String: JSONValue], validation: CacheValidation)? {
  guard case .cached(.encodedList(let rows, .object(let metadata)?), let validation) = result
  else {
    Issue.record("expected a cached listing, got \(result)", sourceLocation: sourceLocation)
    return nil
  }
  return (rows.map(\.json), metadata, validation)
}

@Suite("GET /api/v2/contact")
struct ContactListRouteTests {

  @Test("The list carries its window, the total and the revision, and no pictures")
  func listShape() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let revision = try await fixture.contacts.reader.listRevision()

    let answer = try #require(listing(try await fixture.list(query: ["limit": "2"])))

    #expect(answer.rows.count == 2)
    #expect(answer.rows.allSatisfy { $0["avatar"] == nil })
    #expect(answer.rows.allSatisfy { $0["updatedAt"]?.intValue != nil })
    #expect(
      answer.metadata == [
        "offset": .int(0), "limit": .int(2), "count": .int(2), "total": .int(3),
        "revision": .string(revision),
      ])
    #expect(answer.validation.entityTag == "W/\"\(revision)-0-2\"")
    #expect(answer.validation.cacheControl == "private, no-cache")
  }

  @Test("The default page is a thousand, and the window is clamped like v1's")
  func paging() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }

    let whole = try #require(listing(try await fixture.list()))
    #expect(whole.metadata["limit"] == .int(1000))
    #expect(whole.rows.count == 3)

    let clamped = try #require(
      listing(try await fixture.list(query: ["limit": "5000", "offset": "2"])))
    #expect(clamped.metadata["limit"] == .int(1000))
    #expect(clamped.metadata["offset"] == .int(2))
    #expect(clamped.rows.count == 1)
    #expect(clamped.metadata["total"] == .int(3))
  }

  @Test("The same page with its tag is a 304; another page, or a changed list, is not")
  func revalidation() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let first = try #require(listing(try await fixture.list()))

    guard
      case .notModified(let repeated) = try await fixture.list(
        ifNoneMatch: first.validation.entityTag)
    else {
      Issue.record("an unchanged list was sent again")
      return
    }
    #expect(repeated == first.validation)

    // The first page's tag does not vouch for the second.
    guard
      case .cached = try await fixture.list(
        query: ["offset": "1"], ifNoneMatch: first.validation.entityTag)
    else {
      Issue.record("a different page answered 304 for the first page's tag")
      return
    }

    try await fixture.contacts.writer.setEnabled(false, ids: ["local-2"])
    let changed = try #require(
      listing(try await fixture.list(ifNoneMatch: first.validation.entityTag)))
    #expect(changed.rows.count == 2)
    #expect(changed.validation != first.validation)
    #expect(changed.metadata["revision"] != first.metadata["revision"])
  }

  @Test("`extraProperties` is refused rather than accepted and ignored")
  func extraPropertiesIsRefused() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    await #expect(throws: BadRequest.self) {
      try await fixture.list(query: ["extraProperties": "avatar"])
    }
  }

  @Test("An entry emits the fields the document declares for it")
  func entryMatchesTheDocument() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let body = try #require(ResponseBodies.byHandler[.contactListV2])
    let properties = try #require(body.variants.first?.properties)
    let declared = Set(properties.map(\.name))
    let required = Set(properties.filter(\.isRequired).map(\.name))

    let answer = try #require(listing(try await fixture.list()))
    for row in answer.rows {
      guard case .object(let members) = row else {
        Issue.record("expected an object")
        continue
      }
      let emitted = Set(members.keys)
      #expect(emitted.isSubset(of: declared), "undeclared: \(emitted.subtracting(declared))")
      #expect(required.isSubset(of: emitted), "missing: \(required.subtracting(emitted))")
    }
    // The two optional fields are exercised, not merely permitted: one entry has both.
    #expect(answer.rows.contains { $0["nickname"] != nil && $0["birthday"] != nil })
    #expect(answer.rows.contains { $0["nickname"] == nil })
  }
}

@Suite("The v2 contact picture routes")
struct ContactPictureRouteTests {

  @Test("An uploaded picture is served with its digest as the tag, and revalidated")
  func uploadedPictureIsServed() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let hash = ContactAvatarStore.hash(of: picture)
    _ = try await fixture.upload("local-1", body: picture)

    guard
      case .cached(.bytes(let data, let contentType), let validation) =
        try await fixture.avatar("local-1")
    else {
      Issue.record("expected the picture's bytes")
      return
    }
    #expect(data == picture)
    #expect(contentType == "image/png")
    #expect(validation.entityTag == "W/\"\(hash)\"")
    #expect(validation.cacheControl == "private, no-cache")

    // By address too, and with a stale tag the picture is sent again.
    guard case .cached = try await fixture.avatar("+12025550143", ifNoneMatch: "W/\"stale\"")
    else {
      Issue.record("a stale tag was answered 304")
      return
    }
  }

  @Test("A current copy of an uploaded picture is answered without reading its file")
  func currentCopyNeedsNoFileRead() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let hash = ContactAvatarStore.hash(of: picture)
    _ = try await fixture.upload("local-1", body: picture)
    // With the file gone, only an answer taken from the contact's row can be a 304.
    try FileManager.default.removeItem(at: fixture.directory.appendingPathComponent(hash))

    guard
      case .notModified(let validation) = try await fixture.avatar(
        "local-1", ifNoneMatch: "W/\"\(hash)\"")
    else {
      Issue.record("a current copy was not answered 304 from the row")
      return
    }
    #expect(validation.entityTag == "W/\"\(hash)\"")
    #expect(validation.cacheControl == "private, no-cache")
  }

  @Test("A switched-off contact, and a contact with no picture, are not served")
  func notServed() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    _ = try await fixture.upload("local-1", body: picture)
    try await fixture.contacts.writer.setEnabled(false, ids: ["local-1"])

    for id in ["local-1", "+12025550143", "local-2", "nobody"] {
      do {
        _ = try await fixture.avatar(id)
        Issue.record("\(id) was served")
      } catch let error as InterfaceError {
        #expect(error.status == 404, "\(id) answered \(error.status)")
      }
    }
  }

  @Test("An upload answers with the digest of the bytes it was sent")
  func uploadAnswer() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }

    guard case .encoded(let shape, _) = try await fixture.upload("local-1", body: picture) else {
      Issue.record("expected the declared shape")
      return
    }
    let data = shape.json
    #expect(data["id"] == .string("local-1"))
    #expect(data["hasAvatar"] == .bool(true))
    #expect(data["avatarHash"] == .string(ContactAvatarStore.hash(of: picture)))
    #expect(data["updatedAt"]?.intValue != nil)
  }

  @Test("An upload with no body, bytes that are no image, or an address-book contact is a 400")
  func uploadRefusals() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }

    await #expect(throws: BadRequest.self) { try await fixture.upload("local-1", body: nil) }
    await #expect(throws: BadRequest.self) { try await fixture.upload("local-1", body: Data()) }

    for (id, body) in [("local-1", Data("{\"avatar\":\"aGVsbG8=\"}".utf8)), ("book-1", picture)] {
      do {
        _ = try await fixture.upload(id, body: body)
        Issue.record("\(id) accepted an upload it should refuse")
      } catch let error as InterfaceError {
        #expect(error.status == 400)
        #expect(error.errorType == .validationError)
      }
    }
    do {
      _ = try await fixture.upload("nobody", body: picture)
      Issue.record("an unknown contact accepted an upload")
    } catch let error as InterfaceError {
      #expect(error.status == 404)
    }
  }

  @Test("Both picture writes emit exactly the fields the document declares")
  func writesMatchTheDocument() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let uploaded = try await fixture.contacts.writer.setAvatar(id: "local-1", image: picture)
    let removed = try await fixture.contacts.writer.removeAvatar(id: "local-1")

    for (handler, record) in [
      (HandlerID.contactAvatarUpload, uploaded), (HandlerID.contactAvatarDelete, removed),
    ] {
      let body = try #require(ResponseBodies.byHandler[handler])
      let declared = Set(try #require(body.variants.first).properties.map(\.name))
      guard case .object(let members) = ContactInterface.serialize(avatarOf: record).json else {
        Issue.record("expected an object")
        continue
      }
      #expect(Set(members.keys) == declared, "\(handler.rawValue)")
    }
  }

  @Test("The picture read is declared binary, and the upload a raw body")
  func declarations() {
    #expect(NonJSONResponses.binary[.contactAvatar] != nil)
    #expect(RawBodies.byHandler[.contactAvatarUpload] != nil)
    #expect(RequestBodies.bodyless[.contactAvatarDelete] != nil)
  }
}
