//  AttachmentConversion
//  Serving an attachment in a format the client can actually open.
//
//  iMessage stores what the sending device produced: an iPhone photo is HEIC and a voice note
//  is CAF. Most clients can display neither. The Node server converts both on download unless
//  the caller asks for `original=true`, so every shipped client depends on this happening:
//  an Android client asking for a photo would otherwise get a HEIC it cannot render.
//
//  WHICH format an image becomes is decided by what is in the file, not by what the row calls
//  it. `image/heic` is a photo and also a sticker, and `image/heic-sequence` is an animated
//  sticker. JPEG has no alpha, so a sticker written to it sits on a black square; ImageIO
//  decodes frame 0 of a sequence without complaint, so a sequence written to a still is its
//  first frame with no error anywhere. A source with alpha becomes PNG, a source with frames
//  an animated GIF, and a photo a JPEG. The decision is `AttachmentDelivery`, made from the
//  `ImageTraits` the metadata reader takes off the header; the serializer reports the same
//  decision as `mimeType` and `transferName`, so a client is told what it will be handed.
//  This file only performs it.
//
//  Conversions are CACHED on disk rather than redone per request. A client fetching a
//  conversation's images requests each one at least once and often several times at different
//  sizes, and re-encoding a 12-megapixel photo per request is exactly the cost the memory
//  budget is trying to keep off an old Mac mini.
//
//  See `docs/agents/imessage.md` and `docs/agents/performance.md`.

import BBCore
import BBMediaFacts
import Foundation
import Logging
import UniformTypeIdentifiers

package struct AttachmentConversion: Sendable {

  /// What the caller asked for, parsed from the query string.
  package struct Options: Sendable, Equatable {

    /// The three values `?quality=` accepts.
    ///
    /// A NAMED SET, not a number, because that is the v1 wire: the reference's attachment
    /// validator requires `quality: "string|in:good,better,best"` and rejects anything else
    /// with a 400 before the route runs. Parsing it as a `Double` instead, which is what this
    /// took before, was wrong twice over. A client sending the only spelling the reference
    /// accepts had its request silently ignored, because `Double("good")` is nil; and
    /// `?quality=inf` parsed, reached `Int(quality * 100)`, and trapped the process, so any
    /// authenticated client could stop the server with one URL.
    ///
    /// In the reference these select Electron's resampling quality for the resize rather
    /// than a compression ratio. We are not Electron, so they map to the JPEG compression
    /// quality that produces a comparable result; what a client can observe is which
    /// spellings are accepted, and that is preserved exactly.
    package enum Quality: String, Sendable, Equatable, CaseIterable {
      case good
      case better
      case best

      /// What `kCGImageDestinationLossyCompressionQuality` is given.
      var compressionQuality: Double {
        switch self {
        case .good: 0.7
        case .better: 0.85
        case .best: 1.0
        }
      }

      /// The reference's own wording, so a client that surfaces the error to a user sees
      /// the string it has always seen.
      package static var rejectionMessage: String {
        "Invalid quality specified! Must be one of: "
          + Quality.allCases.map(\.rawValue).joined(separator: ", ")
      }
    }

    /// `original=true`: hand back exactly what iMessage stored, converting nothing.
    package var original: Bool
    package var quality: Quality?
    package var width: Int?
    package var height: Int?

    package init(
      original: Bool = false,
      quality: Quality? = nil,
      width: Int? = nil,
      height: Int? = nil
    ) {
      self.original = original
      self.quality = quality
      self.width = width
      self.height = height
    }

    /// Whether anything about this request differs from just serving the file.
    ///
    /// `quality` alone counts, and therefore decodes the image at FULL resolution for a
    /// re-encode that produces a similarly sized file. That looks like waste and is the
    /// contract: the reference builds `opts` from whichever of quality, width and height
    /// were given and calls `image.resize(opts)`, so quality with no dimension resizes to
    /// the original size and re-encodes. Capping the edge here -- 2048 was proposed -- would
    /// hand a client asking for `?quality=good` a smaller image than every Node server
    /// returns for the same request.
    ///
    /// So it stays, and the cost is bounded elsewhere: `ConversionGate` limits how many of
    /// these run at once, and the result is cached on disk per requested variant.
    var wantsResize: Bool { quality != nil || width != nil || height != nil }
  }

  /// The file to serve and the type to report for it.
  package struct Resolved: Sendable, Equatable {
    package let path: String
    package let mimeType: String
    /// The conversion that produced `path`, or nil when the stored file is served. The
    /// download names the file from it through `AttachmentDelivery.Format.transferName`,
    /// the same spelling the serializer reported.
    package let format: AttachmentDelivery.Format?

    package init(path: String, mimeType: String, format: AttachmentDelivery.Format? = nil) {
      self.path = path
      self.mimeType = mimeType
      self.format = format
    }
  }

  private let cacheDirectory: URL
  /// At most one sweep an hour, however many conversions happen in between.
  ///
  /// An actor, so this stays a `let` on a `Sendable` struct that is built once and shared.
  /// The gate is what keeps the budget from costing a directory scan per download.
  private let sweepGate: IntervalGate
  /// The sweep in flight, if any, so the server's stop can wait for it (`stopSweeping()`).
  private let sweeps = BackgroundSweep()
  /// How many conversions may decode at once. Shared by every instance by default; injectable
  /// so a test can bound it to something it can observe. See `ConversionGate`.
  private let gate: ConversionGate
  private let logger: Logger

  package init(
    cacheDirectory: URL? = nil,
    sweepInterval: Duration = .seconds(3600),
    logger: Logger = Logger(label: "bluebubbles.attachments.cache")
  ) {
    self.init(
      cacheDirectory: cacheDirectory, sweepInterval: sweepInterval, gate: .shared, logger: logger)
  }

  init(
    cacheDirectory: URL? = nil,
    sweepInterval: Duration = .seconds(3600),
    gate: ConversionGate,
    logger: Logger = Logger(label: "bluebubbles.attachments.cache")
  ) {
    self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory()
    self.sweepGate = IntervalGate(interval: sweepInterval)
    self.gate = gate
    self.logger = logger
  }

  package static func defaultCacheDirectory() -> URL { ApplicationSupport.convertedAttachments }

  /// Picks the file to serve for a caller that has a path and no row.
  ///
  /// The decision is made here from `mimeType` and a header read, through the same
  /// `AttachmentDelivery.plan` the serializer uses. The download route has a row and a reader
  /// that has already decided and cached, and goes through the other overload so what it
  /// serves is what it said. The header is opened only when the answer turns on it.
  package func resolve(
    path: String,
    mimeType: String,
    options: Options
  ) async -> Resolved {
    let kind = AttachmentMetadata.Kind(mimeType: mimeType)
    let needsTraits =
      kind == .image
      && (!AttachmentDelivery.widelySupportedImageTypes.contains(mimeType) || options.wantsResize)
      && FileManager.default.fileExists(atPath: path)
    let traits =
      needsTraits ? MediaProbe.imageTraits(at: URL(fileURLWithPath: path)) : nil
    return await resolve(
      path: path, mimeType: mimeType,
      delivery: AttachmentDelivery.plan(kind: kind, mimeType: mimeType, traits: traits),
      traits: traits, options: options)
  }

  /// Picks the file to serve.
  ///
  /// Never throws for a conversion failure. A photo that will not transcode should still be
  /// delivered as-is: the client may well cope, and refusing to serve it at all turns a
  /// cosmetic problem into a missing attachment.
  ///
  /// - Parameters:
  ///   - delivery: what the serializer told the client it would get, from
  ///     `AttachmentMetadataReader.delivery(for:)`; nil for the stored file.
  ///   - traits: what the header says, for a size request on an image that needed no
  ///     conversion, so the resize keeps the format the client was told.
  package func resolve(
    path: String,
    mimeType: String,
    delivery: AttachmentDelivery?,
    traits: ImageTraits?,
    options: Options
  ) async -> Resolved {
    let original = Resolved(path: path, mimeType: mimeType)
    guard !options.original else { return original }
    guard FileManager.default.fileExists(atPath: path) else { return original }

    switch delivery?.format {
    case .m4a:
      return await convertAudio(path: path, mimeType: mimeType) ?? original
    case .jpeg, .png, .gif:
      return await convertImage(
        path: path, mimeType: mimeType, format: delivery!.format, options: options) ?? original
    case nil:
      // Nothing to convert. A size request still re-encodes an image, in the format the
      // client was told about, so a smaller JPEG is a JPEG.
      guard options.wantsResize, AttachmentMetadata.Kind(mimeType: mimeType) == .image else {
        return original
      }
      // GIFs are excluded, matching Node: converting one to JPEG keeps a single frame
      // and silently turns an animation into a still.
      guard mimeType != "image/gif" else { return original }
      return await convertImage(
        path: path, mimeType: mimeType,
        format: AttachmentDelivery.resizeFormat(mimeType: mimeType, traits: traits),
        options: options) ?? original
    }
  }

  // MARK: - Images

  /// The longest edge of an animated conversion when the caller names none.
  ///
  /// A still is served at its own size because that is what the reference does and what a
  /// client asking for a photo expects. An animation has no such precedent, since the
  /// reference serves a single frame of one, and GIF cost scales with pixels times frames: a
  /// 534×600, 45-frame sticker measures 3.6 MB at its own size, 1.3 MB at 320 and 0.6 MB at
  /// 200, from a 199 KB source. The clients draw a sticker inside 100 points, so 512 is above
  /// anything a display shows it at and still a fifth of the unbounded cost. A caller that
  /// names a larger `width` or `height` gets what it asked for. The sticker library's image
  /// route applies the same ceiling to an animated sticker, in `StickerInterface`.
  package static let animatedEdgeCeiling = 512

  /// Hard upper bound on a client-requested `width` or `height` so a huge query value
  /// cannot allocate gigabytes of decoded bitmap memory.
  package static let maximumRequestedDimension = 4_096

  /// Age after which an orphaned `.partial-*` staging file from a crashed conversion is
  /// eligible for removal during cache sweeps.
  static let partialLifetime: TimeInterval = 3_600

  /// Computes the clamped longest-edge resize ceiling from client-supplied dimensions.
  static func requestedDimension(for options: Options) -> Int? {
    [options.width, options.height]
      .compactMap { $0 }
      .filter { $0 > 0 }
      .max()
      .map { min($0, Self.maximumRequestedDimension) }
  }

  private func convertImage(
    path: String,
    mimeType: String,
    format: AttachmentDelivery.Format,
    options: Options
  ) async -> Resolved? {
    // The longest edge, because that is what `ImageConverter` takes and what preserves
    // aspect ratio. Node accepts width and height separately and applies them to a
    // bounding box, so taking the larger matches its result for the common case of one
    // being supplied.
    let requestedDimension = Self.requestedDimension(for: options)
    let maximumDimension =
      format == .gif ? (requestedDimension ?? Self.animatedEdgeCeiling) : requestedDimension
    let quality = options.quality?.compressionQuality ?? 0.85

    // The variant is keyed by the NAME, not the number it maps to: the name is what the
    // client asked for, and it stays stable if a mapping is ever retuned. A retune would
    // otherwise silently serve everyone the old file out of cache. The extension is the
    // format's, which is what keeps a sticker's PNG and a photo's JPEG from ever answering
    // for each other.
    let destination = cachePath(
      for: path,
      variant: "q\(options.quality?.rawValue ?? "default")-d\(maximumDimension ?? 0)",
      extension: format.fileExtension
    )
    if let cached = existingCache(destination, sourcePath: path) {
      return Resolved(path: cached, mimeType: format.mimeType, format: format)
    }

    do {
      try FileManager.default.createDirectory(
        at: cacheDirectory, withIntermediateDirectories: true
      )
      // Gated, because this is the most expensive thing the server does and it had no
      // bound at all. The cache lookup above is deliberately OUTSIDE the gate: a hit is a
      // stat and should never queue behind someone else's decode.
      try await gate.run {
        try await writingAtomically(to: destination) { temporary in
          // OFF the cooperative pool. Both converters are synchronous, CPU-bound, and have
          // no suspension point in them: decoding a 12-megapixel HEIC, scaling it and
          // re-encoding, or doing that forty-five times for a sticker. Run inline it
          // occupies a cooperative thread for the whole of that -- 48ms here with hardware
          // decode, an estimated half to one second on a pre-Kaby-Lake Intel with none --
          // and the runtime's pool is sized to the core count, so on a dual-core Mac two of
          // these are the entire pool.
          //
          // The gate above is what bounds how many run at once; this only decides WHERE.
          try await Self.offTheCooperativePool {
            switch format {
            case .gif:
              try ImageConverter.convertAnimated(
                source: path,
                destination: temporary,
                maximumDimension: maximumDimension
              )
            case .jpeg, .png:
              try ImageConverter.convert(
                source: path,
                destination: temporary,
                to: format == .png ? .png : .jpeg,
                quality: quality,
                maximumDimension: maximumDimension
              )
            case .m4a:
              // Not an image format; `resolve` routes audio to `convertAudio`.
              throw MediaConversionError.unsupportedFormat(format.mimeType)
            }
          }
        }
      }
      await sweepIfDue()
      return Resolved(path: destination, mimeType: format.mimeType, format: format)
    } catch {
      logConversionFailure(kind: "image", mimeType: mimeType, error: error)
      return nil
    }
  }

  /// The image at `path` as an `ImageRendition` within `bounds`, made in memory and never
  /// cached: through the same gate and off the cooperative pool, as every decode here is.
  package func boundedImage(
    at path: String, within bounds: ImageRendition.Bounds
  ) async -> ImageRendition.Outcome {
    do {
      return try await gate.run {
        try await Self.offTheCooperativePool {
          ImageRendition.make(fromFileAt: path, within: bounds)
        }
      }
    } catch {
      // The body does not throw; the queue hop's signature does.
      return .undecodable
    }
  }

  /// Where synchronous, CPU-bound conversion work runs.
  ///
  /// Concurrent on purpose: `ConversionGate` already bounds the depth, so this queue only
  /// needs to not be the cooperative pool. `.utility` because a conversion is work somebody
  /// is waiting for but not watching, and it must not outrank the request that asked for it.
  private static let conversionQueue = DispatchQueue(
    label: "bluebubbles.attachments.conversion", qos: .utility, attributes: .concurrent)

  /// The queue label conversion work actually runs on.
  ///
  /// For the test that asserts it is not the cooperative pool. Asked of the dispatch queue
  /// itself rather than inferred, and exercised through the same helper the converters use,
  /// so it cannot drift from what they do.
  static func queueLabelForCurrentConversionWork() async -> String {
    (try? await offTheCooperativePool {
      String(cString: __dispatch_queue_get_label(nil))
    }) ?? "unknown"
  }

  /// Runs synchronous, CPU-bound image or media work off the Swift cooperative pool under
  /// `ConversionGate.shared`, keeping concurrent ImageIO decodes bounded across attachments,
  /// blurhash, stickers, and Genmoji alike.
  package static func runGated<T: Sendable>(
    _ body: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await ConversionGate.shared.run {
      try await offTheCooperativePool(body)
    }
  }

  /// Runs synchronous work on `conversionQueue` and awaits its result.
  private static func offTheCooperativePool<T: Sendable>(
    _ body: @escaping @Sendable () throws -> T
  ) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
      conversionQueue.async {
        continuation.resume(with: Result { try body() })
      }
    }
  }

  /// Runs a conversion into a UNIQUE temporary file and moves it into place when it is
  /// whole.
  ///
  /// The converters write straight to their destination (`CGImageDestinationCreateWithURL`
  /// and `AVAssetExportSession` both do), and the destination is derived from the source and
  /// the requested variant, so it is the SAME path for every caller asking for the same
  /// thing. Two concurrent downloads of one attachment therefore both missed the cache and
  /// both wrote the same file, and a third arriving mid-write found it present, passed the
  /// existence-and-mtime check, and was served a half-written JPEG. On a slow tunnel with a
  /// thirty-minute timeout, several requests for one image is the normal case rather than a
  /// race somebody has to arrange.
  ///
  /// A rename within one directory is atomic, so a reader sees either the previous file or
  /// the complete new one and never a partial. The loser of a race replaces the winner's
  /// file with an identical one, which is wasted work and not a wrong answer.
  private func writingAtomically(
    to destination: String,
    _ convert: (String) async throws -> Void
  ) async throws {
    let temporary = destination + ".partial-\(UUID().uuidString)"
    do {
      try await convert(temporary)
    } catch {
      try? FileManager.default.removeItem(atPath: temporary)
      throw error
    }
    // `replaceItemAt` handles the destination already existing, which it will whenever two
    // requests raced; `moveItem` throws there.
    _ = try FileManager.default.replaceItemAt(
      URL(fileURLWithPath: destination), withItemAt: URL(fileURLWithPath: temporary)
    )
  }

  // MARK: - Audio

  private func convertAudio(path: String, mimeType: String) async -> Resolved? {
    let format = AttachmentDelivery.Format.m4a
    let destination = cachePath(for: path, variant: "audio", extension: format.fileExtension)
    if let cached = existingCache(destination, sourcePath: path) {
      return Resolved(path: cached, mimeType: format.mimeType, format: format)
    }

    do {
      try FileManager.default.createDirectory(
        at: cacheDirectory, withIntermediateDirectories: true
      )
      try await gate.run {
        try await writingAtomically(to: destination) { temporary in
          try await AudioConverter.convert(source: path, destination: temporary)
        }
      }
      await sweepIfDue()
      return Resolved(path: destination, mimeType: format.mimeType, format: format)
    } catch {
      logConversionFailure(kind: "audio", mimeType: mimeType, error: error)
      return nil
    }
  }

  /// The original is served instead, which is the right fallback and the wrong thing to
  /// do silently: a client that asked for a JPEG and got HEIC shows a broken image. The
  /// type and the error, never the path: attachment file names are whatever the sender
  /// called them.
  private func logConversionFailure(kind: String, mimeType: String, error: any Error) {
    logger.debug(
      "Attachment conversion failed; serving the original",
      metadata: [
        "kind": .string(kind),
        "mimeType": .string(mimeType),
        "error": .string(String(describing: error)),
      ])
  }

  // MARK: - Cache

  /// A stable name for one source file and one set of conversion options.
  ///
  /// Hashed rather than derived from the path: attachment paths contain spaces, `~` and
  /// unicode, and the variant has to be part of the name or two different sizes of the same
  /// photo would collide on one cache entry.
  private func cachePath(for source: String, variant: String, extension ext: String) -> String {
    var hash: UInt64 = 0xcbf2_9ce4_8422_2325
    for byte in (source + "|" + variant).utf8 {
      hash ^= UInt64(byte)
      hash = hash &* 0x0000_0100_0000_01b3
    }
    return
      cacheDirectory
      .appendingPathComponent(String(format: "%016llx.%@", hash, ext))
      .path
  }

  /// A cached conversion, but only if it is newer than the file it came from.
  ///
  /// The staleness check matters because an attachment path can be REUSED: iMessage
  /// re-downloads a purged attachment to the same location, and serving the old conversion
  /// would hand back the previous image indefinitely.
  /// Three `stat` calls where there were two `attributesOfItem` calls and an existence check.
  ///
  /// `attributesOfItem` builds a whole `FileAttributeKey` dictionary -- owner, permissions,
  /// inode, type, a dozen boxed values -- to answer one question about one date. `lstat`
  /// answers it for a small fraction of the cost, and this runs twice per download, on the path a
  /// client hits once per image in a conversation.
  private func existingCache(_ destination: String, sourcePath: String) -> String? {
    guard let cached = Self.modificationTime(of: destination),
      let source = Self.modificationTime(of: sourcePath),
      cached >= source
    else { return nil }
    return destination
  }

  /// A file's modification time, or nil if it is not a regular file.
  ///
  /// The existence check is folded in: `stat` failing IS "not there", so the separate
  /// `fileExists` call this replaced was a third trip through the filesystem to learn
  /// something the next call was about to find out anyway.
  static func modificationTime(of path: String) -> Date? {
    var status = stat()
    guard stat(path, &status) == 0, status.st_mode & S_IFMT == S_IFREG else { return nil }
    return Date(
      timeIntervalSince1970: Double(status.st_mtimespec.tv_sec)
        + Double(status.st_mtimespec.tv_nsec) / 1_000_000_000)
  }

  // MARK: - Eviction

  /// How much converted output may sit on disk before the oldest is dropped.
  ///
  /// A cache with no ceiling is a disk leak with a slow fuse, and this is the fastest-growing
  /// store the server owns: one entry per image or voice note any client ever fetches, plus a
  /// separate entry per requested size of the same photo.
  ///
  /// Two gigabytes is chosen to be generous rather than tight, because a miss costs a
  /// re-encode rather than a lost file: every entry is reproducible from an attachment that
  /// is still on disk. If this ever needs to be tunable it should become a `Setting<Int>`;
  /// it is a constant while there is no evidence anyone needs to move it.
  static let sizeBudget = 2 * 1024 * 1024 * 1024

  /// Dropped regardless of the size budget. A conversion nobody has asked for in a month is
  /// one the next request can pay for again.
  static let maximumAge: TimeInterval = 30 * 24 * 60 * 60

  /// Brings the cache directory back inside its budget.
  ///
  /// Age first, then size, oldest first. "Oldest" is by modification date, which is set when
  /// the conversion is written, so this is oldest-first rather than least-recently-used. The
  /// difference would matter for a cache that is expensive to miss; this one costs a
  /// re-encode, and true LRU would mean writing to the file on every cache HIT to bump its
  /// timestamp, which is a worse trade on the hardware this targets.
  ///
  /// **Only files this type wrote are considered.** The name has to match what `cachePath`
  /// produces (sixteen hex digits and a known extension) because `cacheDirectory` is
  /// injectable, and a sweep that deleted whatever it found would be one bad argument away
  /// from deleting someone's files. `DirectorySweeper` takes that predicate as a required
  /// argument.
  ///
  /// The limits are parameters rather than only constants so a test can exceed a budget
  /// without writing two gigabytes to disk to do it.
  func sweep(
    sizeBudget: Int = AttachmentConversion.sizeBudget,
    maximumAge: TimeInterval = AttachmentConversion.maximumAge
  ) async {
    let outcome = DirectorySweeper(
      maximumAge: maximumAge, sizeBudget: sizeBudget, owns: Self.isCacheFileName
    ).sweep(cacheDirectory)
    // Also clean up orphaned `.partial-*` staging files left by a killed conversion once
    // they are past `partialLifetime` so in-flight conversions are never touched.
    _ = DirectorySweeper(
      maximumAge: Self.partialLifetime, sizeBudget: .max, owns: Self.isPartialCacheFileName
    ).sweep(cacheDirectory)
    Self.log(
      logger, removed: outcome.removed, reclaimed: outcome.reclaimedBytes,
      remaining: outcome.remainingBytes)
  }

  /// How much the cache holds: what Settings shows beside its Clear button. Off the caller's
  /// actor, because a full cache is thousands of files to stat.
  package func cacheUsage() async -> CacheUsage {
    let measured = Self.owner.measure(cacheDirectory)
    return CacheUsage(files: measured.entries, bytes: measured.bytes)
  }

  /// Empties the cache on request, and says what went. Every entry is a conversion of an
  /// attachment still on disk, so the cost is the next download re-encoding it; only files
  /// this type wrote are touched, as for the budgeted sweep.
  package func clearCache() async -> CacheUsage {
    await sweeps.stop()
    let outcome = Self.owner.removeAll(cacheDirectory)
    _ = Self.partialOwner.removeAll(cacheDirectory)
    Self.log(
      logger, removed: outcome.removed, reclaimed: outcome.reclaimedBytes,
      remaining: outcome.remainingBytes)
    return CacheUsage(files: outcome.removed, bytes: outcome.reclaimedBytes)
  }

  /// What the cache holds, or what a clear removed.
  package struct CacheUsage: Sendable, Equatable {
    package var files: Int
    package var bytes: Int
    package init(files: Int, bytes: Int) {
      self.files = files
      self.bytes = bytes
    }
  }

  /// A sweeper whose only use is its ownership rule; the limits are never read.
  private static let owner = DirectorySweeper(
    maximumAge: .infinity, sizeBudget: .max, owns: Self.isCacheFileName)

  private static let partialOwner = DirectorySweeper(
    maximumAge: .infinity, sizeBudget: .max, owns: Self.isPartialCacheFileName)

  /// Waits for a sweep in flight to finish, so none outlives the server that started it.
  package func stopSweeping() async {
    await sweeps.stop()
  }

  private static func log(_ logger: Logger, removed: Int, reclaimed: Int, remaining: Int) {
    guard removed > 0 else { return }
    logger.info(
      "Evicted converted attachments",
      metadata: [
        "removed": .stringConvertible(removed),
        "reclaimedMB": .stringConvertible(reclaimed / (1024 * 1024)),
        "remainingMB": .stringConvertible(remaining / (1024 * 1024)),
      ])
  }

  /// Whether a name is one `cachePath` produced: sixteen hex digits, then a known extension.
  /// `jpg` is accepted beside the formats' own extensions so that a cache holding entries
  /// under it still sweeps them.
  static func isCacheFileName(_ name: String) -> Bool {
    let parts = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, Self.cacheExtensions.contains(String(parts[1])) else { return false }
    let stem = parts[0]
    return stem.count == 16 && stem.allSatisfy(\.isHexDigit)
  }

  /// Whether a name is a `.partial-<uuid>` staging file written by `writingAtomically`.
  static func isPartialCacheFileName(_ name: String) -> Bool {
    guard let marker = name.range(of: ".partial-") else { return false }
    let base = String(name[..<marker.lowerBound])
    let suffix = name[marker.upperBound...]
    return !suffix.isEmpty && isCacheFileName(base)
  }

  /// Sweeps if the gate is open, without making the caller wait.
  ///
  /// Called after a conversion is written rather than on a timer, so a server that is not
  /// converting anything does no work, and the cache only grows when a conversion is
  /// written, so that is exactly when the budget can be exceeded.
  private func sweepIfDue() async {
    guard case .allowed = await sweepGate.attempt() else { return }
    // Off the request, under an owner: nothing downloading an attachment should wait on a
    // directory scan, and the server's stop waits for this one (`stopSweeping()`).
    sweeps.startIfIdle { await self.sweep() }
  }

  static let cacheExtensions: Set<String> =
    Set(AttachmentDelivery.Format.allCases.map(\.fileExtension)).union(["jpg"])
}
