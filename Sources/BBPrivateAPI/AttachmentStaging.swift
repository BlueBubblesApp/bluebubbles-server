//  AttachmentStaging
//  Puts an outgoing attachment somewhere Messages.app is allowed to read it.

import BBCore
import BBPrivateAPIContract
import Foundation

/// Copies outgoing attachments into Messages' container before Messages is asked to send
/// them, by either backend.
///
/// **Messages is sandboxed and cannot read files outside its own container.** The helper runs
/// inside Messages, so it inherits that restriction, and so does ChatKit, which is what
/// actually opens the file. An AppleScript send is the same process reading the same path:
/// handed a file from the upload store, it writes the message row with error 34 and sends
/// nothing, and the route still answers 200. This was measured rather than assumed, and the way it fails is
/// the reason it is worth a file of its own:
///
///     source: ~/Documents/profile-pic.jpg
///     transfer created, GUID issued, localPath assigned
///     existsAtLocalPath = 0   totalBytes = 0   isFileURLFinalized = 0
///     message sent, no error, cache_has_attachments = 0, no attachment row
///
/// `mediaObjectWithFileURL:filename:transcoderUserInfo:` allocates the transfer and computes
/// where the bytes belong, and when the sandbox denies the read it copies nothing and reports
/// nothing. The send then names a transfer with no bytes behind it, and imagent, correctly,
/// attaches nothing. Every layer succeeds and the attachment silently disappears.
///
/// The server is the right place to fix it: it has Full Disk Access (it needs it for chat.db
/// and for the socket, which lives in the same container), and the helper does not. Copying
/// here turns the helper's read into a container-to-container one, which the sandbox permits.
///
/// Staged copies are swept by age rather than deleted after each send. The daemon may still
/// be reading the file when the send call returns, and a sweep costs nothing next to the
/// chance of pulling bytes out from under an in-flight transfer.
///
/// **A value with its own directory, handed to every interface that sends a file.** The
/// server builds `messages` once in the composition root; a test hands over a temporary
/// directory (`InterfaceFixtures.staging`). Rooted in a static, every `swift test` that sends
/// an attachment would leave real copies in another app's container until the sweep found
/// them. The parameter is required wherever it is taken, so a new interface or a new test
/// cannot fall back to Messages' directory by omission.
package enum AttachmentStagingError: BBError, Equatable {
  /// The file to send is not there: the upload it came from has gone.
  case missing
  /// It could not be copied where Messages can read it.
  case copyFailed(reason: String)

  package var code: String {
    switch self {
    case .missing: "privateapi.staging.missing"
    case .copyFailed: "privateapi.staging.copy_failed"
    }
  }
  package var domain: Subsystem { .privateAPI }
  package var title: String { "The attachment could not be prepared" }
  package var body: String {
    switch self {
    case .missing: "The file to send is no longer on this Mac."
    case .copyFailed(let reason):
      "The file could not be copied where Messages can read it. \(reason)"
    }
  }
}

package struct AttachmentStaging: Sendable {

  /// Long enough that no in-flight transfer is still reading, short enough that a crashed
  /// server does not leave a copy of someone's photos around indefinitely.
  static let maximumAge: TimeInterval = 60 * 60

  /// Where staged copies are written, one UUID-named directory each.
  package let root: String
  /// A file already under this directory is readable where it is and is passed through
  /// untouched: Messages' whole container for the server, the staging directory for a test.
  let readable: String
  /// When the last sweep ran. Shared by every copy of this value, so the gate is one per
  /// staging directory however many interfaces hold it.
  private let lastSweep = Locked<Date?>(nil)

  /// Messages' own container, which the server stages into. Built once: the sweep gate is
  /// part of the value.
  package static let messages = AttachmentStaging(
    root: SocketLocation.messagesContainer + "/tmp/BlueBubbles/Outgoing",
    readable: SocketLocation.messagesContainer)

  /// Stages into `directory`, and passes through a file already in it. A test's staging.
  package init(directory: URL) {
    self.init(root: directory.path, readable: directory.path)
  }

  private init(root: String, readable: String) {
    self.root = root
    self.readable = readable
  }

  /// Returns a path inside Messages' container holding the same bytes as `path`.
  ///
  /// A file already inside the container is returned untouched: re-copying it would be
  /// pure cost.
  ///
  /// Throws `AttachmentStagingError`, never a `PrivateAPIError`: a copy that failed is this
  /// server's disk, not Messages' decision. Call it BEFORE `withMessages`, which reports
  /// everything inside it as Messages refusing: inside it, "the disk is full" reaches a
  /// client as an iMessage Error.
  package func stage(_ path: String) throws -> String {
    let manager = FileManager.default
    guard manager.fileExists(atPath: path) else {
      throw AttachmentStagingError.missing
    }
    // Canonicalize symlinks and `..` on both sides before passing a path through untouched:
    // a raw prefix check is defeated by `<container>/../../...` or a symlink pointing out.
    let resolvedPath = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    let resolvedReadable =
      URL(fileURLWithPath: readable).resolvingSymlinksInPath().standardizedFileURL.path
    if resolvedPath.hasPrefix(resolvedReadable + "/") {
      return path.contains("..") ? resolvedPath : path
    }

    sweepIfDue()
    // The filename is preserved because it becomes the attachment's name in the
    // conversation; only the directory is made unique.
    let directory = root + "/" + UUID().uuidString
    let destination = directory + "/" + URL(fileURLWithPath: resolvedPath).lastPathComponent
    do {
      try manager.createDirectory(
        atPath: directory, withIntermediateDirectories: true
      )
      try manager.copyItem(atPath: resolvedPath, toPath: destination)
    } catch {
      throw AttachmentStagingError.copyFailed(reason: DiagnosticText.sentence(for: error))
    }
    return destination
  }

  /// Writes `data` straight into Messages' container as `filename`, for bytes that never
  /// were a file on this Mac: an app balloon's preview image arrives base64 in a request.
  ///
  /// Written where `stage(_:)` copies to, so the same sweep reclaims it. Refuses any name
  /// that is not a single filename component so client-influenced names cannot escape the
  /// staging directory under Full Disk Access.
  package func stage(data: Data, filename: String) throws -> String {
    guard
      !filename.isEmpty,
      filename != ".",
      filename != "..",
      !filename.contains("/"),
      !filename.contains("\\"),
      !filename.contains("\0")
    else {
      throw AttachmentStagingError.copyFailed(
        reason: "The filename must be a single file name without path separators.")
    }

    sweepIfDue()
    let directoryURL = URL(fileURLWithPath: root, isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let destinationURL = directoryURL.appendingPathComponent(filename, isDirectory: false)
    guard
      destinationURL.standardizedFileURL.path.hasPrefix(
        directoryURL.standardizedFileURL.path + "/")
    else {
      throw AttachmentStagingError.copyFailed(
        reason: "The filename escapes the staging directory.")
    }
    do {
      try FileManager.default.createDirectory(
        at: directoryURL, withIntermediateDirectories: true)
      try data.write(to: destinationURL, options: .withoutOverwriting)
    } catch {
      throw AttachmentStagingError.copyFailed(reason: DiagnosticText.sentence(for: error))
    }
    return destinationURL.path
  }

  /// Stages every attachment part, leaving text parts alone.
  package func stage(parts: [MessagePart]) throws -> [MessagePart] {
    try parts.map { part in
      guard let path = part.attachmentPath else { return part }
      return MessagePart(
        text: part.text, attachmentPath: try stage(path), mention: part.mention,
        formatting: part.formatting
      )
    }
  }

  /// How much staged output may sit in the container regardless of age.
  ///
  /// An age cutoff alone is the omission `docs/agents/performance.md` names as the one that
  /// gets missed: a burst of large sends inside one hour is bounded by nothing. Staging is
  /// the store most likely to hold a few very large files, because what lands here is
  /// whatever someone is sending -- a video, at whatever size their phone recorded it.
  static let sizeBudget = 512 * 1024 * 1024

  /// At most one sweep every five minutes, however many sends happen in between.
  ///
  /// This ran on EVERY send: a full directory enumeration, plus an attribute dictionary per
  /// entry, to answer a question that changes on the scale of the age cutoff. Both sibling
  /// stores already gate their sweeps; this one did not.
  ///
  /// A plain lock rather than `IntervalGate`, which is an actor: `stage` is synchronous and
  /// called from a synchronous send path, so there is nowhere to await from.
  private static let sweepInterval: TimeInterval = 300

  /// Runs a sweep if one has not run recently.
  func sweepIfDue(now: Date = Date()) {
    let isDue = lastSweep.withLock { lastSweep in
      if let last = lastSweep, now.timeIntervalSince(last) < Self.sweepInterval { return false }
      lastSweep = now
      return true
    }
    guard isDue else { return }
    sweep(now: now)
  }

  /// Removes staged copies older than `maximumAge`, then the oldest remaining until the
  /// directory is inside `sizeBudget`, through the one `DirectorySweeper`.
  ///
  /// Aged by CREATION, because each entry is a directory and a directory's modification date
  /// moves when its file is copied in. Oldest first out, which is the same order the age
  /// cutoff uses: a staged copy's value only decreases with time, since the transfer that
  /// needed it has either finished or failed.
  ///
  /// Only the UUID-named directories `stage` makes are touched (`owns(_:)`): the directory is
  /// inside Messages' own container, beside whatever Messages keeps there.
  ///
  /// Runs inline on the send path rather than in a task, because `stage` is synchronous and
  /// gated to one sweep per `sweepInterval`; nothing it starts outlives the call.
  package func sweep(now: Date = Date()) {
    DirectorySweeper(
      maximumAge: Self.maximumAge, sizeBudget: Self.sizeBudget, age: .created, owns: Self.owns
    ).sweep(URL(fileURLWithPath: root), now: now)
  }

  /// Whether a name under `root` is a directory `stage` made: a UUID and nothing else.
  static func owns(_ name: String) -> Bool {
    UUID(uuidString: name) != nil
  }
}
