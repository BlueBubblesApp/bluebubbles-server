//  UploadReceiverTests
//
//  A file upload is written to disk as it arrives, and nothing it wrote outlives a failure.
//
//  Two properties, both about what is on DISK afterwards, because that is where this can be
//  wrong without any request failing: a file a byte short of what was sent, and a refused
//  upload that left its bytes behind. Every test reads the directory itself.

import BBCore
import Foundation
import NIOCore
import Testing

@testable import BBHTTPAPI

@Suite("Upload receiver")
struct UploadReceiverTests {

  private static let boundary = "----BBReceiverBoundary"

  private func directory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-upload-receiver-\(UUID().uuidString)")
  }

  private func receiver(
    in directory: URL, files: Int = 1024 * 1024, fields: Int = 64 * 1024
  ) -> UploadReceiver {
    UploadReceiver(directory: directory, maximumFileBytes: files, maximumFieldBytes: fields)
  }

  /// What is in the directory now. Empty when it was never created.
  private func contents(of directory: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
  }

  /// A body delivered in pieces of `size` bytes, so parts straddle the pieces.
  private func stream(_ body: Data, pieces size: Int = 37) -> AsyncStream<ByteBuffer> {
    AsyncStream { continuation in
      var offset = 0
      while offset < body.count {
        let end = min(offset + size, body.count)
        continuation.yield(ByteBuffer(bytes: body[offset..<end]))
        offset = end
      }
      continuation.finish()
    }
  }

  private func field(_ name: String, _ value: String) -> Data {
    Data(
      "--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
        .utf8)
  }

  private func file(_ name: String, _ bytes: Data, complete: Bool = true) -> Data {
    var part = Data(
      """
      --\(Self.boundary)\r
      Content-Disposition: form-data; name="\(name)"; filename="clip.mov"\r
      Content-Type: video/quicktime\r
      \r

      """.utf8)
    part += bytes
    if complete { part += Data("\r\n".utf8) }
    return part
  }

  private var closing: Data { Data("--\(Self.boundary)--\r\n".utf8) }

  /// Bytes that are not text and contain the things a boundary search trips on.
  private func payload(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ ($0 / 251)) })
      + Data("\r\n--\r\n".utf8)
  }

  @Test("A file part is on disk byte for byte, and a field is in memory")
  func fileLandsOnDisk() async throws {
    let directory = directory()
    let bytes = payload(20_000)
    let body = field("chatGuid", "any;-;someone@example.com") + file("attachment", bytes) + closing

    let form = try #require(
      try await receiver(in: directory).receive(stream(body), boundary: Self.boundary))

    #expect(form["chatGuid"]?.text == "any;-;someone@example.com")
    let part = try #require(form["attachment"])
    #expect(part.filename == "clip.mov")
    #expect(part.contentType == "video/quicktime")
    guard case .file(let url, let byteCount) = part.content else {
      Issue.record("a part with a filename is written to disk, not held")
      return
    }
    #expect(byteCount == bytes.count)
    #expect(try Data(contentsOf: url) == bytes)
    #expect(url.deletingLastPathComponent().path == directory.path)
    // Private bytes in transit: nobody but the owner reads them.
    let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions]
    #expect((mode as? NSNumber)?.intValue == 0o600)
  }

  @Test("However the body is cut, the file is the same")
  func pieceSizeDoesNotChangeTheFile() async throws {
    let bytes = payload(5_000)
    let body = file("attachment", bytes) + closing
    for size in [1, 2, 3, 7, 64, 4096, body.count] {
      let directory = directory()
      let form = try #require(
        try await receiver(in: directory).receive(
          stream(body, pieces: size), boundary: Self.boundary))
      guard case .file(let url, _) = try #require(form["attachment"]).content else {
        Issue.record("pieces of \(size): the part is not on disk")
        continue
      }
      #expect(try Data(contentsOf: url) == bytes, "pieces of \(size)")
    }
  }

  @Test("Discarding a form deletes the files nobody moved, and only those")
  func discardDeletesWhatWasNotKept() async throws {
    let directory = directory()
    let body =
      file("kept", payload(100)) + file("unwanted", payload(100)) + closing
    let form = try #require(
      try await receiver(in: directory).receive(stream(body), boundary: Self.boundary))
    guard case .file(let kept, _) = try #require(form["kept"]).content else { return }

    // What a handler does with a file it wants.
    let home = directory.appendingPathComponent("home")
    try FileManager.default.moveItem(at: kept, to: home)

    UploadReceiver.discard(form)
    #expect(contents(of: directory) == ["home"])
  }

  @Test("A file past the ceiling is refused with nothing left on disk")
  func oversizedFileLeavesNothing() async throws {
    let directory = directory()
    let body = file("first", payload(400)) + file("second", payload(4_000)) + closing
    await #expect(throws: PayloadTooLarge.self) {
      _ = try await receiver(in: directory, files: 2_000)
        .receive(stream(body), boundary: Self.boundary)
    }
    // The first file was complete and inside the ceiling. It goes too: the request failed.
    #expect(contents(of: directory).isEmpty)
  }

  @Test("Fields past the in-memory ceiling are refused")
  func oversizedFieldIsRefused() async throws {
    let directory = directory()
    let body = field("note", String(repeating: "a", count: 5_000)) + closing
    await #expect(throws: PayloadTooLarge.self) {
      _ = try await receiver(in: directory, fields: 1_000)
        .receive(stream(body), boundary: Self.boundary)
    }
  }

  @Test("A body of parts nothing keeps is still bounded")
  func droppedPartsAreBounded() async throws {
    // A part with no name is read past, so neither ceiling on what is KEPT ever sees it.
    let directory = directory()
    var body = Data("--\(Self.boundary)\r\nContent-Type: text/plain\r\n\r\n".utf8)
    body += Data(repeating: 0x41, count: 10_000)
    body += Data("\r\n".utf8) + closing
    await #expect(throws: PayloadTooLarge.self) {
      _ = try await receiver(in: directory, files: 2_000, fields: 1_000)
        .receive(stream(body), boundary: Self.boundary)
    }
  }

  @Test("A form that cannot be read leaves nothing on disk")
  func unreadableFormLeavesNothing() async throws {
    let directory = directory()
    // A complete file, then a part with no blank line.
    let body =
      file("attachment", payload(300))
      + Data("--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"x\"\r\n".utf8)
      + closing
    await #expect(throws: MultipartForm.MultipartError.self) {
      _ = try await receiver(in: directory).receive(stream(body), boundary: Self.boundary)
    }
    #expect(contents(of: directory).isEmpty)
  }

  @Test("A body that fails partway leaves nothing on disk")
  func failedBodyLeavesNothing() async throws {
    struct Dropped: Error {}
    let directory = directory()
    let head = file("attachment", payload(3_000), complete: false)
    let body = AsyncThrowingStream<ByteBuffer, any Error> { continuation in
      continuation.yield(ByteBuffer(bytes: head))
      continuation.finish(throwing: Dropped())
    }
    await #expect(throws: Dropped.self) {
      _ = try await receiver(in: directory).receive(body, boundary: Self.boundary)
    }
    #expect(contents(of: directory).isEmpty)
  }

  @Test("A file the body ended inside is not a part, and is not kept")
  func truncatedFileIsDropped() async throws {
    let directory = directory()
    let body = field("chatGuid", "x") + file("attachment", payload(3_000), complete: false)
    let form = try #require(
      try await receiver(in: directory).receive(stream(body), boundary: Self.boundary))
    #expect(form["chatGuid"]?.text == "x")
    #expect(form["attachment"] == nil)
    #expect(contents(of: directory).isEmpty)
  }

  @Test("A body with no bytes is no form")
  func emptyBodyIsNil() async throws {
    let form = try await receiver(in: directory()).receive(stream(Data()), boundary: Self.boundary)
    #expect(form == nil)
  }

  @Test("Too many empty file parts are refused and leave nothing on disk")
  func tooManyFilePartsAreRefused() async throws {
    let directory = directory()
    var body = Data()
    for index in 0..<4 {
      body += file("file\(index)", Data())
    }
    body += closing
    let capped = UploadReceiver(
      directory: directory, maximumFileBytes: 1024 * 1024, maximumFieldBytes: 64 * 1024,
      maximumParts: 64, maximumFiles: 3)
    await #expect(throws: MultipartForm.MultipartError.self) {
      _ = try await capped.receive(stream(body), boundary: Self.boundary)
    }
    #expect(contents(of: directory).isEmpty)
  }

  @Test("Too many total parts are refused in both UploadReceiver and MultipartForm.parse")
  func tooManyPartsAreRefused() async throws {
    let directory = directory()
    var body = Data()
    for index in 0..<5 {
      body += field("f\(index)", "v")
    }
    body += closing
    let capped = UploadReceiver(
      directory: directory, maximumFileBytes: 1024 * 1024, maximumFieldBytes: 64 * 1024,
      maximumParts: 4, maximumFiles: 8)
    await #expect(throws: MultipartForm.MultipartError.self) {
      _ = try await capped.receive(stream(body), boundary: Self.boundary)
    }
    #expect(throws: MultipartForm.MultipartError.self) {
      _ = try MultipartForm.parse(
        body: body, contentType: "multipart/form-data; boundary=\(Self.boundary)",
        maximumParts: 4)
    }
  }

  @Test("Uploads are received into the directory the upload store reads")
  func defaultDirectoryIsTheUploadStores() {
    // A handler MOVES a received file into the store. The two are the same directory by
    // default so that the move is a rename and the store's sweep covers what a crash leaves.
    #expect(HTTPAPIConfiguration().uploadDirectory == ApplicationSupport.uploads)
  }
}
