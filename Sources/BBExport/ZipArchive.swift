//  ZipArchive
//  Making the ZIP through `ditto`; reading one in this process, judged and bounded.
//
//  **An archive is made by `ditto`**, rather than by a dependency or by hand: it ships on
//  every Mac, writes ordinary ZIPs, and is reached through `BBCore.Subprocess`, which is the
//  only way this codebase constructs a process.
//
//  **Every member is judged BEFORE anything is extracted.** A ZIP can name
//  `../../../etc/thing`, an absolute path, or a symbolic link that a later member is written
//  through, and an archive that walks out of its destination is the classic way a restore
//  becomes an overwrite. A check made afterwards by walking the destination cannot see a file
//  written OUTSIDE it: by the time anything could look, the overwrite has happened. So
//  `ZipMembers` reads the archive's own directory first (the central directory, and each
//  entry's local header, which is where a mismatched name would hide) and refuses the whole
//  archive on one bad member.
//
//  **Expansion is bounded, and the bound is held while the bytes are written.** An import
//  takes a file from outside this server by definition, and a few kilobytes of DEFLATE can
//  expand to gigabytes, or members can share one run of compressed bytes so that each counts
//  it again: either fills the disk under `$TMPDIR` before anything reads the result. So the
//  sizes each member DECLARES are held to `Limits` before a byte is written, and each member
//  is then inflated in chunks and refused the moment it produces more than it declared, so a
//  member that lies about its size stops at the size it claimed. A bound checked after
//  extraction is one the disk has already paid for, which is why extraction is done here
//  rather than by `ditto`, which cannot be stopped part way through a member: decompression
//  itself is Apple's (the Compression framework's raw DEFLATE), and only the two methods an
//  export is written with, stored and deflated, are accepted.
//
//  A refusal removes whatever this extraction wrote, so nothing is left half-written for the
//  caller to find. What is extracted is then walked once more and held to what was listed: a
//  regular file or a directory, each one a listed member or a folder one sits in.

import BBCore
import Compression
import Foundation

package enum ZipArchive {

  /// Long enough for a large contact table on a slow disk, short enough that a wedged
  /// `ditto` cannot hold a UI action open for ever. `Subprocess` requires one on purpose.
  static let timeout: Duration = .seconds(120)

  static let ditto = "/usr/bin/ditto"

  /// How far an archive may expand when it is extracted.
  package struct Limits: Sendable, Equatable {
    /// The most any one member may expand to, in bytes.
    package let perMember: Int
    /// The most all the members together may expand to, in bytes. Also the largest archive
    /// file that is read at all, since the archive is read into memory to be judged.
    package let total: Int

    package init(perMember: Int, total: Int) {
      self.perMember = perMember
      self.total = total
    }

    /// What an import of a server export allows: one gibibyte a member, two in all.
    ///
    /// The largest member an export writes is the client backups section, which holds every
    /// document a client stored, each up to the HTTP body ceiling of 100 MB, base64-encoded
    /// in JSON. A member past a gibibyte would take about eight documents at that ceiling,
    /// and the exporter builds each section in memory before writing it. Contacts are rows
    /// of text with no pictures, and every other section is kilobytes. Two gibibytes in all
    /// leaves room for both large sections at once, and is what a crafted archive can cost
    /// the disk at most.
    package static let export = Limits(perMember: 1 << 30, total: 2 << 30)
  }

  package enum Failure: BBError, CustomStringConvertible, Equatable {
    case archiveFailed(String)
    case extractFailed(String)
    /// A member tried to write outside the destination, or through a link. See the header.
    case unsafeMember(String)
    /// A member declares, or would expand to, more than `Limits.perMember`.
    case memberTooLarge(String, limit: Int)
    /// The members together, or the archive file itself, exceed `Limits.total`.
    case archiveTooLarge(limit: Int)
    /// A member held more bytes than its header declared: a damaged or crafted archive.
    case misdeclaredMember(String)
    /// A member that is encrypted, or compressed with a method no export uses.
    case unsupportedMember(String)

    package var code: String {
      switch self {
      case .archiveFailed: "export.archive_failed"
      case .extractFailed: "export.extract_failed"
      case .unsafeMember: "export.unsafe_member"
      case .memberTooLarge: "export.member_too_large"
      case .archiveTooLarge: "export.archive_too_large"
      case .misdeclaredMember: "export.misdeclared_member"
      case .unsupportedMember: "export.unsupported_member"
      }
    }
    package var domain: Subsystem { .export }
    package var title: String { "The archive could not be used" }
    /// The CLI prints this, so it is the same sentence the app shows.
    package var description: String { body }

    package var body: String {
      switch self {
      case .archiveFailed(let detail): "The archive could not be created: \(detail)"
      case .extractFailed(let detail): "The archive could not be opened: \(detail)"
      case .unsafeMember(let name):
        "This archive contains an entry that would be written outside the folder it was "
          + "extracted into (\(name)). It has been refused."
      case .memberTooLarge(let name, let limit):
        "An entry in this archive (\(name)) would expand to more than \(Self.size(limit)), "
          + "which is more than any export holds. It has been refused and nothing was kept."
      case .archiveTooLarge(let limit):
        "This archive would take more than \(Self.size(limit)) to open, which is more than "
          + "any export holds. It has been refused and nothing was kept."
      case .misdeclaredMember(let name):
        "An entry in this archive (\(name)) holds more data than it says it does, so the "
          + "file is damaged or was not made by this server. It has been refused and nothing "
          + "was kept."
      case .unsupportedMember(let name):
        "An entry in this archive (\(name)) is encrypted or compressed in a way exports never "
          + "are, so it cannot be opened. It has been refused."
      }
    }

    private static func size(_ bytes: Int) -> String {
      ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .binary)
    }
  }

  /// Zips the CONTENTS of `directory` into `destination`.
  ///
  /// `--sequesterRsrc` keeps resource forks in `__MACOSX` rather than inline, and
  /// `--keepParent` is deliberately NOT passed: an export whose members are
  /// `export.json` and `settings.json` is one a person can open and read, and one whose
  /// members all sit under a directory named after a temporary folder is not.
  package static func create(contentsOf directory: URL, into destination: URL) async throws {
    let result = try await Subprocess.run(
      ditto,
      ["-c", "-k", "--sequesterRsrc", directory.path, destination.path],
      timeout: timeout
    )
    guard result.succeeded else {
      throw Failure.archiveFailed(result.text.trimmingCharacters(in: .whitespacesAndNewlines))
    }
  }

  /// Extracts `archive` into a new directory.
  ///
  /// Judges every member first and refuses the archive before anything is written if one
  /// is unsafe, unsupported or declares more than `limits` allows; then writes each member,
  /// refusing one that produces more than it declared. A refusal after the directory was
  /// made removes it. The caller still owns the directory on success, and removes it on
  /// every path of its own.
  ///
  /// Runs on a thread of its own: a large member is seconds of inflating and writing, which
  /// would otherwise hold a thread of the cooperative pool. A canceled caller stops it at the
  /// next chunk.
  package static func extract(
    _ archive: URL, into directory: URL, limits: Limits = .export
  ) async throws {
    try await onOwnThread { isCanceled in
      try ZipExtraction.run(archive, into: directory, limits: limits, isCanceled: isCanceled)
    }
  }

  /// Everything extracted must be what was listed: a regular file or a directory, each a
  /// listed member or a folder one sits in. See the header.
  ///
  /// Compared on the RESOLVED root, because `/tmp` is a symlink to `/private/tmp` on this
  /// platform and the enumerator reports paths under whichever it was handed.
  fileprivate static func verifyExtracted(in directory: URL, listed: [String]) throws {
    let root = directory.resolvingSymlinksInPath().standardizedFileURL
    var allowed = Set<String>()
    for member in listed {
      var path = member.hasSuffix("/") ? String(member.dropLast()) : member
      while !path.isEmpty {
        allowed.insert(path)
        guard let slash = path.lastIndex(of: "/") else { break }
        path = String(path[..<slash])
      }
    }

    let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey]
    guard
      let walk = FileManager.default.enumerator(
        at: root, includingPropertiesForKeys: keys, options: [])
    else {
      throw Failure.extractFailed("the extracted files could not be listed")
    }
    for case let url as URL in walk {
      let path = url.standardizedFileURL.path
      guard path.hasPrefix(root.path + "/") else {
        throw Failure.unsafeMember(url.lastPathComponent)
      }
      let relative = String(path.dropFirst(root.path.count + 1))
      let kind = try url.resourceValues(forKeys: Set(keys))
      let isPlain =
        kind.isSymbolicLink != true && (kind.isRegularFile == true || kind.isDirectory == true)
      guard isPlain, allowed.contains(relative) else {
        throw Failure.unsafeMember(relative)
      }
    }
  }
}

/// The synchronous extraction `ZipArchive.extract` runs on its own thread.
enum ZipExtraction {

  /// Bytes inflated or copied per step: the granularity at which a member's size and a
  /// cancellation are checked.
  static let chunkSize = 64 * 1024

  static func run(
    _ archive: URL, into directory: URL, limits: ZipArchive.Limits,
    isCanceled: () -> Bool
  ) throws {
    let bytes = try ZipMembers.load(archive, limit: limits.total)
    let members = try ZipMembers.members(in: bytes)
    try check(members, against: limits)

    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700]
    )
    do {
      let root = directory.resolvingSymlinksInPath().standardizedFileURL
      for member in members {
        if isCanceled() { throw CancellationError() }
        try write(member, from: bytes, under: root, isCanceled: isCanceled)
      }
      try ZipArchive.verifyExtracted(in: directory, listed: members.map(\.name))
    } catch {
      // The refusal being thrown is what the caller acts on. A directory this cannot remove
      // is removed again by the importer's own `discard`, which logs it if that fails too.
      try? FileManager.default.removeItem(at: directory)
      throw error
    }
  }

  /// The declared sizes, held to the limits before anything is written.
  static func check(_ members: [ZipMembers.Member], against limits: ZipArchive.Limits) throws {
    var total = 0
    for member in members {
      guard member.uncompressedSize <= limits.perMember else {
        throw ZipArchive.Failure.memberTooLarge(member.name, limit: limits.perMember)
      }
      total += member.uncompressedSize
      guard total <= limits.total else {
        throw ZipArchive.Failure.archiveTooLarge(limit: limits.total)
      }
    }
  }

  private static func write(
    _ member: ZipMembers.Member, from bytes: Data, under root: URL, isCanceled: () -> Bool
  ) throws {
    let url = root.appendingPathComponent(member.name).standardizedFileURL
    guard url.path.hasPrefix(root.path + "/") else {
      throw ZipArchive.Failure.unsafeMember(member.name)
    }
    if member.isDirectory {
      guard member.uncompressedSize == 0 else {
        throw ZipArchive.Failure.misdeclaredMember(member.name)
      }
      try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return
    }

    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    guard
      FileManager.default.createFile(
        atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
    else {
      throw ZipArchive.Failure.extractFailed("\(member.name) could not be written.")
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }  // A failed close after a failed write is the write's error.

    var written = 0
    var checksum = CRC32()
    let emit: (UnsafeBufferPointer<UInt8>) throws -> Void = { chunk in
      written += chunk.count
      // Held to what the member DECLARED, which `check` held to the limits: a member that
      // lies stops at the size it claimed, not at the size it would reach.
      guard written <= member.uncompressedSize else {
        throw ZipArchive.Failure.misdeclaredMember(member.name)
      }
      checksum.update(chunk)
      try handle.write(contentsOf: Data(buffer: chunk))
    }

    switch member.method {
    case .stored:
      guard member.compressedSize == member.uncompressedSize else {
        throw ZipArchive.Failure.misdeclaredMember(member.name)
      }
      try copy(member, from: bytes, emit: emit, isCanceled: isCanceled)
    case .deflated:
      try inflate(member, from: bytes, emit: emit, isCanceled: isCanceled)
    }

    guard written == member.uncompressedSize, checksum.value == member.crc32 else {
      throw ZipArchive.Failure.extractFailed("\(member.name) is damaged.")
    }
  }

  private static func copy(
    _ member: ZipMembers.Member, from bytes: Data,
    emit: (UnsafeBufferPointer<UInt8>) throws -> Void, isCanceled: () -> Bool
  ) throws {
    try bytes.withUnsafeBytes { raw in
      let buffer = raw.bindMemory(to: UInt8.self)
      var offset = member.dataOffset
      let end = member.dataOffset + member.compressedSize
      while offset < end {
        if isCanceled() { throw CancellationError() }
        let count = min(chunkSize, end - offset)
        try emit(UnsafeBufferPointer(rebasing: buffer[offset..<(offset + count)]))
        offset += count
      }
    }
  }

  /// Raw DEFLATE, a chunk at a time, through the Compression framework.
  private static func inflate(
    _ member: ZipMembers.Member, from bytes: Data,
    emit: (UnsafeBufferPointer<UInt8>) throws -> Void, isCanceled: () -> Bool
  ) throws {
    let damaged = ZipArchive.Failure.extractFailed("\(member.name) is damaged.")
    let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
    defer { stream.deallocate() }
    guard
      compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        == COMPRESSION_STATUS_OK
    else { throw damaged }
    defer { compression_stream_destroy(stream) }

    let output = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
    defer { output.deallocate() }

    try bytes.withUnsafeBytes { raw in
      let buffer = raw.bindMemory(to: UInt8.self)
      guard let base = buffer.baseAddress else { throw damaged }
      stream.pointee.src_ptr = base + member.dataOffset
      stream.pointee.src_size = member.compressedSize
      while true {
        if isCanceled() { throw CancellationError() }
        stream.pointee.dst_ptr = output
        stream.pointee.dst_size = chunkSize
        let status = compression_stream_process(
          stream, Int32(bitPattern: COMPRESSION_STREAM_FINALIZE.rawValue))
        let produced = chunkSize - stream.pointee.dst_size
        if produced > 0 { try emit(UnsafeBufferPointer(start: output, count: produced)) }
        switch status {
        case COMPRESSION_STATUS_END: return
        case COMPRESSION_STATUS_OK:
          // Input spent and nothing produced: the stream was cut short and will not end.
          if produced == 0, stream.pointee.src_size == 0 { throw damaged }
        default: throw damaged
        }
      }
    }
  }
}

/// The ZIP checksum, a table at a time.
struct CRC32 {
  private static let table: [UInt32] = (0..<256).map { index in
    var value = UInt32(index)
    for _ in 0..<8 { value = value & 1 == 1 ? (value >> 1) ^ 0xEDB8_8320 : value >> 1 }
    return value
  }

  private var state: UInt32 = 0xFFFF_FFFF

  mutating func update(_ bytes: UnsafeBufferPointer<UInt8>) {
    for byte in bytes {
      state = Self.table[Int((state ^ UInt32(byte)) & 0xFF)] ^ (state >> 8)
    }
  }

  var value: UInt32 { ~state }
}

/// The members a ZIP declares, read without extracting anything.
///
/// Only the directory is parsed: the end-of-central-directory record, each central-directory
/// entry, and the local header each entry points at. A ZIP64 archive is refused rather than
/// parsed: an export is a handful of JSON files, nowhere near the four-gigabyte or
/// 65,535-entry limits that make one necessary.
enum ZipMembers {

  /// One entry, as its central-directory record and local header describe it.
  struct Member: Equatable {
    enum Method: Equatable {
      case stored
      case deflated
    }

    let name: String
    let method: Method
    let crc32: UInt32
    let compressedSize: Int
    let uncompressedSize: Int
    /// Where the member's bytes start, past its local header.
    let dataOffset: Int

    var isDirectory: Bool { name.hasSuffix("/") }
  }

  private static let endSignature: UInt32 = 0x0605_4b50
  private static let centralSignature: UInt32 = 0x0201_4b50
  private static let localSignature: UInt32 = 0x0403_4b50
  private static let endRecordLength = 22
  private static let centralHeaderLength = 46
  private static let localHeaderLength = 30
  /// `S_IFMT` and `S_IFLNK`, as a Unix-made entry carries them in its external attributes.
  private static let fileTypeMask: UInt32 = 0o170000
  private static let symbolicLink: UInt32 = 0o120000
  private static let unixHost: UInt8 = 3
  /// General-purpose flag bit 0: the member is encrypted.
  private static let encryptedFlag: UInt16 = 1

  /// The archive's bytes, memory-mapped without copying onto the heap, and refused unread when
  /// the path is not a regular file or is larger than `limit`.
  static func load(_ archive: URL, limit: Int) throws -> Data {
    let data: Data
    do {
      let values = try archive.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard values.isRegularFile == true else {
        throw ZipArchive.Failure.extractFailed("only a regular file can be read as an archive.")
      }
      let size = values.fileSize ?? 0
      guard size <= limit else { throw ZipArchive.Failure.archiveTooLarge(limit: limit) }
      data = try Data(contentsOf: archive, options: .mappedIfSafe)
      guard data.count <= limit else { throw ZipArchive.Failure.archiveTooLarge(limit: limit) }
    } catch let failure as ZipArchive.Failure {
      throw failure
    } catch {
      throw ZipArchive.Failure.extractFailed(DiagnosticText.sentence(for: error))
    }
    return data
  }

  /// Every member's name, in central-directory order, or the refusal.
  static func read(_ archive: URL) throws -> [String] {
    try members(in: load(archive, limit: ZipArchive.Limits.export.total)).map(\.name)
  }

  /// The parse, on bytes, so a test can hand it an archive no tool would write.
  static func names(in bytes: [UInt8]) throws -> [String] {
    try members(in: Data(bytes)).map(\.name)
  }

  /// Every member, in central-directory order, or the refusal.
  static func members(in bytes: Data) throws -> [Member] {
    try bytes.withUnsafeBytes { raw in
      try members(in: raw.bindMemory(to: UInt8.self))
    }
  }

  private static func members(in bytes: UnsafeBufferPointer<UInt8>) throws -> [Member] {
    let end = try endRecord(in: bytes)
    let count = Int(bytes.u16(at: end + 10))
    let directoryOffset = Int(bytes.u32(at: end + 16))
    guard count != 0xFFFF, directoryOffset != 0xFFFF_FFFF else {
      throw notReadable("it is a ZIP64 archive, which no export is")
    }

    var members: [Member] = []
    var cursor = directoryOffset
    for _ in 0..<count {
      let (member, nextCursor) = try readMember(at: cursor, in: bytes)
      members.append(member)
      cursor = nextCursor
    }
    return members
  }

  private static func readMember(at cursor: Int, in bytes: UnsafeBufferPointer<UInt8>) throws -> (
    member: Member, nextCursor: Int
  ) {
    guard bytes.has(centralHeaderLength, at: cursor),
      bytes.u32(at: cursor) == centralSignature
    else { throw notReadable("its list of contents is damaged") }
    let madeBy = UInt8(bytes.u16(at: cursor + 4) >> 8)
    let flags = bytes.u16(at: cursor + 8)
    let method = bytes.u16(at: cursor + 10)
    let crc = bytes.u32(at: cursor + 16)
    let compressedSize = bytes.u32(at: cursor + 20)
    let uncompressedSize = bytes.u32(at: cursor + 24)
    let nameLength = Int(bytes.u16(at: cursor + 28))
    let extraLength = Int(bytes.u16(at: cursor + 30))
    let commentLength = Int(bytes.u16(at: cursor + 32))
    let attributes = bytes.u32(at: cursor + 38)
    let localOffset = Int(bytes.u32(at: cursor + 42))
    guard bytes.has(nameLength, at: cursor + centralHeaderLength) else {
      throw notReadable("its list of contents is damaged")
    }
    let raw = Array(
      bytes[(cursor + centralHeaderLength)..<(cursor + centralHeaderLength + nameLength)])
    let name = String(decoding: raw, as: UTF8.self)

    try judge(name, raw: raw)
    if madeBy == unixHost, (attributes >> 16) & fileTypeMask == symbolicLink {
      throw ZipArchive.Failure.unsafeMember(name)
    }
    let dataOffset = try localDataOffset(
      for: name, raw: raw, localOffset: localOffset, in: bytes)

    // A size of all ones is a ZIP64 marker, whose real size lives in an extra field this
    // reader does not parse; an export never needs one.
    guard compressedSize != 0xFFFF_FFFF, uncompressedSize != 0xFFFF_FFFF else {
      throw notReadable("it is a ZIP64 archive, which no export is")
    }
    guard flags & encryptedFlag == 0 else { throw ZipArchive.Failure.unsupportedMember(name) }
    let kind: Member.Method
    switch method {
    case 0: kind = .stored
    case 8: kind = .deflated
    default: throw ZipArchive.Failure.unsupportedMember(name)
    }
    guard bytes.has(Int(compressedSize), at: dataOffset) else {
      throw notReadable("an entry runs past the end of the file")
    }

    let member = Member(
      name: name, method: kind, crc32: crc, compressedSize: Int(compressedSize),
      uncompressedSize: Int(uncompressedSize), dataOffset: dataOffset)
    return (member, cursor + centralHeaderLength + nameLength + extraLength + commentLength)
  }

  /// Validates the local file header against the central directory name and returns the
  /// byte offset where compressed payload bytes begin.
  private static func localDataOffset(
    for name: String, raw: [UInt8], localOffset: Int, in bytes: UnsafeBufferPointer<UInt8>
  ) throws -> Int {
    // The name the local header gives is the one some readers write to. A member whose
    // two names disagree is listed as one thing and extracted as another.
    guard bytes.has(localHeaderLength, at: localOffset),
      bytes.u32(at: localOffset) == localSignature
    else { throw notReadable("an entry points at nothing") }
    let localLength = Int(bytes.u16(at: localOffset + 26))
    let localExtraLength = Int(bytes.u16(at: localOffset + 28))
    guard localLength == raw.count,
      bytes.has(localLength, at: localOffset + localHeaderLength),
      Array(
        bytes[(localOffset + localHeaderLength)..<(localOffset + localHeaderLength + localLength)]
      )
        == raw
    else { throw ZipArchive.Failure.unsafeMember(name) }
    return localOffset + localHeaderLength + localLength + localExtraLength
  }

  /// A name that could put a file anywhere but under the destination is refused.
  ///
  /// A backslash is refused outright rather than read as a separator or as a character:
  /// readers disagree about which it is, and no export contains one.
  private static func judge(_ name: String, raw: [UInt8]) throws {
    let components = name.split(separator: "/", omittingEmptySubsequences: false)
    guard !raw.isEmpty, !raw.contains(0), !name.hasPrefix("/"), !name.contains("\\"),
      !components.contains("..")
    else { throw ZipArchive.Failure.unsafeMember(name) }
  }

  /// The end-of-central-directory record: the last occurrence of its signature, searched
  /// backwards over the longest comment the format allows.
  private static func endRecord(in bytes: UnsafeBufferPointer<UInt8>) throws -> Int {
    guard bytes.count >= endRecordLength else { throw notReadable("it is too short") }
    let earliest = max(0, bytes.count - endRecordLength - Int(UInt16.max))
    var candidate = bytes.count - endRecordLength
    while candidate >= earliest {
      if bytes.u32(at: candidate) == endSignature { return candidate }
      candidate -= 1
    }
    throw notReadable("it is not a ZIP archive")
  }

  private static func notReadable(_ why: String) -> ZipArchive.Failure {
    .extractFailed("\(why).")
  }
}

extension UnsafeBufferPointer<UInt8> {
  /// Whether `length` bytes start at `offset`.
  fileprivate func has(_ length: Int, at offset: Int) -> Bool {
    offset >= 0 && length >= 0 && offset <= count - length
  }

  /// Little-endian, as every ZIP field is. The caller has checked the bounds.
  fileprivate func u16(at offset: Int) -> UInt16 {
    UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
  }

  fileprivate func u32(at offset: Int) -> UInt32 {
    UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16
      | UInt32(self[offset + 3]) << 24
  }
}
