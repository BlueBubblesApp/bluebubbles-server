//  UploadStreamingTests
//
//  A route that takes a file receives it on disk, through the real listener.
//
//  `UploadReceiverTests` holds the receiver to its rules; this holds the SERVER to using it,
//  which is the part a unit test cannot see: that a file route's body never passes through
//  the in-memory ceiling, that the handler is handed a file rather than bytes, and that
//  whatever the request leaves behind is gone when the response is. Each test reads the
//  upload directory after the reply.

import BBAuth
import BBCore
import BBMedia
import BBSerialization
import BBTestHTTP
import Foundation
import Testing

@testable import BBHTTPAPI
@testable import BBHandlers

@Suite("Upload streaming", .serialized)
struct UploadStreamingTests {

  private static let boundary = "----BBUploadStreamingBoundary"
  private static var contentType: String { "multipart/form-data; boundary=\(boundary)" }
  private static let password = "upload-streaming-test"
  private static let fileRoute = HandlerID("upload.file")
  private static let collectedRoute = HandlerID("upload.collected")

  /// One route that takes a file and one that does not, both reading the same form.
  private static let group = RouteGroup(
    "Upload", prefix: "upload",
    routes: [
      RouteDefinition(.post, "file", fileRoute, requires: .unauthenticated, body: .file),
      RouteDefinition(.post, "collected", collectedRoute, requires: .unauthenticated),
    ])

  /// Both test routes answered, since the router refuses to mount a route with no handler.
  private func registry(
    file: @escaping RouteHandler = { _ in .data(nil) },
    collected: @escaping RouteHandler = { _ in .data(nil) }
  ) -> HandlerRegistry {
    TestHTTPServer.registry([(Self.fileRoute, file), (Self.collectedRoute, collected)])
  }

  private func directory() -> URL {
    FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-upload-streaming-\(UUID().uuidString)")
  }

  /// A small in-memory ceiling and a larger upload one, so a file between the two shows
  /// which path a body took.
  private func configuration(_ directory: URL) -> HTTPAPIConfiguration {
    HTTPAPIConfiguration(
      maximumBodySize: 8 * 1024, maximumUploadSize: 512 * 1024, uploadDirectory: directory)
  }

  private func contents(of directory: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
  }

  private static func form(fields: [String: String] = [:], file: Data?) -> Data {
    var body = Data()
    for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
      body += Data(
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
          .utf8)
    }
    if let file {
      body += Data(
        """
        --\(boundary)\r
        Content-Disposition: form-data; name="attachment"; filename="clip.mov"\r
        Content-Type: video/quicktime\r
        \r

        """.utf8)
      body += file
      body += Data("\r\n".utf8)
    }
    body += Data("--\(boundary)--\r\n".utf8)
    return body
  }

  private static func payload(_ count: Int) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: $0 &* 17 &+ ($0 / 253)) })
  }

  private static func post(
    port: Int, path: String, body: Data, contentType: String? = UploadStreamingTests.contentType
  ) async throws -> TestHTTPServer.Reply {
    try await TestHTTPServer.send(
      port: port, method: "POST", path: path, body: body, contentType: contentType)
  }

  @Test("A file larger than the in-memory ceiling arrives on disk, intact")
  func fileArrivesOnDisk() async throws {
    let directory = directory()
    let bytes = Self.payload(200 * 1024)
    let seen = Seen()

    let registry = registry { request in
      let form = try request.multipartForm()
      let part = form?["attachment"]
      var onDisk: Data?
      if case .file(let url, _) = part?.content { onDisk = try Data(contentsOf: url) }
      await seen.record(
        fileBytes: onDisk, bodyWasCollected: request.body != nil,
        note: form?["note"]?.text)
      return .data(nil)
    }

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/file",
        body: Self.form(fields: ["note": "BB test"], file: bytes))
      #expect(reply.status == 200)
    }

    #expect(await seen.fileBytes == bytes)
    #expect(await seen.note == "BB test")
    #expect(await seen.bodyWasCollected == false, "the file went through the in-memory body")
    // The handler did not keep it, so it is gone with the request.
    #expect(contents(of: directory).isEmpty)
  }

  /// The receiver writes into the store's directory, and the store's sweep touches only names
  /// it claims. A file part a crash strands there is reclaimed only if the two agree on its
  /// name, and they are spelled in two modules that do not link each other.
  @Test("A file part being received is a name the upload store's sweep claims")
  func receivedFileIsOwnedByTheStore() async throws {
    let directory = directory()
    let seen = Seen()

    let registry = registry { request in
      let form = try request.multipartForm()
      if case .file(let url, _) = form?["attachment"]?.content {
        await seen.record(path: url.path)
      }
      return .data(nil)
    }

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/file", body: Self.form(file: Self.payload(1024)))
      #expect(reply.status == 200)
    }

    let path = try #require(await seen.path)
    #expect(
      UploadStore.owns((path as NSString).lastPathComponent),
      "the receiver names a file part something the store's sweep would never reclaim")
  }

  @Test("A file the handler stages is moved, and nothing else is left")
  func stagedFileIsKept() async throws {
    let directory = directory()
    let uploads = UploadStore(directory: directory)
    let bytes = Self.payload(64 * 1024)
    let seen = Seen()

    let registry = registry { request in
      let body = try UploadedFileBody.parse(request, filePart: "attachment", uploads: uploads)
      await seen.record(path: body.path)
      return .data(nil)
    }

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/file",
        body: Self.form(fields: ["name": "holiday.mov"], file: bytes))
      #expect(reply.status == 200)
    }

    let path = try #require(await seen.path)
    #expect((path as NSString).lastPathComponent == "holiday.mov")
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == bytes)
    // The staged file's own directory, and no `incoming-` file beside it.
    #expect(contents(of: directory).filter { $0.hasPrefix("incoming-") }.isEmpty)
    #expect(contents(of: directory).count == 1)
  }

  @Test("An upload past the ceiling is a 413 with nothing left on disk")
  func oversizedUploadIsRefused() async throws {
    let directory = directory()
    let registry = registry()

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/file",
        body: Self.form(file: Self.payload(700 * 1024)))
      #expect(reply.status == 413)
      #expect(reply.body?["error"]?["type"]?.stringValue == ErrorType.validationError.rawValue)
    }
    #expect(contents(of: directory).isEmpty)
  }

  @Test("The same file on a route that does not take one is still refused at the old ceiling")
  func collectedRouteKeepsItsCeiling() async throws {
    let directory = directory()
    let registry = registry()

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/collected",
        body: Self.form(file: Self.payload(200 * 1024)))
      #expect(reply.status == 413)
    }
    #expect(contents(of: directory).isEmpty)
  }

  @Test("A request validation refuses leaves no file behind")
  func refusedRequestLeavesNothing() async throws {
    // The real attachment route, whose rule set requires `chatGuid` and `name`. The file is
    // on disk before the fields that are missing can be known to be missing.
    let directory = directory()
    let reached = Seen()
    let registry = TestHTTPServer.registry(.messageSendAttachment) { _ in
      await reached.record(path: "reached")
      return .data(nil)
    }

    try await TestHTTPServer.run(
      registry: registry, configuration: configuration(directory),
      authentication: .password(Self.password)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/message/attachment?password=\(Self.password)",
        body: Self.form(file: Self.payload(100 * 1024)))
      #expect(reply.status == 400, "\(reply.status): \(reply.text)")
    }
    #expect(await reached.path == nil, "validation let the request through")
    #expect(contents(of: directory).isEmpty)
  }

  @Test("A caller who is not admitted writes nothing")
  func unauthenticatedUploadWritesNothing() async throws {
    let directory = directory()
    let registry = TestHTTPServer.registry(.messageSendAttachment) { _ in .data(nil) }

    try await TestHTTPServer.run(
      registry: registry, configuration: configuration(directory),
      authentication: .password(Self.password)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/message/attachment",
        body: Self.form(
          fields: ["chatGuid": "any;-;someone@example.com", "name": "clip.mov"],
          file: Self.payload(100 * 1024)))
      #expect(reply.status == 401)
    }
    // Not even the directory: the body was never read.
    #expect(!FileManager.default.fileExists(atPath: directory.path))
  }

  @Test("A JSON body on a route that takes a file is collected, as before")
  func jsonBodyIsCollected() async throws {
    let directory = directory()
    let seen = Seen()
    let registry = registry { request in
      await seen.record(
        fileBytes: request.body, bodyWasCollected: request.body != nil,
        note: try request.multipartForm() == nil ? "no form" : "form")
      return .data(nil)
    }

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let reply = try await Self.post(
        port: port, path: "/api/v1/upload/file", body: Data(#"{"filePath":"a/b.png"}"#.utf8),
        contentType: "application/json")
      #expect(reply.status == 200)
    }
    #expect(await seen.bodyWasCollected == true)
    #expect(await seen.note == "no form")
    #expect(await seen.fileBytes == Data(#"{"filePath":"a/b.png"}"#.utf8))
  }

  @Test("A form that cannot be read is answered the same on either kind of route")
  func unreadableFormAnswersAlike() async throws {
    // A part with no blank line. The streamed route carries the failure to the handler, so
    // the client sees what the collected route has always shown it.
    let directory = directory()
    let broken =
      Data("--\(Self.boundary)\r\nContent-Disposition: form-data; name=\"x\"\r\n".utf8)
      + Data("--\(Self.boundary)--\r\n".utf8)
    let handler: RouteHandler = { request in
      _ = try request.multipartForm()
      return .data(nil)
    }
    let registry = registry(file: handler, collected: handler)

    try await TestHTTPServer.run(
      registry: registry, groups: [Self.group], configuration: configuration(directory)
    ) { port in
      let streamed = try await Self.post(port: port, path: "/api/v1/upload/file", body: broken)
      let collected = try await Self.post(
        port: port, path: "/api/v1/upload/collected", body: broken)
      #expect(streamed.status != 200)
      #expect(streamed.status == collected.status)
      #expect(streamed.body == collected.body)
    }
    #expect(contents(of: directory).isEmpty)
  }
}

/// What a handler saw, from whichever task ran it.
private actor Seen {
  private(set) var fileBytes: Data?
  private(set) var bodyWasCollected: Bool?
  private(set) var note: String?
  private(set) var path: String?

  func record(fileBytes: Data?, bodyWasCollected: Bool, note: String?) {
    self.fileBytes = fileBytes
    self.bodyWasCollected = bodyWasCollected
    self.note = note
  }

  func record(path: String) { self.path = path }
}
