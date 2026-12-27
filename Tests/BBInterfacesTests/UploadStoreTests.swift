//  UploadStoreTests
//  Where uploaded bytes land, and the rules that keep a client-chosen name inside the directory.

import Foundation
import Testing

@testable import BBAppStore
@testable import BBInterfaces
@testable import BBMedia

@Suite("Upload store")
struct UploadStoreTests {

  private func temporaryStore(maximumTransferBytes: Int = UploadStore.defaultMaximumTransferBytes)
    -> UploadStore
  {
    UploadStore(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-uploads-\(UUID().uuidString)"),
      maximumTransferBytes: maximumTransferBytes
    )
  }

  @Test("A whole file is written under a unique name inside the directory")
  func writesWholeFile() throws {
    let store = temporaryStore()
    let path = try store.write(Data("hello".utf8), named: "photo.jpg")
    #expect(path.hasPrefix(store.directory.path))
    #expect(path.hasSuffix("-photo.jpg"))
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("hello".utf8))
  }

  @Test("A file already on disk is moved in under its name, not copied")
  func stagesByMoving() throws {
    let store = temporaryStore()
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    let received = store.directory.appendingPathComponent("incoming-test")
    try Data("video".utf8).write(to: received)

    let path = try store.stage(movingFileAt: received, named: "clip.mov")

    #expect((path as NSString).lastPathComponent == "clip.mov")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("video".utf8))
    // Gone from where it was received, which is how the request knows it was kept.
    #expect(!FileManager.default.fileExists(atPath: received.path))
    // The same `<uuid>/<file>` a written upload answers with.
    #expect(store.clientPath(of: path).split(separator: "/").count == 2)
  }

  @Test("A chunk already on disk is moved into its transfer, and a retry replaces it")
  func storesAChunkByMoving() throws {
    let store = temporaryStore()
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    func received(_ text: String) throws -> URL {
      let url = store.directory.appendingPathComponent("incoming-\(UUID().uuidString)")
      try Data(text.utf8).write(to: url)
      return url
    }

    try store.storeChunk(movingFileAt: try received("first"), transfer: "t1", index: 0)
    try store.storeChunk(movingFileAt: try received("again"), transfer: "t1", index: 0)
    try store.storeChunk(Data("-tail".utf8), transfer: "t1", index: 1)

    let path = try store.assembleChunks(transfer: "t1", expecting: 2, named: "joined.txt")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("again-tail".utf8))
  }

  @Test("A moved chunk counts against the transfer ceiling like a written one")
  func movedChunkMeetsTheCeiling() throws {
    let store = temporaryStore(maximumTransferBytes: 8)
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    let received = store.directory.appendingPathComponent("incoming-big")
    try Data(repeating: 1, count: 9).write(to: received)

    #expect(throws: UploadError.self) {
      try store.storeChunk(movingFileAt: received, transfer: "t2", index: 0)
    }
  }

  @Test("A staged file named `..` is written, under the fallback")
  func stagesAPathLikeName() throws {
    // Taken literally, the name makes the file's path the DIRECTORY above it, and the write
    // fails.
    let store = temporaryStore()
    let path = try store.stage(Data("x".utf8), named: "..")
    #expect((path as NSString).lastPathComponent == AttachmentFilename.fallback)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("x".utf8))
  }

  @Test("Renaming to the name a file already has returns it as it is")
  func renameToTheSameName() throws {
    let store = temporaryStore()
    let staged = try store.stage(Data("x".utf8), named: "photo.jpg")
    #expect(try store.renamed(staged, to: "photo.jpg") == staged)
    // A name that cleans up to nothing keeps the current one rather than `attachment`.
    #expect(try store.renamed(staged, to: "..") == staged)
  }

  @Test("Renaming links the same bytes under the new name and keeps the original")
  func renameLinks() throws {
    let store = temporaryStore()
    let staged = try store.stage(Data("bytes".utf8), named: "IMG_0001.heic")
    let renamed = try store.renamed(staged, to: "../Beach.heic")

    #expect((renamed as NSString).lastPathComponent == "Beach.heic")
    #expect(renamed.hasPrefix(store.directory.path + "/"))
    #expect(try Data(contentsOf: URL(fileURLWithPath: renamed)) == Data("bytes".utf8))
    // The original stays, for any other send that names it.
    #expect(FileManager.default.fileExists(atPath: staged))
    // One inode, two names: a link, not a second copy of the file.
    let inode = { (path: String) in
      try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? UInt64
    }
    #expect(try inode(renamed) == inode(staged))
  }

  @Test("The directory is created owner-only")
  func directoryPermissions() throws {
    let store = temporaryStore()
    _ = try store.write(Data(), named: "x")
    let attributes = try FileManager.default.attributesOfItem(atPath: store.directory.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o700)
  }

  @Test("Chunks are joined by index whatever order they arrived in")
  func chunksJoinByIndex() throws {
    let store = temporaryStore()
    for (index, bytes) in [(2, "ef"), (0, "ab"), (1, "cd")] {
      try store.storeChunk(Data(bytes.utf8), transfer: "t1", index: index)
    }
    let path = try store.assembleChunks(transfer: "t1", expecting: 3, named: "clip.mov")
    #expect((path as NSString).lastPathComponent == "clip.mov")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("abcdef".utf8))
  }

  @Test("A retried chunk replaces the one it retries")
  func retriedChunkReplaces() throws {
    let store = temporaryStore()
    try store.storeChunk(Data("xx".utf8), transfer: "t1", index: 0)
    try store.storeChunk(Data("ab".utf8), transfer: "t1", index: 0)
    let path = try store.assembleChunks(transfer: "t1", expecting: 1, named: "clip.mov")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data("ab".utf8))
  }

  @Test("Assembling with a chunk missing is refused with the counts")
  func missingChunkIsRefused() throws {
    let store = temporaryStore()
    try store.storeChunk(Data("cd".utf8), transfer: "t2", index: 1)
    #expect(throws: UploadError.missingChunks(expected: 2, found: 1)) {
      try store.assembleChunks(transfer: "t2", expecting: 2, named: "clip.mov")
    }
  }

  @Test("Assembly keeps the chunks; discarding drops them")
  func assemblyKeepsChunksUntilDiscarded() throws {
    let store = temporaryStore()
    try store.storeChunk(Data("ab".utf8), transfer: "t3", index: 0)
    _ = try store.assembleChunks(transfer: "t3", expecting: 1, named: "clip.mov")
    // A second assembly, which is what retrying a final request whose send failed does.
    _ = try store.assembleChunks(transfer: "t3", expecting: 1, named: "clip.mov")
    store.discardChunks(transfer: "t3")
    #expect(throws: UploadError.missingChunks(expected: 1, found: 0)) {
      try store.assembleChunks(transfer: "t3", expecting: 1, named: "clip.mov")
    }
  }

  @Test("A transfer id cannot escape the directory")
  func transferIDIsSanitized() {
    #expect(UploadStore.safeIdentifier("../../etc/passwd") == "------etc-passwd")
    #expect(UploadStore.safeIdentifier("ABC-123") == "ABC-123")
    #expect(!UploadStore.uniqueName(for: "/etc/passwd").contains("/"))
  }

  // MARK: - Reclaiming

  /// Nothing reclaimed this directory before: every attachment any client had ever uploaded
  /// stayed for the life of the install, including the fragment a died-partway chunked
  /// transfer left behind. The limits are parameters so a test can cross them without
  /// waiting a day or writing two gigabytes.

  @Test("An upload past its age is reclaimed and a fresh one is kept")
  func sweepsByAge() throws {
    let store = temporaryStore()
    let old = try store.write(Data("old".utf8), named: "old.jpg")
    let fresh = try store.write(Data("fresh".utf8), named: "fresh.jpg")
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old)

    UploadStore.sweep(in: store.directory, maximumAge: 3600)

    #expect(!FileManager.default.fileExists(atPath: old))
    #expect(FileManager.default.fileExists(atPath: fresh))
  }

  /// A `stage` upload is a DIRECTORY, not a file: the name is preserved because it becomes
  /// the attachment's name, so uniqueness moved up a level. A sweep that understood only
  /// files would leave every staged upload behind, which is most of them.
  @Test("A staged upload directory is reclaimed too")
  func sweepsStagedDirectories() throws {
    let store = temporaryStore()
    let staged = try store.stage(Data("photo".utf8), named: "IMG_0001.jpg")
    let container = URL(fileURLWithPath: staged).deletingLastPathComponent()
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: container.path)

    UploadStore.sweep(in: store.directory, maximumAge: 3600)

    #expect(!FileManager.default.fileExists(atPath: container.path))
  }

  /// The budget is the backstop for a server uploaded to faster than the age limit reclaims.
  /// Oldest first, and it stops the moment the total is back inside.
  @Test("Over the budget, the oldest uploads go first")
  func sweepsToBudget() throws {
    let store = temporaryStore()
    var paths: [String] = []
    for index in 0..<5 {
      let path = try store.write(Data(repeating: 0x41, count: 1000), named: "f\(index).bin")
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(Double(index) - 100)],
        ofItemAtPath: path)
      paths.append(path)
    }

    // Room for two of the five.
    UploadStore.sweep(
      in: store.directory,
      maximumAge: 3600, sizeBudget: 2000)

    let survivors = paths.filter { FileManager.default.fileExists(atPath: $0) }
    #expect(survivors.count == 2, "\(survivors.count) of 5 survived a two-file budget")
    // The two NEWEST, which are the two most likely to still be waiting for their send.
    #expect(survivors.sorted() == Array(paths.suffix(2)).sorted())
  }

  /// The directory is injectable, and the sweep used to delete every entry it found in it.
  @Test("A file the store did not write survives a sweep, whatever its age")
  func foreignFileSurvivesSweep() throws {
    let store = temporaryStore()
    let ours = try store.write(Data("ours".utf8), named: "ours.jpg")
    let foreign = store.directory.appendingPathComponent("not-an-upload.txt")
    try Data("someone else's".utf8).write(to: foreign)
    for path in [ours, foreign.path] {
      try FileManager.default.setAttributes(
        [.modificationDate: Date().addingTimeInterval(-400 * 86_400)], ofItemAtPath: path)
    }

    UploadStore.sweep(in: store.directory, maximumAge: 3600, sizeBudget: 0)

    #expect(!FileManager.default.fileExists(atPath: ours))
    #expect(FileManager.default.fileExists(atPath: foreign.path))
  }

  /// The ownership predicate is only safe if it claims every name the store writes: one it
  /// missed would grow without bound.
  @Test("Every name the store writes is one its sweep claims")
  func ownsEveryNameItWrites() throws {
    let store = temporaryStore()
    let written = try store.write(Data("a".utf8), named: "a.jpg")
    let staged = try store.stage(Data("b".utf8), named: "IMG_0001.jpg")
    let renamed = try store.renamed(staged, to: "other.jpg")
    try store.storeChunk(Data("c".utf8), transfer: "transfer-1", index: 0)
    let assembled = try store.assembleChunks(transfer: "transfer-1", expecting: 1, named: "c.mov")

    let entries = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
    #expect(entries.count == 5)
    for entry in entries {
      #expect(UploadStore.owns(entry), "\(entry) is written by the store and never swept")
    }
    for path in [written, staged, renamed, assembled] {
      let top = String(path.dropFirst(store.directory.path.count + 1).prefix { $0 != "/" })
      #expect(UploadStore.owns(top))
    }
    for name in ["notes.txt", "IMG_0001.jpg", "chunk", "incoming", "1234-photo.jpg"] {
      #expect(!UploadStore.owns(name), "\(name) is not a name the store writes")
    }
  }

  // MARK: - The transfer ceiling

  /// `index < total` was the only bound the chunked route had, and `total` is the CLIENT's
  /// number: declare a billion chunks and keep sending until the disk is full. The
  /// per-request ceiling bounds one request; nothing bounded the transfer.

  @Test("A transfer is refused once it would grow past the ceiling")
  func refusesPastTheCeiling() throws {
    let store = temporaryStore(maximumTransferBytes: 10)
    try store.storeChunk(Data(repeating: 0x41, count: 6), transfer: "t1", index: 0)
    // Six plus three is inside ten.
    try store.storeChunk(Data(repeating: 0x42, count: 3), transfer: "t1", index: 1)
    #expect(throws: UploadError.transferTooLarge(limit: 10)) {
      try store.storeChunk(Data(repeating: 0x43, count: 2), transfer: "t1", index: 2)
    }
  }

  @Test("A retried chunk is not counted twice against the ceiling")
  func retryIsNotGrowth() throws {
    let store = temporaryStore(maximumTransferBytes: 10)
    try store.storeChunk(Data(repeating: 0x41, count: 6), transfer: "t1", index: 0)
    try store.storeChunk(Data(repeating: 0x41, count: 6), transfer: "t1", index: 0)
    let path = try store.assembleChunks(transfer: "t1", expecting: 1, named: "c.mov")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)).count == 6)
  }

  /// The half that makes the refusal worth anything. Leaving the chunks for the sweep means
  /// the attacker keeps every byte they wrote and only the last request failed.
  @Test("A refused transfer takes its chunks with it")
  func refusedTransferIsDeleted() throws {
    let store = temporaryStore(maximumTransferBytes: 10)
    try store.storeChunk(Data(repeating: 0x41, count: 8), transfer: "t2", index: 0)
    #expect(throws: UploadError.self) {
      try store.storeChunk(Data(repeating: 0x42, count: 8), transfer: "t2", index: 1)
    }
    #expect(throws: UploadError.missingChunks(expected: 1, found: 0)) {
      try store.assembleChunks(transfer: "t2", expecting: 1, named: "c.mov")
    }
  }

  @Test("A single chunk is measured against the ceiling too")
  func firstChunkIsBounded() {
    let store = temporaryStore(maximumTransferBytes: 4)
    #expect(throws: UploadError.transferTooLarge(limit: 4)) {
      try store.storeChunk(Data(repeating: 0x41, count: 5), transfer: "t3", index: 0)
    }
  }

  @Test("A sweep of a directory that does not exist is not an error")
  func sweepOfMissingDirectory() {
    UploadStore.sweep(
      in: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-absent-\(UUID().uuidString)"),
    )
  }

  // MARK: - Discarding a file a send finished with

  @Test("A staged file is discarded with the directory that held it")
  func discardRemovesTheFileAndItsDirectory() throws {
    let store = temporaryStore()
    defer { try? FileManager.default.removeItem(at: store.directory) }
    let staged = try store.stage(Data("BB test".utf8), named: "photo.png")
    let folder = (staged as NSString).deletingLastPathComponent

    store.discard(staged)
    #expect(!FileManager.default.fileExists(atPath: staged))
    #expect(!FileManager.default.fileExists(atPath: folder))
    #expect(FileManager.default.fileExists(atPath: store.directory.path), "the store went too")
  }

  /// `discard` deletes a whole directory, so what it will touch is held exactly: one of
  /// this store's own `<uuid>` directories. A path it is handed from anywhere else, a
  /// chunked transfer, or a file at the store's top level is left alone.
  @Test("Nothing outside a staged file's own directory is discarded")
  func discardTouchesNothingElse() throws {
    let store = temporaryStore()
    let elsewhere = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-not-the-store-\(UUID().uuidString)")
    defer {
      try? FileManager.default.removeItem(at: store.directory)
      try? FileManager.default.removeItem(at: elsewhere)
    }
    let outsider = elsewhere.appendingPathComponent(UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: outsider, withIntermediateDirectories: true)
    let outsideFile = outsider.appendingPathComponent("photo.png").path
    try Data("BB test".utf8).write(to: URL(fileURLWithPath: outsideFile))
    let topLevel = try store.write(Data("BB test".utf8), named: "photo.png")
    try store.storeChunk(Data("BB test".utf8), transfer: "t1", index: 0)
    let chunkFolder = try #require(
      try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
        .first { $0.hasPrefix(UploadStore.chunkPrefix) })
    let chunkFile = try #require(
      try FileManager.default.contentsOfDirectory(
        atPath: store.directory.appendingPathComponent(chunkFolder).path
      ).first)

    store.discard(outsideFile)
    store.discard(topLevel)
    store.discard(
      store.directory.appendingPathComponent(chunkFolder).appendingPathComponent(chunkFile).path)
    store.discard(store.directory.path)

    #expect(FileManager.default.fileExists(atPath: outsideFile))
    #expect(FileManager.default.fileExists(atPath: topLevel))
    #expect(try store.assembleChunks(transfer: "t1", expecting: 1, named: "c.mov").isEmpty == false)
  }

  @Test("assembleChunks refuses index gaps even when the total chunk count matches")
  func assembleChunksRefusesIndexGap() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-upload-gap-\(UUID().uuidString)")
    let store = UploadStore(directory: directory)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    try store.storeChunk(Data("zero".utf8), transfer: "gap-transfer", index: 0)
    try store.storeChunk(Data("two".utf8), transfer: "gap-transfer", index: 2)

    #expect(throws: UploadError.self) {
      _ = try store.assembleChunks(transfer: "gap-transfer", expecting: 2, named: "gap.bin")
    }
  }

  @Test("Long transfer IDs are bounded and stay distinct across shared prefixes")
  func safeIdentifierBoundsLength() {
    let prefix = String(repeating: "a", count: 120)
    let first = UploadStore.safeIdentifier(prefix + "-1")
    let second = UploadStore.safeIdentifier(prefix + "-2")
    #expect(first.count <= 80)
    #expect(second.count <= 80)
    #expect(first != second)
  }

  @Test("Parallel chunks for one transfer cannot bypass maximumTransferBytes")
  func parallelChunksRespectTransferCeiling() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-upload-race-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = UploadStore(directory: directory, maximumTransferBytes: 100)
    let payload = Data(repeating: 0x41, count: 60)

    let accepted = await withTaskGroup(of: Bool.self) { group in
      for index in 0..<8 {
        group.addTask {
          (try? store.storeChunk(payload, transfer: "race-1", index: index)) != nil
        }
      }
      var count = 0
      for await ok in group where ok { count += 1 }
      return count
    }
    // Every chunk is 60 bytes and the limit is 100, so at most one survives before overflow
    // clears the directory; no parallel pair can leave 120 bytes on disk.
    let chunkDir = directory.appendingPathComponent(UploadStore.chunkPrefix + "race-1")
    let remainingBytes =
      ((try? FileManager.default.contentsOfDirectory(at: chunkDir, includingPropertiesForKeys: nil))
      ?? [])
      .reduce(0) { total, url in
        total + ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
      }
    #expect(accepted >= 1)
    #expect(remainingBytes <= 100)
  }
}
