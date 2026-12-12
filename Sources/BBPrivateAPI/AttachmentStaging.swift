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

package enum AttachmentStaging {

  /// Long enough that no in-flight transfer is still reading, short enough that a crashed
  /// server does not leave a copy of someone's photos around indefinitely.
  static let maximumAge: TimeInterval = 60 * 60

  static var root: String {
    SocketLocation.messagesContainer + "/tmp/BlueBubbles/Outgoing"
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
  package static func stage(_ path: String) throws -> String {
    let manager = FileManager.default
    guard manager.fileExists(atPath: path) else {
      throw AttachmentStagingError.missing
    }
    if path.hasPrefix(SocketLocation.messagesContainer + "/") { return path }

    sweepIfDue()
    // The filename is preserved because it becomes the attachment's name in the
    // conversation; only the directory is made unique.
    let directory = root + "/" + UUID().uuidString
    let destination = directory + "/" + URL(fileURLWithPath: path).lastPathComponent
    do {
      try manager.createDirectory(
        atPath: directory, withIntermediateDirectories: true
      )
      try manager.copyItem(atPath: path, toPath: destination)
    } catch {
      throw AttachmentStagingError.copyFailed(reason: DiagnosticText.sentence(for: error))
    }
    return destination
  }

  /// Writes `data` straight into Messages' container as `filename`, for bytes that never
  /// were a file on this Mac: an app balloon's preview image arrives base64 in a request.
  ///
  /// Written where `stage(_:)` copies to, so the same sweep reclaims it.
  package static func stage(data: Data, filename: String) throws -> String {
    sweepIfDue()
    let directory = root + "/" + UUID().uuidString
    let destination = directory + "/" + filename
    do {
      try FileManager.default.createDirectory(
        atPath: directory, withIntermediateDirectories: true)
      try data.write(to: URL(fileURLWithPath: destination), options: .withoutOverwriting)
    } catch {
      throw AttachmentStagingError.copyFailed(reason: DiagnosticText.sentence(for: error))
    }
    return destination
  }

  /// Stages every attachment part, leaving text parts alone.
  package static func stage(parts: [MessagePart]) throws -> [MessagePart] {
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
  /// An age cutoff alone is the omission `.claude/docs/performance.md` names as the one that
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
  private static let lastSweep = Locked<Date?>(nil)

  /// Runs a sweep if one has not run recently.
  static func sweepIfDue(now: Date = Date()) {
    let isDue = lastSweep.withLock { lastSweep in
      if let last = lastSweep, now.timeIntervalSince(last) < sweepInterval { return false }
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
  package static func sweep(now: Date = Date()) {
    DirectorySweeper(
      maximumAge: maximumAge, sizeBudget: sizeBudget, age: .created, owns: owns
    ).sweep(URL(fileURLWithPath: root), now: now)
  }

  /// Whether a name under `root` is a directory `stage` made: a UUID and nothing else.
  static func owns(_ name: String) -> Bool {
    UUID(uuidString: name) != nil
  }
}
