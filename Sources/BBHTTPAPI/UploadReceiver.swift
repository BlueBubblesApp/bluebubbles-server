//  UploadReceiver
//  A file upload, written to disk as it arrives.
//
//  The routes that take a file read their body through this rather than collecting it. Each
//  file part goes straight to a file of its own in the uploads directory, the text fields
//  stay in memory, and the handler is given a `MultipartForm` whose file parts are paths. A
//  one-gigabyte video therefore costs one network buffer of memory, where collecting it cost
//  the whole file, and it is written once: the handler moves the file into place rather than
//  writing its bytes a second time.
//
//  Three rules a caller relies on:
//
//    - A file this wrote belongs to the REQUEST. `discard(_:)` deletes whatever the handler
//      did not move, and `HTTPAPIBuilder.dispatch` calls it on every way out. A receive that
//      throws deletes its own files first, so a refused, abandoned or timed-out upload leaves
//      nothing behind.
//    - The ceilings are enforced as the bytes arrive, not afterwards. A body past one stops
//      being read and is answered 413 with nothing kept.
//    - Files are written under the uploads directory, the one place private bytes in transit
//      may live, so the handler's move is a rename on one volume and the store's sweep
//      reclaims anything a crash strands.
//
//  Writes run on `NIOThreadPool.singleton`, as `FileBodySequence`'s reads do: `write(2)`
//  blocks, and a large upload issues thousands of them.

import BBCore
import Foundation
import NIOCore
import NIOPosix

struct UploadReceiver: Sendable {

  /// Where file parts are written. The upload store's own directory.
  let directory: URL
  /// The most the file parts of one request may total.
  let maximumFileBytes: Int
  /// The most the parts held in memory may total.
  let maximumFieldBytes: Int
  /// The most parts (named or dropped) one multipart body may contain.
  let maximumParts: Int
  /// The most file parts one multipart body may write to disk.
  let maximumFiles: Int

  init(
    directory: URL,
    maximumFileBytes: Int,
    maximumFieldBytes: Int,
    maximumParts: Int = MultipartForm.maximumParts,
    maximumFiles: Int = MultipartForm.maximumFiles
  ) {
    self.directory = directory
    self.maximumFileBytes = maximumFileBytes
    self.maximumFieldBytes = maximumFieldBytes
    self.maximumParts = maximumParts
    self.maximumFiles = maximumFiles
  }

  /// Reads a multipart body to its end.
  ///
  /// - Returns: the form, or nil for a body with no bytes in it. A part the body ended in
  ///   the middle of is left out, as `MultipartForm.parse(body:contentType:)` leaves it out.
  /// - Throws: `PayloadTooLarge` past a ceiling, `MultipartForm.MultipartError` for a form
  ///   that cannot be read, and whatever the body or the disk fails with. Nothing this wrote
  ///   survives a throw.
  func receive<Body: AsyncSequence>(
    _ body: Body, boundary: String
  ) async throws -> MultipartForm? where Body.Element == ByteBuffer {
    var session = Session(receiver: self, reader: MultipartStreamReader(boundary: boundary))
    do {
      for try await buffer in body where buffer.readableBytes > 0 {
        try Task.checkCancellation()
        try await session.take(Data(buffer.readableBytesView))
      }
      if Task.isCancelled {
        session.abandon()
        throw CancellationError()
      }
      return session.finish()
    } catch {
      session.abandon()
      throw error
    }
  }

  /// Deletes the files of `form` that are still where this wrote them.
  ///
  /// A handler that kept a file moved it, so what is left is what nobody wanted: the file
  /// part of a request that was refused, or a second file a route had no use for.
  static func discard(_ form: MultipartForm) {
    for part in form.parts {
      guard case .file(let url, _) = part.content else { continue }
      remove(url)
    }
  }

  /// Best effort, and deliberately so: a file that cannot be deleted here is reclaimed by the
  /// upload store's sweep, and failing the request over it would report a tidying problem as
  /// the upload's.
  private static func remove(_ url: URL) {
    guard FileManager.default.fileExists(atPath: url.path) else { return }
    try? FileManager.default.removeItem(at: url)
  }

  /// What a write failed with.
  struct WriteFailure: BBError {
    let errorNumber: CInt
    var code: String { "http.upload_write_failed" }
    var domain: Subsystem { .http }
    var title: String { "An upload could not be saved" }
    var body: String {
      "The upload could not be written to disk: \(String(cString: strerror(errorNumber)))."
    }
  }

  // MARK: - One body

  private struct Session {
    let receiver: UploadReceiver
    var reader: MultipartStreamReader
    var parts: [MultipartForm.Part] = []
    var open: OpenPart?
    /// Every file created, so a throw can delete the complete ones as well as the open one.
    var written: [URL] = []
    var received = 0
    var fileBytes = 0
    var fieldBytes = 0
    var seenParts = 0

    enum OpenPart {
      /// A part with no name. Its bytes are read past.
      case dropped
      case field(MultipartForm.PartHeaders, Data)
      case file(MultipartForm.PartHeaders, URL, descriptor: CInt, byteCount: Int)
    }

    mutating func take(_ bytes: Data) async throws {
      // The two ceilings bound what is kept. This bounds what is READ, which is otherwise
      // unlimited for a body made of parts that are dropped.
      received += bytes.count
      guard received <= receiver.maximumFileBytes + receiver.maximumFieldBytes else {
        throw PayloadTooLarge(limit: receiver.maximumFileBytes)
      }
      for event in try reader.consume(bytes) {
        switch event {
        case .partBegan(let headers): open = try begin(headers)
        case .body(let data): try await append(data)
        case .partEnded: end()
        }
      }
    }

    private mutating func begin(_ headers: MultipartForm.PartHeaders?) throws -> OpenPart {
      seenParts += 1
      guard seenParts <= receiver.maximumParts else {
        throw MultipartForm.MultipartError.malformed("too many parts in multipart form")
      }
      guard let headers else { return .dropped }
      // A filename is what makes a part a file. A part without one is a field, however
      // large, and is held in memory under the field ceiling.
      guard headers.filename != nil else { return .field(headers, Data()) }
      guard written.count < receiver.maximumFiles else {
        throw MultipartForm.MultipartError.malformed("too many files in multipart form")
      }

      try FileManager.default.createDirectory(
        at: receiver.directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let url = receiver.directory.appendingPathComponent(
        "incoming-\(UUID().uuidString.lowercased())")
      // Owner-only, and refused if the name is somehow taken: these are private bytes.
      let descriptor = Darwin.open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
      guard descriptor >= 0 else { throw WriteFailure(errorNumber: errno) }
      written.append(url)
      return .file(headers, url, descriptor: descriptor, byteCount: 0)
    }

    private mutating func append(_ data: Data) async throws {
      switch open {
      case nil, .dropped:
        return

      case .field(let headers, var held):
        fieldBytes += data.count
        guard fieldBytes <= receiver.maximumFieldBytes else {
          throw PayloadTooLarge(limit: receiver.maximumFieldBytes)
        }
        // Released first, so `held` is the only reference and the append grows it in place
        // rather than copying the field on every piece.
        open = nil
        held.append(data)
        open = .field(headers, held)

      case .file(let headers, let url, let descriptor, let byteCount):
        fileBytes += data.count
        guard fileBytes <= receiver.maximumFileBytes else {
          throw PayloadTooLarge(limit: receiver.maximumFileBytes)
        }
        try await UploadReceiver.write(data, to: descriptor)
        open = .file(headers, url, descriptor: descriptor, byteCount: byteCount + data.count)
      }
    }

    private mutating func end() {
      switch open {
      case nil, .dropped:
        break
      case .field(let headers, let held):
        parts.append(
          .init(
            name: headers.name, filename: headers.filename, contentType: headers.contentType,
            content: .memory(held)))
      case .file(let headers, let url, let descriptor, let byteCount):
        Darwin.close(descriptor)
        parts.append(
          .init(
            name: headers.name, filename: headers.filename, contentType: headers.contentType,
            content: .file(url, byteCount: byteCount)))
      }
      open = nil
    }

    /// The body ended. A part still open never reached its delimiter, so it is not a part.
    mutating func finish() -> MultipartForm? {
      if case .file(_, let url, let descriptor, _) = open {
        Darwin.close(descriptor)
        UploadReceiver.remove(url)
      }
      open = nil
      return received == 0 ? nil : MultipartForm(parts: parts)
    }

    /// The receive is throwing. Nothing it wrote is kept.
    mutating func abandon() {
      if case .file(_, _, let descriptor, _) = open { Darwin.close(descriptor) }
      open = nil
      written.forEach(UploadReceiver.remove)
    }
  }

  /// Writes all of `data`, off the cooperative pool.
  private static func write(_ data: Data, to descriptor: CInt) async throws {
    try await NIOThreadPool.singleton.runIfActive {
      try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
          let written = Darwin.write(descriptor, base + offset, raw.count - offset)
          // `EINTR` is a signal arriving mid-write and is retried. Anything else is real: a
          // full disk is the one a person will meet, and it is reported as what it is.
          if written < 0 {
            if errno == EINTR { continue }
            throw WriteFailure(errorNumber: errno)
          }
          offset += written
        }
      }
    }
  }
}
