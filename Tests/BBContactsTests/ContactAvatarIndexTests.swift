//  ContactAvatarIndexTests
//  What the index does with the digest of a picture a client uploaded.
//
//  The index holds the digest and never the file, so every question the file's owner has to
//  ask before removing one is answered here: which pictures a merge stopped naming, which a
//  bulk removal left with no contact, and which contacts have a "no picture" that no index
//  pass ever decided.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBContacts
import BBPersistence
import Foundation
import GRDB
import Testing

@Suite("Uploaded pictures in the contact index")
struct ContactAvatarIndexTests {

  private func makeIndex() throws -> (index: ContactIndex, database: AppDatabase) {
    let database = try AppDatabase.inMemory(contributors: [ContactsSchema.self])
    return (ContactIndex(database: database), database)
  }

  private static func hash(_ digit: Character) -> String { String(repeating: digit, count: 64) }

  private static func local(
    _ id: String, name: String = "Ada", phone: String = "+12025550143", avatar: String? = nil
  ) -> ContactRecord {
    ContactRecord(
      id: id, source: .local, firstName: name, phoneNumbers: [phone], avatarHash: avatar)
  }

  // MARK: Merging

  @Test("A re-sent contact with no picture keeps the one stored")
  func mergeKeepsTheStoredPicture() async throws {
    let (index, _) = try makeIndex()
    _ = try await index.mergeLocal(Self.local("first", avatar: Self.hash("a")))

    let merge = try await index.mergeLocal(Self.local("second"))

    #expect(merge.contact.id == "first")
    #expect(merge.contact.avatarHash == Self.hash("a"))
    #expect(merge.contact.hasAvatar)
    #expect(merge.supersededAvatarHashes.isEmpty)
    #expect(try await index.contact(id: "first")?.avatarHash == Self.hash("a"))
  }

  @Test("A re-sent contact with a new picture takes it and reports the old one")
  func mergeReplacesThePicture() async throws {
    let (index, _) = try makeIndex()
    _ = try await index.mergeLocal(Self.local("first", avatar: Self.hash("a")))

    let merge = try await index.mergeLocal(Self.local("second", avatar: Self.hash("b")))

    #expect(merge.contact.avatarHash == Self.hash("b"))
    #expect(merge.supersededAvatarHashes == [Self.hash("a")])
    #expect(try await index.isAvatarReferenced(Self.hash("a")) == false)
    #expect(try await index.isAvatarReferenced(Self.hash("b")))
  }

  @Test("The same picture sent again supersedes nothing")
  func mergeWithTheSamePicture() async throws {
    let (index, _) = try makeIndex()
    _ = try await index.mergeLocal(Self.local("first", avatar: Self.hash("a")))
    let merge = try await index.mergeLocal(Self.local("second", avatar: Self.hash("a")))
    #expect(merge.contact.avatarHash == Self.hash("a"))
    #expect(merge.supersededAvatarHashes.isEmpty)
  }

  @Test("A merge told not to keep the stored picture clears it and reports it")
  func mergeClearsThePicture() async throws {
    let (index, _) = try makeIndex()
    _ = try await index.mergeLocal(Self.local("first", avatar: Self.hash("a")))

    let merge = try await index.mergeLocal(Self.local("second"), absentAvatar: .removeStored)

    #expect(merge.contact.avatarHash == nil)
    #expect(!merge.contact.hasAvatar)
    #expect(merge.supersededAvatarHashes == [Self.hash("a")])
    #expect(try await index.contact(id: "first")?.hasAvatar == false)
  }

  @Test("Copies folded into one contact report the pictures the survivor does not keep")
  func foldedCopiesReportTheirPictures() async throws {
    let (index, _) = try makeIndex()
    try await index.upsert([Self.local("copy-a", avatar: Self.hash("a"))])
    try await index.upsert([Self.local("copy-b", phone: "+12025550144", avatar: Self.hash("b"))])

    let merge = try await index.mergeLocal(Self.local("incoming", phone: "+12025550145"))

    #expect(merge.contact.id == "copy-a")
    // The oldest copy's picture is the one kept.
    #expect(merge.contact.avatarHash == Self.hash("a"))
    #expect(merge.supersededAvatarHashes == [Self.hash("b")])
  }

  @Test("A contact with no match is stored as sent, superseding nothing")
  func mergeWithNoMatch() async throws {
    let (index, _) = try makeIndex()
    let merge = try await index.mergeLocal(Self.local("only", avatar: Self.hash("a")))
    #expect(merge.contact.id == "only")
    #expect(merge.supersededAvatarHashes.isEmpty)
    #expect(try await index.contact(id: "only")?.avatarHash == Self.hash("a"))
  }

  // MARK: Bulk removal

  @Test("Removing client contacts reports each picture nothing names any longer, once")
  func removalReportsUnreferencedPictures() async throws {
    let (index, _) = try makeIndex()
    try await index.upsert([
      Self.local("one", name: "Ada", avatar: Self.hash("a")),
      Self.local("two", name: "Bea", phone: "+12025550144", avatar: Self.hash("a")),
      Self.local("three", name: "Cy", phone: "+12025550145", avatar: Self.hash("b")),
      Self.local("four", name: "Di", phone: "+12025550146"),
      ContactRecord(id: "macos:book", source: .macOS, firstName: "Book", hasAvatar: true),
    ])

    let removal = try await index.removeClientContacts()

    #expect(removal.removed == 4)
    #expect(removal.unreferencedAvatarHashes.sorted() == [Self.hash("a"), Self.hash("b")])
    #expect(try await index.count(source: .macOS) == 1)
  }

  // MARK: Whether a picture exists

  /// A row from before the change-tracking columns has `has_avatar` 0 by default. A reader
  /// that skips contacts with no picture has to be able to tell that from a decision.
  @Test("A row no index pass has rewritten is reported as undecided; a written one is not")
  func unknownAvatarState() async throws {
    let (index, database) = try makeIndex()
    try await index.upsert([
      ContactRecord(id: "macos:old", source: .macOS, firstName: "Old"),
      ContactRecord(id: "macos:new", source: .macOS, firstName: "New"),
    ])
    // As the migration leaves a row that was already there.
    try await database.write { db in
      try db.execute(sql: "UPDATE contact SET content_hash = NULL WHERE id = 'macos:old'")
    }

    let unknown = try await index.idsWithUnknownAvatarState(
      among: ["macos:old", "macos:new", "macos:absent"])

    #expect(unknown == ["macos:old"])
    #expect(try await index.idsWithUnknownAvatarState(among: []).isEmpty)
  }
}
