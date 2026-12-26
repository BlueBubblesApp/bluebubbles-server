//  OutgoingFiles
//  The one folder an assistant may send a file from, and where an attachment it asked for is
//  put.
//
//  This process holds Full Disk Access, and what an assistant sends can be steered by a
//  message it read. A send that took a path would let either one put a key, a mailbox or
//  `chat.db` in a conversation, on behalf of a program that cannot open those files itself.
//  So a file is named, never located: it has to be in this folder already, which means that
//  something able to read it chose to put it there. The same reasoning as
//  `UploadStore.confined(_:extraRoots:)`, one step narrower.
//
//  **A link is not a file.** The folder is writable by every program the person runs, so a
//  link placed in it is a path by another name. The folder is opened without following a link,
//  the file is opened inside it the same way, and a file with a second hard link is refused.
//  What is sent is a copy of the file that was opened and checked, so replacing it afterwards
//  changes nothing.
//
//  **An attachment is saved here with a receipt**, an extended attribute saying which token it
//  was saved for and when. The receipt does two things. It is how the server knows its own
//  copies, which it deletes after a day, and only while nobody has changed them: anything else
//  in the folder may be the one copy of something, and is never deleted. And it keeps a file
//  to its token: a name is easy to guess, and another token, which may not be able to read the
//  chat the file came from, is told there is no such file.
//
//  A saved file came from somebody else, so it is quarantined as a download is and is never
//  executable.

import BBCore
import BBMedia
import Darwin
import Foundation

package struct OutgoingFiles: Sendable {

  /// What a file in the folder is, before it is sent.
  package struct File: Sendable, Equatable {
    package let name: String
    package let byteCount: Int
    package let modifiedAt: Date
    /// The token the server saved it for, or nil for a file somebody put there.
    package let savedFor: String?

    package init(name: String, byteCount: Int, modifiedAt: Date, savedFor: String? = nil) {
      self.savedFor = savedFor
      self.name = name
      self.byteCount = byteCount
      self.modifiedAt = modifiedAt
    }
  }

  package enum Refusal: BBError, Equatable {
    /// A path, a hidden name, or characters a reader could not see.
    case badName
    case missing
    /// A folder, a link, or anything else that is not one plain file.
    case notAFile
    case empty
    case tooLarge

    package var code: String {
      switch self {
      case .badName: "outgoing_file.bad_name"
      case .missing: "outgoing_file.missing"
      case .notAFile: "outgoing_file.not_a_file"
      case .empty: "outgoing_file.empty"
      case .tooLarge: "outgoing_file.too_large"
      }
    }

    package var domain: Subsystem { .interfaces }

    package var title: String { "The file cannot be sent" }

    package var body: String {
      switch self {
      case .badName:
        "The name must be a file's own name, such as photo.jpg: not a path, not hidden, and "
          + "with no invisible characters."
      case .missing: "There is no file with that name in the folder files are sent from."
      case .notAFile:
        "That is a folder, a link or a special file. Copy the file itself there; put several "
          + "files in a zip."
      case .empty: "That file is empty."
      case .tooLarge: "That file is over 100 MB, which is the most Messages sends."
      }
    }
  }

  package static let byteLimit = 100 * 1024 * 1024
  /// How long a saved attachment is kept.
  package static let savedLifetime: TimeInterval = 86_400

  private let directory: URL
  private let uploads: UploadStore

  package init(directory: URL = ApplicationSupport.outgoing, uploads: UploadStore) {
    self.directory = directory
    self.uploads = uploads
  }

  /// The folder as a person or an assistant is told of it, without the account's name.
  package var displayPath: String {
    let home = ApplicationSupport.realHomeDirectory
    let path = directory.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
  }

  /// Makes the folder, readable by this account alone.
  package func prepare() throws {
    try FileManager.default.createDirectory(
      at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
  }

  /// What `name` is, if it may be sent.
  package func file(named name: String) throws -> File {
    let opened = try open(name)
    close(opened.descriptor)
    return opened.file
  }

  /// Runs `send` with the path of a copy of `name`, and deletes the copy afterwards.
  package func withCopy<Result: Sendable>(
    of name: String, _ send: (String) async throws -> Result
  ) async throws -> Result {
    let path = try copy(name)
    defer { uploads.discard(path) }
    return try await send(path)
  }

  private func copy(_ name: String) throws -> String {
    let opened = try open(name)
    defer { close(opened.descriptor) }
    let temporary = FileManager.default.temporaryDirectory
      .appendingPathComponent("bluebubbles-outgoing-\(UUID().uuidString)")
    let target = Darwin.open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard target >= 0 else { throw Self.systemError() }
    do {
      defer { close(target) }
      guard fcopyfile(opened.descriptor, target, nil, copyfile_flags_t(COPYFILE_DATA)) == 0
      else { throw Self.systemError() }
      return try uploads.stage(movingFileAt: temporary, named: name)
    } catch {
      // The error thrown is the one worth reporting; the system clears this folder itself.
      try? FileManager.default.removeItem(at: temporary)
      throw error
    }
  }

  private func open(_ name: String) throws -> (descriptor: Int32, file: File) {
    guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0"),
      name == AttachmentFilename.sanitized(name)
    else { throw Refusal.badName }
    let folder = try openFolder()
    defer { close(folder) }
    return try open(name, in: folder)
  }

  private func openFolder() throws -> Int32 {
    let folder = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    guard folder >= 0 else {
      if errno == ENOENT { throw Refusal.missing }
      throw errno == ELOOP || errno == ENOTDIR ? Refusal.notAFile : Self.systemError()
    }
    return folder
  }

  private func open(
    _ name: String, in folder: Int32
  ) throws -> (descriptor: Int32, file: File) {
    // Without O_NONBLOCK a named pipe would hold this thread until something wrote to it.
    let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    guard descriptor >= 0 else {
      switch errno {
      case ENOENT: throw Refusal.missing
      case ELOOP, ENXIO, EOPNOTSUPP: throw Refusal.notAFile
      default: throw Self.systemError()
      }
    }
    do {
      return (descriptor, try Self.checked(descriptor, name: name, links: .singleLinkOnly))
    } catch {
      close(descriptor)
      throw error
    }
  }

  private enum LinkPolicy {
    case singleLinkOnly
    case allowHardLinks
  }

  private static func checked(_ descriptor: Int32, name: String, links: LinkPolicy) throws -> File {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw systemError() }
    guard info.st_mode & S_IFMT == S_IFREG else { throw Refusal.notAFile }
    if links == .singleLinkOnly {
      guard info.st_nlink == 1 else { throw Refusal.notAFile }
    }
    guard info.st_size > 0 else { throw Refusal.empty }
    guard info.st_size <= byteLimit else { throw Refusal.tooLarge }
    return File(
      name: name, byteCount: Int(info.st_size),
      modifiedAt: Date(
        timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
          + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000),
      savedFor: SavedReceipt.read(descriptor)?.token)
  }

  static func systemError() -> any Error {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
  }
}

// MARK: - Saving an attachment

extension OutgoingFiles {

  /// Puts a copy of the file at `path` in the folder for `token`, under `name` or the nearest
  /// name that is free. Asked again for the same `attachment`, answers the copy already
  /// there, kept for another day.
  package func save(
    _ path: String, named name: String, attachment: String, for token: String, now: Date = Date()
  ) throws -> File {
    try prepare()
    let source = Darwin.open(path, O_RDONLY | O_NONBLOCK)
    guard source >= 0 else { throw errno == ENOENT ? Refusal.missing : Self.systemError() }
    defer { close(source) }
    // Source attachments from Messages' store may carry hard links (for example, APFS
    // deduplication or attachment copies); the saved copy written below is freshly created
    // with `nlink == 1`.
    let original = try Self.checked(source, name: name, links: .allowHardLinks)
    let folder = try openFolder()
    defer { close(folder) }
    for number in 1...Self.nameAttempts {
      let candidate = Self.numbered(name, number)
      let target = openat(
        folder, candidate, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
      if target >= 0 {
        defer { close(target) }
        do {
          guard fcopyfile(source, target, nil, copyfile_flags_t(COPYFILE_DATA)) == 0 else {
            throw Self.systemError()
          }
          try SavedReceipt.write(target, token: token, attachment: attachment, savedAt: now)
          return try Self.checked(target, name: candidate, links: .singleLinkOnly)
        } catch {
          unlinkat(folder, candidate, 0)
          throw error
        }
      }
      guard errno == EEXIST else { throw Self.systemError() }
      if let kept = try renew(
        candidate, in: folder, matching: original, attachment: attachment, token: token, now: now)
      {
        return kept
      }
    }
    throw POSIXError(.EEXIST)
  }

  /// Deletes the saved copies made before `cutoff` that nobody has changed since, and returns
  /// how many.
  ///
  /// Not `DirectorySweeper`, which knows a store's files by name and ages them by date: here
  /// every name is a sender's or a person's, and only the receipt says which is which.
  @discardableResult
  package func discardSaved(before cutoff: Date) throws -> Int {
    let folder: Int32
    do {
      folder = try openFolder()
    } catch Refusal.missing {
      return 0
    }
    defer { close(folder) }
    var count = 0
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
      let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
      guard descriptor >= 0 else { continue }
      defer { close(descriptor) }
      guard let receipt = SavedReceipt.read(descriptor), receipt.isUnchanged(descriptor),
        receipt.savedAt < cutoff
      else { continue }
      if unlinkat(folder, name, 0) == 0 { count += 1 }
    }
    return count
  }

  private static let nameAttempts = 100

  /// The copy already saved under `name`, when it is this attachment's, for this token, and
  /// as it was saved.
  private func renew(
    _ name: String, in folder: Int32, matching original: File, attachment: String, token: String,
    now: Date
  ) throws -> File? {
    let opened: (descriptor: Int32, file: File)
    do {
      opened = try open(name, in: folder)
    } catch is Refusal {
      // Something that is no plain file has the name, so the next name is tried.
      return nil
    }
    defer { close(opened.descriptor) }
    guard let receipt = SavedReceipt.read(opened.descriptor), receipt.token == token,
      receipt.attachment == attachment, receipt.isUnchanged(opened.descriptor),
      opened.file.byteCount == original.byteCount
    else { return nil }
    try SavedReceipt.write(
      opened.descriptor, token: token, attachment: attachment, savedAt: now)
    return opened.file
  }

  /// A name `file(named:)` accepts: the sender's, not hidden, with a number before its
  /// extension after the first try.
  private static func numbered(_ given: String, _ number: Int) -> String {
    let name = AttachmentFilename.sanitized(
      String(AttachmentFilename.sanitized(given).drop { $0 == "." }))
    guard number > 1 else { return name }
    let suffix = (name as NSString).pathExtension
    var stem = (name as NSString).deletingPathExtension
    while true {
      let candidate = "\(stem) \(number)" + (suffix.isEmpty ? "" : ".\(suffix)")
      // A name already at the limit gives up its end, not the number.
      if candidate == AttachmentFilename.sanitized(candidate) || stem.isEmpty { return candidate }
      stem.removeLast()
    }
  }
}

/// What the server writes on a copy it saved; see `OutgoingFiles`.
private struct SavedReceipt: Codable {

  let token: String
  let attachment: String
  let savedAt: Date
  /// The copy's modification time as it was saved, to the nanosecond.
  let modifiedAt: String

  private static let attribute = "app.bluebubbles.saved-attachment"
  private static let sizeLimit = 4_096

  static func read(_ descriptor: Int32) -> SavedReceipt? {
    var bytes = [UInt8](repeating: 0, count: sizeLimit)
    let count = fgetxattr(descriptor, attribute, &bytes, bytes.count, 0, 0)
    guard count > 0 else { return nil }
    // One that does not decode is not this server's, so the file is somebody's.
    return try? JSONDecoder().decode(SavedReceipt.self, from: Data(bytes.prefix(count)))
  }

  static func write(
    _ descriptor: Int32, token: String, attachment: String, savedAt: Date
  ) throws {
    guard let modifiedAt = modificationTime(descriptor) else { throw OutgoingFiles.systemError() }
    let receipt = SavedReceipt(
      token: token, attachment: attachment, savedAt: savedAt, modifiedAt: modifiedAt)
    // Flags as Safari and Messages set them: downloaded, and not yet approved by a person.
    let quarantine = String(format: "0081;%08x;BlueBubbles;", Int(savedAt.timeIntervalSince1970))
    try set("com.apple.quarantine", Data(quarantine.utf8), on: descriptor)
    try set(attribute, try JSONEncoder().encode(receipt), on: descriptor)
  }

  func isUnchanged(_ descriptor: Int32) -> Bool {
    Self.modificationTime(descriptor) == modifiedAt
  }

  private static func set(_ name: String, _ value: Data, on descriptor: Int32) throws {
    let result = value.withUnsafeBytes {
      fsetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0)
    }
    guard result == 0 else { throw OutgoingFiles.systemError() }
  }

  private static func modificationTime(_ descriptor: Int32) -> String? {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { return nil }
    return "\(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec)"
  }
}
