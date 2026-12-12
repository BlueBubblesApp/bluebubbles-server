//  ContactAvatarTests
//  The picture a client uploads for a contact it creates is stored, kept and handed back.
//
//  The v1 wire takes an `avatar` on a contact create and update, as base64 text, and returns
//  it on a read that asks for one. A server that accepts the field and stores nothing answers
//  200 to the upload and `""` to every read after it, which no client can tell from a contact
//  that never had a picture.
//
//  The files go to a directory made for the test and removed after it.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBCore
import BBPersistence
import BBSerialization
import Foundation
import GRDB
import Testing

@testable import BBInterfaces

@Suite("Contact pictures clients upload")
struct ContactAvatarTests {

  /// An interface over an empty index, with its pictures in a directory of its own.
  private final class Fixture {
    let directory: URL
    let store: ContactAvatarStore
    let index: ContactIndex
    let database: AppDatabase
    let interface: ContactInterface

    init() throws {
      directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-contact-avatars-\(UUID().uuidString)", isDirectory: true)
      store = ContactAvatarStore(directory: directory)
      database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
      index = ContactIndex(database: database)
      interface = ContactInterface(index: index, avatars: store)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    /// Whether this picture's file is on disk.
    func isStored(_ picture: Data) -> Bool {
      store.data(hash: ContactAvatarStore.hash(of: picture)) != nil
    }

    /// The `avatar` a read of this contact answers with.
    func avatar(of record: ContactRecord, extraProperties: String? = "avatar") async -> JSONValue? {
      await interface.reader.serialize(page: [record], extraProperties: extraProperties)[0][
        "avatar"]
    }
  }

  /// A PNG as far as its leading bytes go, which is as far as the store looks.
  private static func picture(_ fill: UInt8, count: Int = 64) -> Data {
    Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: fill, count: count)
  }

  private static func draft(
    _ name: String = "Ada", avatar: ContactInterface.ContactDraft.AvatarUpload = .keep
  ) -> ContactInterface.ContactDraft {
    .init(firstName: name, phoneNumbers: ["+12025550143"], avatar: avatar)
  }

  // MARK: Reading the v1 entry

  @Test("A v1 entry's avatar is its base64 text; absent, null or not a string is no change")
  func v1DraftReadsTheAvatar() throws {
    func draft(_ json: String) throws -> ContactInterface.ContactDraft {
      ContactInterface.ContactDraft(v1: try JSONValue.parse(Data(json.utf8)))
    }
    #expect(try draft(#"{"firstName":"Ada","avatar":"iVBORw=="}"#).avatar == .encoded("iVBORw=="))
    #expect(try draft(#"{"firstName":"Ada","avatar":""}"#).avatar == .encoded(""))
    #expect(try draft(#"{"firstName":"Ada"}"#).avatar == .keep)
    #expect(try draft(#"{"firstName":"Ada","avatar":null}"#).avatar == .keep)
    #expect(try draft(#"{"firstName":"Ada","avatar":7}"#).avatar == .keep)
  }

  @Test("Base64 is decoded leniently: URL-safe digits, no padding, wrapped lines")
  func lenientDecoding() {
    let bytes = Data([0xFB, 0xFF, 0xFE, 0x01, 0x02])
    let standard = bytes.base64EncodedString()
    #expect(standard == "+//+AQI=")
    #expect(ContactInterface.decodeBase64(standard) == bytes)
    #expect(ContactInterface.decodeBase64("-__-AQI") == bytes)
    #expect(ContactInterface.decodeBase64("+//+\r\nAQI=\n") == bytes)
    // Nothing in it is a base64 digit, so there is no picture in it.
    #expect(ContactInterface.decodeBase64("!!! ???").isEmpty)
    #expect(ContactInterface.decodeBase64("").isEmpty)
  }

  // MARK: Create

  @Test("A created contact's picture is stored under its digest and returned as base64")
  func createStoresAndReturns() async throws {
    let fixture = try Fixture()
    let picture = Self.picture(1)

    let created = try await fixture.interface.writer.create(
      Self.draft(avatar: .encoded(picture.base64EncodedString())))

    #expect(created.avatarHash == ContactAvatarStore.hash(of: picture))
    #expect(created.hasAvatar)
    #expect(fixture.store.data(hash: try #require(created.avatarHash)) == picture)

    let stored = try #require(try await fixture.index.contact(id: created.id))
    #expect(await fixture.avatar(of: stored) == .string(picture.base64EncodedString()))
    // Only when asked: the default read carries the key and no picture.
    #expect(await fixture.avatar(of: stored, extraProperties: nil) == .string(""))
    // And never on the write's own response, which the reference answers without one.
    #expect(ContactInterface.serialize(created)["avatar"] == .string(""))
  }

  @Test(
    "The address book's property names bring an uploaded picture back too",
    arguments: [
      ("avatar", true), ("Avatar", true), ("contactImage", true),
      ("contactThumbnailImage", true), ("nickname, contactimage", true),
      // Read for an address-book contact alone.
      ("contactImageThumbnail", false), ("nickname", false), ("", false),
    ])
  func extraPropertySpellings(spelling: String, returnsPicture: Bool) async throws {
    let fixture = try Fixture()
    let picture = Self.picture(2)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .picture(picture)))

    let expected = returnsPicture ? picture.base64EncodedString() : ""
    #expect(await fixture.avatar(of: created, extraProperties: spelling) == .string(expected))
  }

  @Test("A contact re-sent with no avatar keeps the picture it has")
  func resendKeepsThePicture() async throws {
    let fixture = try Fixture()
    let picture = Self.picture(3)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .picture(picture)))

    let resent = try await fixture.interface.writer.create(Self.draft())

    #expect(resent.id == created.id)
    #expect(resent.avatarHash == created.avatarHash)
    #expect(await fixture.avatar(of: resent) == .string(picture.base64EncodedString()))
    #expect(fixture.isStored(picture))
  }

  @Test("A contact re-sent with a new avatar takes it, and the old file goes")
  func resendReplacesThePicture() async throws {
    let fixture = try Fixture()
    let old = Self.picture(4)
    let new = Self.picture(5)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .picture(old)))

    let resent = try await fixture.interface.writer.create(Self.draft(avatar: .picture(new)))

    #expect(resent.id == created.id)
    #expect(resent.avatarHash == ContactAvatarStore.hash(of: new))
    #expect(fixture.store.data(hash: ContactAvatarStore.hash(of: old)) == nil)
    #expect(fixture.isStored(new))
  }

  @Test(
    "An avatar with no picture in it removes the stored one",
    arguments: ["", "   ", "!!!"])
  func emptyAvatarClears(text: String) async throws {
    let fixture = try Fixture()
    let created = try await fixture.interface.writer.create(
      Self.draft(avatar: .picture(Self.picture(6))))

    let resent = try await fixture.interface.writer.create(Self.draft(avatar: .encoded(text)))

    #expect(resent.id == created.id)
    #expect(resent.avatarHash == nil)
    #expect(!resent.hasAvatar)
    #expect(await fixture.avatar(of: resent) == .string(""))
    #expect(!fixture.isStored(Self.picture(6)))
  }

  // MARK: A picture the store refuses

  @Test("A picture that is not an image costs the picture, never the contact")
  func notAnImageKeepsTheContact() async throws {
    let fixture = try Fixture()
    let text = Data("not a picture".utf8).base64EncodedString()

    let created = try await fixture.interface.writer.create(Self.draft(avatar: .encoded(text)))

    #expect(created.firstName == "Ada")
    #expect(created.avatarHash == nil)
    #expect(try await fixture.index.count() == 1)
    #expect(!fixture.isStored(Data("not a picture".utf8)))
  }

  @Test("A picture over the limit is dropped, and the one already stored stays")
  func tooLargeKeepsTheStoredPicture() async throws {
    let fixture = try Fixture()
    let picture = Self.picture(7)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .picture(picture)))

    let oversized = Self.picture(8, count: ContactAvatarStore.maximumBytes)
    let resent = try await fixture.interface.writer.create(
      Self.draft(avatar: .encoded(oversized.base64EncodedString())))
    // Long enough that it is refused on its length, without being decoded.
    let enormous = String(repeating: "A", count: ContactAvatarStore.maximumBytes * 4)
    let again = try await fixture.interface.writer.create(Self.draft(avatar: .encoded(enormous)))

    #expect(resent.id == created.id)
    #expect(resent.avatarHash == created.avatarHash)
    #expect(again.avatarHash == created.avatarHash)
    #expect(await fixture.avatar(of: again) == .string(picture.base64EncodedString()))
    #expect(fixture.isStored(picture))
    #expect(!fixture.isStored(oversized))
  }

  @Test("A batch with one refused picture commits every contact in it")
  func batchSurvivesARefusedPicture() async throws {
    let fixture = try Fixture()
    let outcome = try await fixture.interface.writer.create(batch: [
      .init(firstName: "Ada", phoneNumbers: ["+12025550143"], avatar: .picture(Self.picture(9))),
      .init(
        firstName: "Grace", emailAddresses: ["someone@example.com"],
        avatar: .picture(Data("plain text".utf8))),
    ])
    #expect(outcome.failures.isEmpty)
    #expect(outcome.succeeded.map(\.hasAvatar) == [true, false])
  }

  @Test("A draft that is refused leaves no file behind")
  func refusedDraftStoresNothing() async throws {
    let fixture = try Fixture()
    await #expect(throws: InterfaceError.self) {
      _ = try await fixture.interface.writer.create(
        .init(firstName: "Nobody", avatar: .picture(Self.picture(10))))
    }
    #expect(!fixture.isStored(Self.picture(10)))
  }

  // MARK: Update

  @Test("An update with no avatar keeps the picture; one with an avatar replaces it")
  func updateKeepsThenReplaces() async throws {
    let fixture = try Fixture()
    let old = Self.picture(11)
    let new = Self.picture(12)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .picture(old)))

    let renamed = try await fixture.interface.writer.update(
      id: created.id, .init(firstName: "Augusta", phoneNumbers: ["+12025550143"]))
    #expect(renamed.firstName == "Augusta")
    #expect(renamed.avatarHash == ContactAvatarStore.hash(of: old))
    let stored = try #require(try await fixture.index.contact(id: created.id))
    #expect(await fixture.avatar(of: stored) == .string(old.base64EncodedString()))

    let repictured = try await fixture.interface.writer.update(
      id: created.id,
      .init(
        firstName: "Augusta", phoneNumbers: ["+12025550143"],
        avatar: .encoded(new.base64EncodedString())))
    #expect(repictured.avatarHash == ContactAvatarStore.hash(of: new))
    #expect(fixture.store.data(hash: ContactAvatarStore.hash(of: old)) == nil)
    #expect(fixture.isStored(new))
    // The update's own response carries no picture, as the create's does not.
    #expect(ContactInterface.serialize(repictured)["avatar"] == .string(""))
  }

  @Test("An update that carries only a picture sets it and changes nothing else")
  func updateWithOnlyAPicture() async throws {
    let fixture = try Fixture()
    let picture = Self.picture(21)
    let created = try await fixture.interface.writer.create(Self.draft(avatar: .keep))

    let pictured = try await fixture.interface.writer.update(
      id: created.id, .init(avatar: .encoded(picture.base64EncodedString())))

    #expect(pictured.avatarHash == ContactAvatarStore.hash(of: picture))
    #expect(pictured.firstName == created.firstName)
    #expect(pictured.phoneNumbers == created.phoneNumbers)
    #expect(fixture.isStored(picture))
  }

  @Test("An update with an empty avatar removes the picture and its file")
  func updateClears() async throws {
    let fixture = try Fixture()
    let created = try await fixture.interface.writer.create(
      Self.draft(avatar: .picture(Self.picture(13))))

    let cleared = try await fixture.interface.writer.update(
      id: created.id,
      .init(firstName: "Ada", phoneNumbers: ["+12025550143"], avatar: .encoded("")))

    #expect(cleared.avatarHash == nil)
    #expect(try await fixture.index.contact(id: created.id)?.hasAvatar == false)
    #expect(!fixture.isStored(Self.picture(13)))
  }

  // MARK: Removing the file

  @Test("Deleting a contact removes its picture, unless another contact names the same one")
  func deleteRemovesAnUnsharedPicture() async throws {
    let fixture = try Fixture()
    let shared = Self.picture(14)
    let ada = try await fixture.interface.writer.create(Self.draft("Ada", avatar: .picture(shared)))
    let bea = try await fixture.interface.writer.create(Self.draft("Bea", avatar: .picture(shared)))
    #expect(ada.avatarHash == bea.avatarHash)
    #expect(fixture.isStored(shared))

    try await fixture.interface.writer.delete(id: ada.id)
    // Bea still names it.
    #expect(fixture.store.data(hash: ContactAvatarStore.hash(of: shared)) == shared)

    try await fixture.interface.writer.delete(id: bea.id)
    #expect(!fixture.isStored(shared))
  }

  @Test("Removing every client contact removes their pictures")
  func bulkRemovalRemovesPictures() async throws {
    let fixture = try Fixture()
    _ = try await fixture.interface.writer.create(
      Self.draft("Ada", avatar: .picture(Self.picture(15))))
    _ = try await fixture.interface.writer.create(
      Self.draft("Bea", avatar: .picture(Self.picture(16))))
    _ = try await fixture.interface.writer.create(Self.draft("Cy"))
    #expect(fixture.isStored(Self.picture(15)))
    #expect(fixture.isStored(Self.picture(16)))

    #expect(try await fixture.interface.writer.removeClientContacts() == 3)
    #expect(!fixture.isStored(Self.picture(15)))
    #expect(!fixture.isStored(Self.picture(16)))
  }

  // MARK: The read's cost

  @Test("Contacts sharing a picture are answered from one read of it")
  func sharedPictureIsOneString() async throws {
    let fixture = try Fixture()
    let shared = Self.picture(17)
    let ada = try await fixture.interface.writer.create(Self.draft("Ada", avatar: .picture(shared)))
    let bea = try await fixture.interface.writer.create(Self.draft("Bea", avatar: .picture(shared)))
    let cy = try await fixture.interface.writer.create(Self.draft("Cy"))

    let images = await fixture.interface.reader.avatars(
      for: [ada, bea, cy], request: .init(uploaded: true, addressBook: true))

    #expect(images[ada.id] == shared.base64EncodedString())
    #expect(images[bea.id] == shared.base64EncodedString())
    #expect(images[cy.id] == nil)
  }

  @Test("A picture whose file is gone reads as no picture, and the page still answers")
  func missingFileIsNoPicture() async throws {
    let fixture = try Fixture()
    let created = try await fixture.interface.writer.create(
      Self.draft(avatar: .picture(Self.picture(18))))
    fixture.store.remove(hash: try #require(created.avatarHash))

    #expect(await fixture.avatar(of: created) == .string(""))
  }

  /// The selection that decides how many contacts Contacts is asked about. Asking is a fetch
  /// by identifier per contact, so a page that asks about all of them does a thousand
  /// fetches to find the few dozen pictures the index already knows about.
  @Test("Contacts is asked only about address-book contacts not known to have no picture")
  func addressBookCandidates() {
    func book(_ id: String, hasAvatar: Bool) -> ContactRecord {
      ContactRecord(
        id: ContactIndex.addressBookPrefix + id, source: .macOS, firstName: id,
        externalID: id, hasAvatar: hasAvatar)
    }
    let records = [
      book("with", hasAvatar: true),
      book("without", hasAvatar: false),
      book("undecided", hasAvatar: false),
      // A client's contact: its external id is the client's, and names nothing here.
      ContactRecord(
        id: "local", source: .local, firstName: "Local", externalID: "client-store-7",
        avatarHash: String(repeating: "a", count: 64)),
      ContactRecord(id: "local-bare", source: .local, firstName: "Bare", externalID: "client-8"),
    ]

    let candidates = ContactReader.addressBookPictureCandidates(
      records, unknown: [ContactIndex.addressBookPrefix + "undecided"])

    #expect(candidates.map(\.externalID) == ["with", "undecided"])
  }

  @Test("Each read says which kinds of contact it wants pictures for")
  func avatarRequestParsing() {
    typealias Request = ContactInterface.AvatarRequest
    let both = Request(uploaded: true, addressBook: true)
    let neither = Request(uploaded: false, addressBook: false)
    #expect(ContactInterface.avatarRequest("avatar") == both)
    #expect(ContactInterface.avatarRequest("something, AVATAR") == both)
    #expect(ContactInterface.avatarRequest("contactImage") == both)
    #expect(ContactInterface.avatarRequest("contactThumbnailImage") == both)
    #expect(
      ContactInterface.avatarRequest("contactImageThumbnail")
        == Request(uploaded: false, addressBook: true))
    #expect(ContactInterface.avatarRequest("something") == neither)
    #expect(ContactInterface.avatarRequest("") == neither)
    #expect(ContactInterface.avatarRequest(nil) == neither)
  }
}
