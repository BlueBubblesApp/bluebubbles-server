//  AttachmentInterface
//  Attachment metadata, bytes, and the derived forms clients ask for.

import BBCore
import BBIMessage
import BBIMessageModel
import BBMedia
import BBMediaFacts
import BBPrivateAPIContract
import BBSerialization
import Foundation
import Logging

/// A fetch from iCloud that did not finish inside its wait. The reference's sentence, in
/// the slot its unhandled `Error` puts it: a 500 `Server Error`.
package struct AttachmentDownloadIncomplete: BBError, Equatable {
  package let transferState: Int
  package var code: String { "attachment.download_incomplete" }
  package var domain: Subsystem { .attachments }
  package var title: String { "The attachment did not finish downloading" }
  package var body: String { "Failed to download attachment! Transfer State: \(transferState)" }
}

package struct AttachmentInterface: MessagesBackedInterface {

  private let attachmentReads: AttachmentReads
  private let countReads: CountReads
  /// The roles this interface calls, and no more.
  package typealias Helper = any AttachmentAccess

  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  private let waits: UnpurgeWaits
  /// The converter the download serves through. The server's one instance, handed in by the
  /// composition root, because it owns the conversion cache's sweep and the server's stop
  /// waits for that sweep: an instance of its own would convert into a cache nothing stops.
  private let conversion: AttachmentConversion

  /// How long a fetch from iCloud is waited for, and how often chat.db is asked about it.
  /// A value so a test can run the wait in milliseconds rather than minutes.
  package struct UnpurgeWaits: Sendable {
    /// `forceDownload`: the reference's `maxWaitMs`, ten minutes.
    package var forceDownload: Duration
    /// The ordinary download route, which started a fetch nobody asked to sit on.
    package var downloadRoute: Duration
    /// The reference's `initialWaitMs`, and its interval after.
    package var interval: Duration

    package static let standard = UnpurgeWaits(
      forceDownload: .seconds(600), downloadRoute: .seconds(20), interval: .seconds(5))

    package init(forceDownload: Duration, downloadRoute: Duration, interval: Duration) {
      self.forceDownload = forceDownload
      self.downloadRoute = downloadRoute
      self.interval = interval
    }
  }

  package init(
    chatDatabase: ChatDatabase,
    privateAPI: Helper? = nil,
    logger: Logger = Logger(label: "bluebubbles.interface.attachment"),
    unpurgeWaits: UnpurgeWaits = .standard,
    conversion: AttachmentConversion = AttachmentConversion(),
    metadataReader: AttachmentMetadataReader = AttachmentMetadataReader()
  ) {
    self.attachmentReads = chatDatabase.attachmentReads
    self.countReads = chatDatabase.countReads
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.waits = unpurgeWaits
    self.conversion = conversion
    self.metadataReader = metadataReader
  }

  package func count() async throws -> Int {
    try await countReads.attachmentCount()
  }

  /// Attachment totals by media category, across the whole database.
  package func mediaCounts() async throws -> [String: Int] {
    try await countReads.mediaCounts()
  }

  /// The same totals, one entry per chat that has any media at all.
  ///
  /// An ARRAY, and every chat that has any media, not one object for a requested chat. The
  /// route takes no `chatGuid`, which is what the reference does and what a client calling it
  /// as documented expects.
  package func mediaCountsByChat() async throws -> [(
    guid: String, displayName: String?, counts: [String: Int]
  )] {
    try await countReads.mediaCountsByChat()
  }

  /// The ROW, not its wire form. Serialization happens at the edge; see `serialize`.
  ///
  /// Two callers of this wanted exactly two fields and were paying for a full serialization
  /// to read them back out by string key: `metadata?["mimeType"]?.stringValue`. That is
  /// both wasteful and unchecked: a rename inside the serializer would have turned those
  /// into silent nils, and the download would have started guessing content types.
  package func find(guid: String) async throws -> AttachmentRow? {
    try await attachmentReads.attachment(guid: guid)
  }

  /// Attachment dimensions and durations, cached across requests. See
  /// `AttachmentMetadataReader`.
  let metadataReader: AttachmentMetadataReader

  /// Blurhashes, cached across requests. Same shape and the same reasoning as
  /// `metadataReader`; see `BlurhashCache`.
  let blurhashCache = BlurhashCache()

  /// Wire form, for the HTTP layer.
  ///
  /// Reads the file, because `GET /attachment/:guid` serializes under the reference's
  /// DEFAULT attachment config (whose `loadMetadata` is true) and its recorded response
  /// carries `height`, `width` and `metadata`. Unlike the message routes there is no `with`
  /// to gate it: one attachment, one probe.
  package func serialize(_ row: AttachmentRow) async -> JSONValue {
    AttachmentSerializer.serialize(
      row, metadata: await metadataReader.metadata(for: row),
      hasLivePhoto: await metadataReader.hasLivePhoto(for: row),
      delivery: await metadataReader.delivery(for: row))
  }

  /// What the download will hand back for this row, from the reader the serializer asks, so
  /// the bytes a client receives are the ones its metadata described. See `AttachmentDelivery`.
  package func delivery(for row: AttachmentRow) async -> AttachmentDelivery? {
    await metadataReader.delivery(for: row)
  }

  /// What the header says about an image, for a resize of one that needed no conversion.
  package func imageTraits(for row: AttachmentRow) async -> ImageTraits? {
    await metadataReader.imageTraits(for: row)
  }

  /// Resolves an attachment's bytes on disk.
  ///
  /// `filename` in chat.db is stored with a literal `~` for the home directory, which no
  /// file API expands; reading it unexpanded is the classic "attachment not found" for an
  /// attachment that is plainly there.
  ///
  /// A purged attachment (offloaded to iCloud) has a row and a path but no bytes. That is
  /// recoverable through the Private API, and reported distinctly when it is not, because
  /// "not downloaded yet" and "gone" call for different things from a client.
  package func resolvePath(guid: String) async throws -> String {
    guard let row = try await attachmentReads.attachment(guid: guid) else {
      throw InterfaceError.notFound(ReferenceMessages.attachmentNotFound)
    }
    guard let stored = row.filename else {
      throw InterfaceError.notFound(ReferenceMessages.attachmentNotOnDisk)
    }
    let path = (stored as NSString).expandingTildeInPath

    if FileManager.default.fileExists(atPath: path) { return path }

    // Present in the database, absent on disk: purged to iCloud.
    guard door.isAttached else {
      throw InterfaceError.notFound(
        "attachment \(guid) has been offloaded to iCloud; downloading it needs the "
          + "Private API"
      )
    }
    // A short wait, unlike `forceDownload`: this is the ordinary download route, which a
    // client did not ask to sit on a fetch from iCloud. A fetch that is not done by then
    // carries on, and the next request finds the file.
    guard let fetched = try await unpurge(guid: guid, within: waits.downloadRoute) else {
      throw InterfaceError.notFound(
        "attachment \(guid) is being downloaded from iCloud; ask again shortly")
    }
    return fetched
  }

  /// What a download may ask for: the stored file, a quality, a size. The conversion's own
  /// options, named here so a caller of `download(guid:options:)` names this layer's type.
  package typealias DownloadOptions = AttachmentConversion.Options

  /// The file `GET /attachment/:guid/download` serves: where it is, the name a client saves
  /// it under, and its type.
  package struct ServedFile: Sendable, Equatable {
    package let path: String
    /// Nil when chat.db records no name for the attachment and nothing was converted.
    package let filename: String?
    package let contentType: String

    package init(path: String, filename: String?, contentType: String) {
      self.path = path
      self.filename = filename
      self.contentType = contentType
    }
  }

  /// The attachment's bytes as a client can open them: converted, unless `original`, to the
  /// form its serialized `mimeType` and `transferName` described.
  ///
  /// iMessage stores what the sender's device produced (an iPhone photo is HEIC, a voice note
  /// CAF) and most clients can open neither, so the download converts and every shipped
  /// client relies on it. The decision is the one the serializer already reported for this
  /// row (`delivery(for:)` and `imageTraits(for:)`, from the same reader), so the bytes a
  /// client receives are the ones its metadata described; see `AttachmentDelivery`.
  ///
  /// `options` is read after the row is found and its file resolved, which is the order
  /// the route refuses in: an unknown GUID is a 404 whatever the query says.
  ///
  /// - Throws: `InterfaceError.notFound` for an unknown GUID, or a file `resolvePath(guid:)`
  ///   cannot produce; whatever `options` throws.
  package func download(
    guid: String, options: () throws -> DownloadOptions
  ) async throws -> ServedFile {
    guard let row = try await attachmentReads.attachment(guid: guid) else {
      throw InterfaceError.notFound(ReferenceMessages.attachmentNotFound)
    }
    let path = try await resolvePath(guid: guid)
    let options = try options()
    let served = await conversion.resolve(
      path: path,
      mimeType: AttachmentMetadataReader.effectiveMimeType(for: row),
      delivery: await delivery(for: row),
      traits: await imageTraits(for: row),
      options: options
    )
    return ServedFile(
      path: served.path,
      // The name the serializer reported for these bytes, never a hashed cache name: the
      // client shows it to the user and saves under it. The stored name when the stored
      // file is served, and the converted spelling (`IMG_0001.heic.jpeg`) when it is not,
      // which is the name the reference gives a converted download too.
      filename: served.format.map { $0.transferName(for: row.transferName, guid: guid) }
        ?? row.transferName,
      contentType: served.mimeType
    )
  }

  /// `download(guid:options:)` with its options already in hand.
  package func download(
    guid: String, options: DownloadOptions
  ) async throws -> ServedFile {
    try await download(guid: guid) { options }
  }

  /// The video half of an attachment's Live Photo, for `GET /attachment/:guid/live`.
  ///
  /// Found by `LivePhotoSidecar`, the same derivation the serializer's `hasLivePhoto` uses,
  /// as the reference's route and serializer share one. Two derivations disagree: a
  /// converted `.heic.jpeg` still is reported `hasLivePhoto: true` and then answered 404, and
  /// a PDF with a `.mov` beside it is served a video it was never reported to have.
  ///
  /// The still is resolved first, as the reference checks it before looking for the video,
  /// so a missing attachment or a missing still is refused with its own sentence rather than
  /// as a missing Live Photo.
  package func livePhotoPath(guid: String) async throws -> String {
    _ = try await resolvePath(guid: guid)
    guard let row = try await attachmentReads.attachment(guid: guid),
      let motion = LivePhotoSidecar.path(for: row)
    else {
      throw InterfaceError.notFound(ReferenceMessages.livePhotoNotFound)
    }
    return motion
  }

  /// Pulls an attachment back from iCloud whether or not a copy is on disk.
  ///
  /// What `resolvePath` falls back to, asked for outright: a client that knows the local
  /// copy is stale or truncated has no other way to make Messages fetch it again. Waits as
  /// the reference's `AttachmentInterface.forceDownload` does: up to ten minutes for the
  /// transfer to finish, then the file.
  package func forceDownload(guid: String) async throws -> String {
    try requireHelper(for: "downloading a purged attachment")
    if let fetched = try await unpurge(guid: guid, within: waits.forceDownload) {
      return fetched
    }
    let state = try await attachmentReads.attachment(guid: guid)?.transferState ?? 0
    throw AttachmentDownloadIncomplete(transferState: state)
  }

  /// Asks Messages to fetch a purged attachment, and waits for the bytes.
  ///
  /// The helper answers as soon as Messages ACCEPTS the transfer, with whatever `localPath`
  /// the transfer has at that moment: the finished file for one already here, and often the
  /// empty string for one just started. That empty string was returned as the path, passed
  /// every check (it is a string) and was served as a file. So the answer is only trusted when
  /// it names a file that exists, and otherwise chat.db is watched, as the reference does,
  /// until the row says the transfer finished (`transfer_state` 5) and its file is there.
  ///
  /// Nil when `limit` passes first.
  private func unpurge(guid: String, within limit: Duration) async throws -> String? {
    try requireHelper(for: "downloading a purged attachment")
    let reported = try await withMessages(for: "downloading a purged attachment") { api in
      try await api.downloadPurgedAttachment(guid: guid)
    }
    if !reported.isEmpty, FileManager.default.fileExists(atPath: reported) { return reported }
    return try await poll(.every(waits.interval), within: limit) { [attachmentReads] _ in
      guard let row = try await attachmentReads.attachment(guid: guid),
        row.transferState == Self.transferFinished, let stored = row.filename
      else { return nil }
      let path = (stored as NSString).expandingTildeInPath
      return FileManager.default.fileExists(atPath: path) ? path : nil
    }
  }

  /// `transfer_state` for a transfer whose bytes are on disk.
  static let transferFinished = 5

  /// A blurhash for an image attachment.
  ///
  /// Clients render this as a placeholder while the real image loads, so it must be cheap
  /// and it must not fail loudly: a missing placeholder is a cosmetic problem, whereas an
  /// error here would break the message list around it.
  /// - Parameters:
  ///   - components: how many basis functions the hash carries. `(3, 3)` matches the
  ///     reference's default; the count is part of the hash string, so a different default
  ///     is a different answer to the same request.
  ///   - maximumEdge: the caller's `width`/`height`, as an upper bound on the box the image
  ///     is scaled into before hashing. The route accepted both and passed neither, so a
  ///     client asking for a hash of a particular size got one of ours. Clamped to something
  ///     sane at the bottom: a blurhash of a 1×1 thumbnail is a single color, and a client
  ///     passing `width=0` means "no opinion", not "one pixel".
  package func blurhash(
    guid: String,
    components: (x: Int, y: Int) = (3, 3),
    maximumEdge: Int? = nil
  ) async throws -> String {
    let path = try await resolvePath(guid: guid)
    // A 404 with the reference's sentence. A 400 is read by a client branching on the
    // status as its own request being malformed.
    guard FileTypes.isImage(path) else {
      throw InterfaceError.notFound(ReferenceMessages.attachmentNotAnImage)
    }
    let edge = maximumEdge.map { max(16, min($0, 512)) } ?? 64
    // The transform is fast now (a 512-pixel box at 9x9 components went from 438ms to 15ms),
    // so what a repeat request costs is the DECODE: a 12-megapixel HEIC read off disk and
    // scaled, which is tens of milliseconds here and several times that on the hardware this
    // server is often deployed to. A gallery re-opening re-hashed every thumbnail it showed.
    //
    // Safe to cache by GUID because an attachment's bytes do not change once it has
    // transferred -- the same reason `AttachmentMetadataReader` caches what it reads.
    let key = BlurhashCache.Key(
      guid: guid, componentsX: components.x, componentsY: components.y,
      maximumEdge: edge)
    if let cached = await blurhashCache.hash(for: key) { return cached }
    do {
      let hash = try await AttachmentConversion.runGated {
        try Blurhash.encode(
          imageAt: path, componentsX: components.x, componentsY: components.y,
          downsampleTo: edge
        )
      }
      await blurhashCache.remember(hash, for: key)
      return hash
    } catch {
      throw InterfaceError.invalidRequest(
        "attachment \(guid) could not be hashed: \(DiagnosticText.sentence(for: error))")
    }
  }
}

// MARK: - A picture for a reader that is not a client

extension AttachmentInterface {

  /// An image attachment as `localImage(guid:maximumEdge:byteLimit:)` found it.
  package struct LocalImage: Sendable {
    /// The picture, encoded: JPEG, or PNG for an image with transparency.
    package struct Picture: Sendable, Equatable {
      package let data: Data
      package let mimeType: String
      package let width: Int
      package let height: Int

      package init(data: Data, mimeType: String, width: Int, height: Int) {
        self.data = data
        self.mimeType = mimeType
        self.width = width
        self.height = height
      }
    }

    package enum Outcome: Sendable, Equatable {
      case image(Picture)
      /// The attachment is a video, a sound or a document; `mimeType(of:)` says which.
      case notAnImage
      /// The row names a file that is not on this Mac: offloaded to iCloud, or never
      /// downloaded. Nothing was fetched.
      case notOnThisMac
      /// The file is here and ImageIO could not decode it.
      case undecodable
      /// No encoding of it fits the byte limit.
      case tooLarge
    }

    /// The attachment's row: its type, name and size, for the caller to describe it.
    package let row: AttachmentRow
    package let outcome: Outcome
  }

  /// An attachment's MIME type: the row's, or its file's extension's, or the generic binary
  /// type. The one the download and the serializer use, so a kind reported beside a message
  /// is the kind `localImage(guid:maximumEdge:byteLimit:)` judges.
  package static func mimeType(of row: AttachmentRow) -> String {
    AttachmentMetadataReader.effectiveMimeType(for: row)
  }

  /// The rows of the chats whose messages carry this attachment.
  package func chatRowIDs(carrying guid: String) async throws -> Set<Int64> {
    try await attachmentReads.chatRowIDs(carryingAttachment: guid)
  }

  /// The stored file of an attachment that a message in a chat carries, as it was sent, for
  /// the same reader. The GUID is matched exactly, as for `localImage`.
  ///
  /// Unlike a look at a picture, this is one file somebody asked to have, so a purged one is
  /// fetched back: see `resolvePath(guid:)` for the short wait and what it says after it.
  ///
  /// - Returns: nil for an attachment no chat shows.
  /// - Throws: as `resolvePath(guid:)` does.
  package func original(guid: String) async throws -> (row: AttachmentRow, path: String)? {
    guard let row = try await attachmentReads.attachmentInAChat(guid: guid) else { return nil }
    return (row, try await resolvePath(guid: row.guid))
  }

  /// An image attachment that a message in a chat carries, as a `LocalImage.Picture` no
  /// longer than `maximumEdge` pixels on its long edge and no larger than `byteLimit` bytes,
  /// read only when its file is already on this Mac.
  ///
  /// For a reader handed the attachment's GUID by a message read, and nothing else: the
  /// GUID is matched exactly (`AttachmentReads.attachmentInAChat(guid:)`), and the only file
  /// read is the one the row names. **It never fetches.** `resolvePath(guid:)` asks Messages
  /// to download a purged attachment, which is the right thing for a client that will show
  /// it and the wrong thing for a reader that asked a question: a photo offloaded to iCloud
  /// is `notOnThisMac`. The decode is `AttachmentConversion.boundedImage(at:within:)`, through
  /// the conversion gate and off the cooperative pool, and nothing is written to disk.
  ///
  /// - Throws: `InterfaceError.notFound` when no message in any chat carries an attachment
  ///   with that GUID.
  package func localImage(
    guid: String, maximumEdge: Int, byteLimit: Int
  ) async throws -> LocalImage {
    guard let row = try await attachmentReads.attachmentInAChat(guid: guid) else {
      throw InterfaceError.notFound(ReferenceMessages.attachmentNotFound)
    }
    guard Self.mimeType(of: row).lowercased().hasPrefix("image/") else {
      return LocalImage(row: row, outcome: .notAnImage)
    }
    guard let path = row.resolvedPath, FileManager.default.fileExists(atPath: path) else {
      return LocalImage(row: row, outcome: .notOnThisMac)
    }
    let bounds = ImageRendition.Bounds(maximumEdge: maximumEdge, byteLimit: byteLimit)
    let outcome: LocalImage.Outcome =
      switch await conversion.boundedImage(at: path, within: bounds) {
      case .image(let rendition):
        .image(
          LocalImage.Picture(
            data: rendition.data, mimeType: rendition.mimeType, width: rendition.width,
            height: rendition.height))
      case .undecodable: .undecodable
      case .tooLarge: .tooLarge
      }
    return LocalImage(row: row, outcome: outcome)
  }
}

// MARK: - Media totals

extension AttachmentInterface {

  /// The three categories the wire names, in the reference's spelling.
  ///
  /// `audio`, `other` and a computed `total` were being returned as well. They are not in
  /// the reference's response and an added key fails the parity diff exactly as a missing
  /// one does: `getMediaTotals` builds its result from three `if` branches and has no
  /// fourth, so `other` is unreachable there even though its own default `only` list names
  /// it. That quirk is reproduced rather than tidied.
  private static let mediaCategories: [(singular: String, wire: String)] = [
    ("image", "images"), ("video", "videos"), ("location", "locations"),
  ]

  /// Every requested bucket is present, including the zeroes.
  ///
  /// A client rendering three rows should not have to distinguish "no videos" from "the
  /// server forgot to mention videos", and an omitted key reads as the latter.
  package static func serializeMediaTotals(_ counts: [String: Int], only: Set<String>?) -> JSONValue
  {
    var object: [String: JSONValue] = [:]
    for category in mediaCategories where only?.contains(category.singular) ?? true {
      object[category.wire] = .int(counts[category.singular] ?? 0)
    }
    return .object(object)
  }

  /// `server/statistics/media/chat`'s `data`: one entry per chat with any media, each with
  /// its own totals under the same `only` filter.
  package static func serializeMediaTotals(
    byChat rows: [(guid: String, displayName: String?, counts: [String: Int])],
    only: Set<String>?
  ) -> JSONValue {
    .array(
      rows.map { row in
        .object([
          "chatGuid": .string(row.guid),
          "groupName": row.displayName.map(JSONValue.string) ?? .null,
          "totals": serializeMediaTotals(row.counts, only: only),
        ])
      })
  }
}
