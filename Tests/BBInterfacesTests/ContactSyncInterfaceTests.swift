//  ContactSyncInterfaceTests
//  The v2 contact list entry, where a contact's picture is read from, and the picture
//  writes: what is stored, what is refused, and when a file is removed.
//
//  The picture store is a directory of this test's own, never the application's. The
//  address-book image read cannot run here, because it reads the Mac's Contacts; what is
//  asserted for that source is everything up to the read, and what a response says about
//  bytes once it has them.

import BBContacts
import BBCore
import BBPersistence
import BBSerialization
import Foundation
import GRDB
import Testing

@testable import BBInterfaces

/// The smallest byte runs the store recognizes as each type, padded so two differ.
private func png(_ fill: UInt8) -> Data {
  Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: fill, count: 64)
}

private func jpeg(_ fill: UInt8) -> Data {
  Data([0xFF, 0xD8, 0xFF, 0xE0]) + Data(repeating: fill, count: 64)
}

private struct Fixture {
  let index: ContactIndex
  let avatars: ContactAvatarStore
  let directory: URL
  let contacts: ContactInterface

  static let bookIdentifier = "882BB792-0AD7-4F41-9C99-2E5F2BE8AEDF"

  init(enabled: Bool = true) async throws {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    index = ContactIndex(database: database)
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-contact-avatars-\(UUID().uuidString)", isDirectory: true)
    avatars = ContactAvatarStore(directory: directory)
    contacts = ContactInterface(index: index, avatars: avatars, isEnabled: { enabled })
    try await index.upsert([
      ContactRecord(
        id: "local-1", source: .local, firstName: "Sam", lastName: "Example",
        externalID: "contacts-store-4182", phoneNumbers: ["+12025550143"],
        emailAddresses: ["someone@example.com"], account: ContactAccount(kind: .server)),
      ContactRecord(
        id: "local-2", source: .local, firstName: "Alex", phoneNumbers: ["+12025550144"]),
      ContactRecord(
        id: ContactIndex.addressBookPrefix + Self.bookIdentifier, source: .macOS,
        firstName: "Robin", externalID: Self.bookIdentifier, phoneNumbers: ["+12025550145"],
        hasAvatar: true),
    ])
  }

  func cleanUp() { try? FileManager.default.removeItem(at: directory) }

  func fileExists(_ hash: String) -> Bool {
    FileManager.default.fileExists(atPath: directory.appendingPathComponent(hash).path)
  }
}

private func keys(of value: JSONValue) -> Set<String> {
  guard case .object(let members) = value else { return [] }
  return Set(members.keys)
}

@Suite("The v2 contact list entry")
struct ContactListEntryTests {

  @Test("It is the v1 entry without `avatar`, plus the three change-tracking fields")
  func entryShape() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let record = try #require(try await fixture.index.contact(id: "local-1"))

    let v1 = ContactInterface.serialize(record)
    let v2 = ContactInterface.serialize(listed: record).json

    #expect(keys(of: v1).contains("avatar"), "v1 lost its inline picture field")
    #expect(
      keys(of: v2)
        == keys(of: v1).subtracting(["avatar"]).union(["updatedAt", "hasAvatar", "avatarHash"]))
    // Every field the two share carries the same value.
    for key in keys(of: v1) where key != "avatar" {
      #expect(v2[key] == v1[key], "\(key) differs between the two lists")
    }
    #expect(v2["hasAvatar"] == .bool(false))
    #expect(v2["avatarHash"] == .null)
    let stamp = try #require(record.updatedAt)
    #expect(v2["updatedAt"]?.intValue == Int(stamp.epochMilliseconds))
  }

  @Test("An uploaded picture shows as its digest; the address book's as a flag alone")
  func pictureFields() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let uploaded = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    let entry = ContactInterface.serialize(listed: uploaded).json
    #expect(entry["hasAvatar"] == .bool(true))
    #expect(entry["avatarHash"] == .string(ContactAvatarStore.hash(of: png(1))))

    let book = try #require(try await fixture.index.contact(id: Fixture.bookIdentifier))
    let bookEntry = ContactInterface.serialize(listed: book).json
    #expect(bookEntry["hasAvatar"] == .bool(true))
    #expect(bookEntry["avatarHash"] == .null)
    #expect(bookEntry["id"] == .string(Fixture.bookIdentifier), "the storage prefix leaked")
  }

  @Test("The listing carries the total and the revision, and clamps its window")
  func listing() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }

    let page = try await fixture.contacts.reader.listing(limit: 2, offset: 0)
    #expect(page.contacts.count == 2)
    #expect(page.total == 3)
    #expect(page.revision == (try await fixture.contacts.reader.listRevision()))

    // A negative limit reaches SQLite as "no limit" unless it is clamped.
    #expect(try await fixture.contacts.reader.listing(limit: -1, offset: -5).contacts.count == 1)
  }

  @Test("Every v2 contact operation is refused while the integration is switched off")
  func integrationGate() async throws {
    let fixture = try await Fixture(enabled: false)
    defer { fixture.cleanUp() }
    await #expect(throws: InterfaceError.self) { try await fixture.contacts.reader.listRevision() }
    await #expect(throws: InterfaceError.self) { try await fixture.contacts.reader.listing() }
    await #expect(throws: InterfaceError.self) {
      try await fixture.contacts.reader.avatarSource(for: "local-1")
    }
    await #expect(throws: InterfaceError.self) {
      try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    }
    await #expect(throws: InterfaceError.self) {
      try await fixture.contacts.writer.removeAvatar(id: "local-1")
    }
  }
}

@Suite("Reading a contact's picture")
struct ContactAvatarReadTests {

  private func expectNotFound(
    _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    do {
      try await body()
      Issue.record("expected a refusal", sourceLocation: sourceLocation)
    } catch let error as InterfaceError {
      guard case .notFound = error else {
        Issue.record("expected .notFound, got \(error)", sourceLocation: sourceLocation)
        return
      }
    } catch {
      Issue.record("expected an InterfaceError, got \(error)", sourceLocation: sourceLocation)
    }
  }

  @Test("An uploaded picture is found by contact id and by address, and served as stored")
  func uploadedPicture() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let hash = ContactAvatarStore.hash(of: png(1))
    _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))

    #expect(try await fixture.contacts.reader.avatarSource(for: "local-1") == .uploaded(hash: hash))
    // No contact has this as an id, so it is tried as an address.
    #expect(
      try await fixture.contacts.reader.avatarSource(for: "+12025550143") == .uploaded(hash: hash))
    #expect(
      try await fixture.contacts.reader.avatarSource(for: "someone@example.com")
        == .uploaded(hash: hash))

    let avatar = try await fixture.contacts.reader.avatar(from: .uploaded(hash: hash))
    #expect(avatar.data == png(1))
    #expect(avatar.contentType == "image/png")
    #expect(avatar.tag == hash)
    #expect(ContactInterface.AvatarSource.uploaded(hash: hash).knownTag == hash)
  }

  @Test("An address-book contact resolves to its Contacts identifier, by either id spelling")
  func addressBookPicture() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let expected = ContactInterface.AvatarSource.addressBook(identifier: Fixture.bookIdentifier)

    #expect(try await fixture.contacts.reader.avatarSource(for: Fixture.bookIdentifier) == expected)
    #expect(
      try await fixture.contacts.reader.avatarSource(
        for: ContactIndex.addressBookPrefix + Fixture.bookIdentifier) == expected)
    #expect(try await fixture.contacts.reader.avatarSource(for: "+12025550145") == expected)
    // Its tag is a digest of bytes nobody has read yet.
    #expect(expected.knownTag == nil)
  }

  @Test("The address book's picture is unavailable, not missing, when the service never started")
  func noIngestor() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    do {
      _ = try await fixture.contacts.reader.avatar(
        from: .addressBook(identifier: Fixture.bookIdentifier))
      Issue.record("expected a refusal")
    } catch let error as InterfaceError {
      guard case .unavailable = error else {
        Issue.record("expected .unavailable, got \(error)")
        return
      }
    }
  }

  @Test("What a response says about a picture comes from its bytes")
  func describedFromTheBytes() {
    let thumbnail = ContactInterface.Avatar(data: jpeg(7))
    #expect(thumbnail.contentType == "image/jpeg")
    #expect(thumbnail.tag == ContactAvatarStore.hash(of: jpeg(7)))
    // Different bytes, different tag: that is what lets a changed thumbnail be noticed.
    #expect(ContactInterface.Avatar(data: jpeg(8)).tag != thumbnail.tag)
    #expect(ContactInterface.Avatar(data: png(7)).contentType == "image/png")
    // Bytes the store would not recognize fall back to what Contacts serves.
    #expect(ContactInterface.Avatar(data: Data([1, 2, 3, 4])).contentType == "image/jpeg")
  }

  @Test("A switched-off contact's picture is not served, by id or by address")
  func switchedOffContact() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    try await fixture.contacts.writer.setEnabled(false, ids: ["local-1"])

    await expectNotFound { _ = try await fixture.contacts.reader.avatarSource(for: "local-1") }
    await expectNotFound { _ = try await fixture.contacts.reader.avatarSource(for: "+12025550143") }

    try await fixture.contacts.writer.setEnabled(true, ids: ["local-1"])
    #expect(try await fixture.contacts.reader.avatarSource(for: "local-1").knownTag != nil)
  }

  @Test("A contact with no picture, a picture with no file, and nobody at all are each a 404")
  func nothingToServe() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    await expectNotFound { _ = try await fixture.contacts.reader.avatarSource(for: "local-2") }
    await expectNotFound { _ = try await fixture.contacts.reader.avatarSource(for: "nobody") }
    await expectNotFound {
      _ = try await fixture.contacts.reader.avatar(
        from: .uploaded(hash: String(repeating: "c", count: 64)))
    }
  }
}

@Suite("Writing a contact's picture")
struct ContactAvatarWriteTests {

  private func expectInvalid(
    _ body: () async throws -> Void, sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    do {
      try await body()
      Issue.record("expected a refusal", sourceLocation: sourceLocation)
    } catch let error as InterfaceError {
      guard case .invalidRequest = error else {
        Issue.record("expected .invalidRequest, got \(error)", sourceLocation: sourceLocation)
        return
      }
    } catch {
      Issue.record("expected an InterfaceError, got \(error)", sourceLocation: sourceLocation)
    }
  }

  @Test("An upload stores the bytes as sent and names them on the contact")
  func uploadStores() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let before = try #require(try await fixture.index.contact(id: "local-1")?.updatedAt)
    let revision = try await fixture.contacts.reader.listRevision()
    let hash = ContactAvatarStore.hash(of: png(1))

    let contact = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))

    #expect(contact.avatarHash == hash)
    #expect(contact.hasAvatar)
    #expect(try #require(contact.updatedAt) >= before)
    #expect(fixture.avatars.data(hash: hash) == png(1))
    #expect(try await fixture.index.contact(id: "local-1")?.avatarHash == hash)
    #expect(try await fixture.contacts.reader.listRevision() != revision)

    let state = ContactInterface.serialize(avatarOf: contact).json
    #expect(keys(of: state) == ["id", "hasAvatar", "avatarHash", "updatedAt"])
    #expect(state["id"] == .string("local-1"))
    #expect(state["avatarHash"] == .string(hash))
  }

  @Test("Uploading the picture a contact already has succeeds and changes nothing")
  func sameAgain() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let first = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    let revision = try await fixture.contacts.reader.listRevision()

    let second = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))

    #expect(second.avatarHash == first.avatarHash)
    #expect(second.updatedAt == first.updatedAt)
    #expect(try await fixture.contacts.reader.listRevision() == revision)
    #expect(fixture.fileExists(try #require(first.avatarHash)))
  }

  @Test("Replacing a picture removes the old file once nothing names it")
  func replacingRemovesTheOldFile() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let old = ContactAvatarStore.hash(of: png(1))
    let new = ContactAvatarStore.hash(of: jpeg(2))
    _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))

    let contact = try await fixture.contacts.writer.setAvatar(id: "local-1", image: jpeg(2))

    #expect(contact.avatarHash == new)
    #expect(fixture.fileExists(new))
    #expect(!fixture.fileExists(old), "the replaced picture was left behind")
  }

  @Test("A picture two contacts share outlives one of them giving it up")
  func sharedFileIsKept() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let shared = ContactAvatarStore.hash(of: png(1))
    _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    _ = try await fixture.contacts.writer.setAvatar(id: "local-2", image: png(1))

    _ = try await fixture.contacts.writer.removeAvatar(id: "local-1")
    #expect(fixture.fileExists(shared), "a picture another contact still names was removed")
    #expect(try await fixture.index.contact(id: "local-2")?.avatarHash == shared)

    _ = try await fixture.contacts.writer.setAvatar(id: "local-2", image: jpeg(2))
    #expect(!fixture.fileExists(shared))
  }

  @Test("Removing a picture clears both fields and the file; removing none is a success")
  func removing() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    let hash = ContactAvatarStore.hash(of: png(1))
    _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))

    let cleared = try await fixture.contacts.writer.removeAvatar(id: "local-1")
    #expect(cleared.avatarHash == nil)
    #expect(cleared.hasAvatar == false)
    #expect(!fixture.fileExists(hash))
    #expect(ContactInterface.serialize(avatarOf: cleared).json["avatarHash"] == .null)

    let revision = try await fixture.contacts.reader.listRevision()
    let again = try await fixture.contacts.writer.removeAvatar(id: "local-1")
    #expect(again.avatarHash == nil)
    #expect(again.updatedAt == cleared.updatedAt)
    #expect(try await fixture.contacts.reader.listRevision() == revision)
  }

  @Test("An address-book contact is refused both writes, and nothing is stored")
  func addressBookIsRefused() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    await expectInvalid {
      _ = try await fixture.contacts.writer.setAvatar(id: Fixture.bookIdentifier, image: png(1))
    }
    await expectInvalid {
      _ = try await fixture.contacts.writer.removeAvatar(id: Fixture.bookIdentifier)
    }
    #expect(!fixture.fileExists(ContactAvatarStore.hash(of: png(1))))
    let book = try #require(try await fixture.index.contact(id: Fixture.bookIdentifier))
    #expect(book.hasAvatar, "a refused write changed the contact")
    #expect(book.avatarHash == nil)
  }

  @Test("Bytes the store refuses are a bad request, and the contact is unchanged")
  func refusedBytes() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    await expectInvalid {
      _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: Data())
    }
    await expectInvalid {
      _ = try await fixture.contacts.writer.setAvatar(
        id: "local-1", image: Data("not an image".utf8))
    }
    await expectInvalid {
      let oversized =
        Data([0x89, 0x50, 0x4E, 0x47])
        + Data(repeating: 0, count: ContactAvatarStore.maximumBytes)
      _ = try await fixture.contacts.writer.setAvatar(id: "local-1", image: oversized)
    }
    #expect(try await fixture.index.contact(id: "local-1")?.avatarHash == nil)
  }

  @Test("An id that names no contact is not found")
  func unknownContact() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    for write in [true, false] {
      do {
        if write {
          _ = try await fixture.contacts.writer.setAvatar(id: "nobody", image: png(1))
        } else {
          _ = try await fixture.contacts.writer.removeAvatar(id: "nobody")
        }
        Issue.record("expected a refusal")
      } catch let error as InterfaceError {
        guard case .notFound = error else {
          Issue.record("expected .notFound, got \(error)")
          continue
        }
      }
    }
    #expect(!fixture.fileExists(ContactAvatarStore.hash(of: png(1))))
  }

  @Test("A switched-off contact can still be given a picture")
  func switchedOffContactIsAdministered() async throws {
    let fixture = try await Fixture()
    defer { fixture.cleanUp() }
    try await fixture.contacts.writer.setEnabled(false, ids: ["local-1"])
    let contact = try await fixture.contacts.writer.setAvatar(id: "local-1", image: png(1))
    #expect(contact.avatarHash != nil)
  }
}
