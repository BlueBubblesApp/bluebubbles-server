//  ZipArchiveSafetyTests
//  An archive is judged by the names it declares before anything is extracted.
//
//  A check that walks the destination AFTER extraction can only see what landed inside it:
//  a member written outside is out of its reach by construction. The same holds for size: a
//  bound checked after extraction is one the disk has already paid for, so the expansion
//  limits are held to what each member declares before anything is written, and to what it
//  actually produces while it is written. These archives are made by hand, byte by byte,
//  because they are exactly what no tool here would write.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import Compression
import Foundation
import Testing

@testable import BBExport

@Suite("ZIP member safety")
struct ZipArchiveSafetyTests {

  /// One entry of a hand-made archive.
  private struct Entry {
    var name: String
    var contents = Data("fine".utf8)
    /// The Unix mode in the external attributes; a symbolic link is `0o120777`.
    var mode: UInt32 = 0o100644
    /// The name the local header gives, when it should disagree with the central one.
    var localName: String?
    /// DEFLATE rather than stored.
    var deflated = false
    /// The uncompressed size both headers declare, when it should disagree with the contents.
    var declaredSize: UInt32?
  }

  /// Limits small enough for a test to exceed with a few kilobytes.
  private static let small = ZipArchive.Limits(perMember: 1024, total: 2048)

  @Test("A name that climbs out of the destination is refused before extraction")
  func parentTraversalIsRefused() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("climb.zip")
    try zip([Entry(name: "export.json"), Entry(name: "../escape.txt")]).write(to: archive)
    let destination = root.appendingPathComponent("inner/destination", isDirectory: true)

    await #expect(throws: ZipArchive.Failure.unsafeMember("../escape.txt")) {
      try await ZipArchive.extract(archive, into: destination)
    }
    // Refused BEFORE `ditto` ran: nothing was extracted anywhere, inside or out.
    #expect(!FileManager.default.fileExists(atPath: destination.path))
    #expect(
      !FileManager.default.fileExists(
        atPath: root.appendingPathComponent("inner/escape.txt").path))
  }

  @Test("An absolute name, a backslash and an empty name are each refused")
  func otherUnsafeNamesAreRefused() throws {
    for name in ["/etc/thing", "..\\escape.txt", "folder/../../escape.txt", ""] {
      #expect(throws: ZipArchive.Failure.unsafeMember(name)) {
        _ = try ZipMembers.names(in: [UInt8](try zip([Entry(name: name)])))
      }
    }
  }

  /// A link extracted first and written through second is how an archive with only
  /// innocent-looking names reaches outside.
  @Test("A symbolic link member is refused")
  func symbolicLinksAreRefused() throws {
    let link = Entry(name: "link", contents: Data("../../outside".utf8), mode: 0o120777)
    #expect(throws: ZipArchive.Failure.unsafeMember("link")) {
      _ = try ZipMembers.names(in: [UInt8](try zip([link, Entry(name: "link/pwned.txt")])))
    }
  }

  /// The central directory is what this check reads; the local header is what a streaming
  /// reader writes to. A member that says one thing in each is listed as safe and
  /// extracted as something else.
  @Test("A member whose two headers disagree about its name is refused")
  func mismatchedLocalNameIsRefused() throws {
    let lying = Entry(name: "settings.json", localName: "../settings.json")
    #expect(throws: ZipArchive.Failure.unsafeMember("settings.json")) {
      _ = try ZipMembers.names(in: [UInt8](try zip([lying])))
    }
  }

  @Test("Something that is not a ZIP is refused as unreadable, not as unsafe")
  func notAZipIsUnreadable() {
    do {
      _ = try ZipMembers.names(in: [UInt8](Data("not an archive at all".utf8)))
      Issue.record("something that is not a ZIP was listed")
    } catch let failure as ZipArchive.Failure {
      guard case .extractFailed = failure else {
        Issue.record("refused as \(failure), not as unreadable")
        return
      }
    } catch {
      Issue.record("refused with \(error)")
    }
  }

  /// The other direction: a check that refuses an ordinary archive is an import that
  /// cannot be used, and looks exactly like a broken file.
  @Test("An ordinary archive, by hand or by ditto, is listed and extracts")
  func ordinaryArchivesPass() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }

    let handMade = root.appendingPathComponent("hand.zip")
    try zip([Entry(name: "export.json"), Entry(name: "folder/settings.json")])
      .write(to: handMade)
    #expect(
      try ZipMembers.read(handMade) == ["export.json", "folder/settings.json"])
    let extracted = root.appendingPathComponent("hand", isDirectory: true)
    try await ZipArchive.extract(handMade, into: extracted)
    #expect(
      FileManager.default.fileExists(
        atPath: extracted.appendingPathComponent("folder/settings.json").path))

    let source = root.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: source.appendingPathComponent("export.json"))
    let made = root.appendingPathComponent("ditto.zip")
    try await ZipArchive.create(contentsOf: source, into: made)
    #expect(try ZipMembers.read(made) == ["export.json"])
  }

  /// `ditto` deflates what it writes, so this is the path every real export takes back in.
  @Test("An archive ditto made extracts to the same bytes")
  func dittoRoundTrip() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("source", isDirectory: true)
    try FileManager.default.createDirectory(
      at: source.appendingPathComponent("folder"), withIntermediateDirectories: true)
    let large = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 >> 7) })
    let files = [
      "export.json": Data(#"{"sections":["settings"]}"#.utf8),
      "folder/settings.json": large,
      "empty.json": Data(),
    ]
    for (name, contents) in files {
      try contents.write(to: source.appendingPathComponent(name))
    }
    let made = root.appendingPathComponent("ditto.zip")
    try await ZipArchive.create(contentsOf: source, into: made)

    let extracted = root.appendingPathComponent("extracted", isDirectory: true)
    try await ZipArchive.extract(made, into: extracted)
    for (name, contents) in files {
      #expect(try Data(contentsOf: extracted.appendingPathComponent(name)) == contents, "\(name)")
    }
  }

  // MARK: How far an archive may expand

  @Test("The export limits are one gibibyte a member and two in all")
  func exportLimits() {
    #expect(ZipArchive.Limits.export == .init(perMember: 1 << 30, total: 2 << 30))
  }

  @Test(
    "A member that declares more than the per-member limit is refused before anything is written")
  func declaredMemberOverLimit() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("big.zip")
    // A megabyte of zeros deflates to about a kilobyte: the shape of a decompression bomb,
    // declared honestly.
    try zip([
      Entry(name: "export.json"),
      Entry(name: "big.json", contents: Data(count: 1 << 20), deflated: true),
    ]).write(to: archive)
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    let error = await #expect(throws: ZipArchive.Failure.self) {
      try await ZipArchive.extract(archive, into: destination, limits: Self.small)
    }
    #expect(error == .memberTooLarge("big.json", limit: 1024))
    #expect(DiagnosticText.sentence(for: try #require(error)).contains("big.json"))
    #expect(!FileManager.default.fileExists(atPath: destination.path), "nothing was written")
  }

  @Test(
    "Members that together declare more than the total limit are refused before anything is written"
  )
  func declaredTotalOverLimit() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("many.zip")
    try zip(
      (0..<3).map { Entry(name: "part\($0).json", contents: Data(count: 800), deflated: true) }
    ).write(to: archive)
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    let error = await #expect(throws: ZipArchive.Failure.self) {
      try await ZipArchive.extract(archive, into: destination, limits: Self.small)
    }
    #expect(error == .archiveTooLarge(limit: 2048))
    #expect(!DiagnosticText.sentence(for: try #require(error)).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: destination.path), "nothing was written")
  }

  /// The case the declared check cannot see: the headers say a few bytes, the DEFLATE stream
  /// says a megabyte. It is stopped at what was declared, while it is written, and what had
  /// already been extracted is removed with it.
  @Test(
    "A member that expands past what it declares is stopped while it is written, and nothing is kept"
  )
  func actualExpansionPastDeclaration() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("lying.zip")
    try zip([
      Entry(name: "export.json"),
      Entry(name: "lying.json", contents: Data(count: 1 << 20), deflated: true, declaredSize: 100),
    ]).write(to: archive)
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    let error = await #expect(throws: ZipArchive.Failure.self) {
      try await ZipArchive.extract(archive, into: destination, limits: Self.small)
    }
    #expect(error == .misdeclaredMember("lying.json"))
    #expect(DiagnosticText.sentence(for: try #require(error)).contains("lying.json"))
    #expect(!FileManager.default.fileExists(atPath: destination.path), "nothing was kept")
  }

  @Test("An archive file larger than the total limit is refused unread")
  func archiveFileOverLimit() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let archive = root.appendingPathComponent("stored.zip")
    try zip([Entry(name: "export.json", contents: Data(count: 4096))]).write(to: archive)
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    await #expect(throws: ZipArchive.Failure.archiveTooLarge(limit: 2048)) {
      try await ZipArchive.extract(archive, into: destination, limits: Self.small)
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test("An encrypted member, or one compressed with another method, is refused")
  func unsupportedMembers() throws {
    var bytes = [UInt8](try zip([Entry(name: "export.json")]))
    #expect(try ZipMembers.names(in: bytes) == ["export.json"])
    // The central record's method field, then its flags, as another tool might set them.
    let central = try #require(centralRecordOffset(in: bytes))
    bytes[central + 10] = 12  // bzip2
    #expect(throws: ZipArchive.Failure.unsupportedMember("export.json")) {
      _ = try ZipMembers.names(in: bytes)
    }
    bytes[central + 10] = 0
    bytes[central + 8] = 1  // encrypted
    #expect(throws: ZipArchive.Failure.unsupportedMember("export.json")) {
      _ = try ZipMembers.names(in: bytes)
    }
  }

  @Test("A member whose bytes do not match its checksum is refused, and nothing is kept")
  func checksumMismatch() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    var bytes = [UInt8](try zip([Entry(name: "export.json", contents: Data("fine".utf8))]))
    // The stored contents follow the local header and the name.
    bytes[30 + "export.json".utf8.count] ^= 0xFF
    let archive = root.appendingPathComponent("flipped.zip")
    try Data(bytes).write(to: archive)
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    await #expect(throws: ZipArchive.Failure.self) {
      try await ZipArchive.extract(archive, into: destination)
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  @Test("A non-regular path is refused before reading")
  func nonRegularArchivePathIsRefused() async throws {
    let root = try scratch()
    defer { try? FileManager.default.removeItem(at: root) }
    let destination = root.appendingPathComponent("destination", isDirectory: true)

    await #expect(throws: ZipArchive.Failure.self) {
      try await ZipArchive.extract(root, into: destination)
    }
    #expect(!FileManager.default.fileExists(atPath: destination.path))
  }

  // MARK: Making archives by hand

  private func scratch() throws -> URL {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-zip-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
  }

  /// A ZIP with every field written out, so a test can say exactly what an archive
  /// declares. Stored unless an entry asks to be deflated.
  private func zip(_ entries: [Entry]) throws -> Data {
    var body = Data()
    var directory = Data()
    for entry in entries {
      let name = Data(entry.name.utf8)
      let localName = Data((entry.localName ?? entry.name).utf8)
      let crc = crc32(entry.contents)
      let stored = entry.deflated ? try deflate(entry.contents) : entry.contents
      let method: UInt16 = entry.deflated ? 8 : 0
      let compressedSize = UInt32(stored.count)
      let size = entry.declaredSize ?? UInt32(entry.contents.count)
      let offset = UInt32(body.count)

      body.append(le32(0x0403_4b50))
      body.append(le16(20))  // version needed
      body.append(le16(0))  // flags
      body.append(le16(method))
      body.append(le32(0))  // time and date
      body.append(le32(crc))
      body.append(le32(compressedSize))
      body.append(le32(size))
      body.append(le16(UInt16(localName.count)))
      body.append(le16(0))  // extra
      body.append(localName)
      body.append(stored)

      directory.append(le32(0x0201_4b50))
      directory.append(le16(3 << 8 | 20))  // made by Unix
      directory.append(le16(20))
      directory.append(le16(0))  // flags
      directory.append(le16(method))
      directory.append(le32(0))
      directory.append(le32(crc))
      directory.append(le32(compressedSize))
      directory.append(le32(size))
      directory.append(le16(UInt16(name.count)))
      directory.append(le16(0))  // extra
      directory.append(le16(0))  // comment
      directory.append(le16(0))  // disk
      directory.append(le16(0))  // internal attributes
      directory.append(le32(entry.mode << 16))
      directory.append(le32(offset))
      directory.append(name)
    }
    var archive = body
    archive.append(directory)
    archive.append(le32(0x0605_4b50))
    archive.append(le16(0))
    archive.append(le16(0))
    archive.append(le16(UInt16(entries.count)))
    archive.append(le16(UInt16(entries.count)))
    archive.append(le32(UInt32(directory.count)))
    archive.append(le32(UInt32(body.count)))
    archive.append(le16(0))
    return archive
  }

  private func le16(_ value: UInt16) -> Data {
    Data([UInt8(value & 0xFF), UInt8(value >> 8)])
  }

  private func le32(_ value: UInt32) -> Data {
    Data((0..<4).map { UInt8((value >> (8 * $0)) & 0xFF) })
  }

  /// Raw DEFLATE, as a ZIP member holds it.
  private func deflate(_ data: Data) throws -> Data {
    let capacity = data.count + 1024
    var output = [UInt8](repeating: 0, count: capacity)
    let count = data.withUnsafeBytes { source in
      compression_encode_buffer(
        &output, capacity, source.bindMemory(to: UInt8.self).baseAddress!, data.count, nil,
        COMPRESSION_ZLIB)
    }
    #expect(count > 0, "the fixture could not be deflated")
    return Data(output[..<count])
  }

  /// Where the first central-directory record starts.
  private func centralRecordOffset(in bytes: [UInt8]) -> Int? {
    let signature: [UInt8] = [0x50, 0x4B, 0x01, 0x02]
    return (0...(bytes.count - 4)).first { Array(bytes[$0..<($0 + 4)]) == signature }
  }

  /// The ZIP checksum, bit by bit: slow, and a megabyte of fixture is the most it sees.
  private func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data {
      crc ^= UInt32(byte)
      for _ in 0..<8 {
        crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1
      }
    }
    return ~crc
  }
}
