//  UploadedFileBodyTests
//  The file routes read what clients actually send.
//
//  The recorded `POST /message/attachment` fixture is a multipart form: `chatGuid`,
//  `tempGuid`, `name`, `method` and an `attachment` part, captured from the reference. The
//  send routes are deny-listed from replay (the harness would send a real message), so this
//  is where that recording is held against the parser: the form it carries must come out as
//  the fields the handler reads and a file on disk. Without this the handler could go back
//  to reading a JSON path and nothing in CI would notice, which is how it got that way.

import BBAppStore
import BBCore
import BBHTTPAPI
import BBInterfaces
import BBMedia
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBHandlers

@Suite("Uploaded file bodies")
struct UploadedFileBodyTests {

  private func store() -> UploadStore {
    UploadStore(
      directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("bb-uploaded-file-body-\(UUID().uuidString)")
    )
  }

  /// The recorded request, exactly as the reference received it.
  private func recordedAttachmentForm() throws -> (contentType: String, body: Data) {
    let url = Repository.url("Fixtures/http/post_api_v1_message_attachment-5baa61-200.json")
    let fixture = try JSONValue.parse(try Data(contentsOf: url))
    let request = try #require(fixture["request"])
    let headers = try #require(request["headers"])
    let contentType = try #require(headers["content-type"]?.stringValue)
    let body = try #require(request["body"]?["value"]?.stringValue)
    return (contentType, Data(body.utf8))
  }

  @Test("The recorded attachment form parses into the handler's fields and a file")
  func recordedForm() throws {
    let (contentType, body) = try recordedAttachmentForm()
    let form = try MultipartForm.parse(body: body, contentType: contentType)
    let parsed = try UploadedFileBody.parse(form: form, filePart: "attachment", uploads: store())

    #expect(parsed.values.string("chatGuid") == "any;-;person@example.com")
    #expect(parsed.values.string("name") == "fixture.png")
    #expect(parsed.values.string("method") != nil)
    #expect(parsed.values.string("tempGuid")?.hasPrefix("fixture-") == true)
    // Written under EXACTLY the `name` the client gave, which is what the recipient sees;
    // uniqueness is the directory's job.
    #expect((parsed.path as NSString).lastPathComponent == "fixture.png")
    #expect(FileManager.default.fileExists(atPath: parsed.path))
  }

  @Test("A multipart request is parsed from its Content-Type, not from the route")
  func multipartRequest() throws {
    let boundary = "bb-test-boundary"
    var body = ""
    for (name, value) in [
      ("chatGuid", "any;-;person@example.com"), ("partIndex", "2"),
      ("isAudioMessage", "true"), ("xScalar", "0.25"),
    ] {
      body +=
        "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n"
    }
    body +=
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"attachment\"; "
      + "filename=\"sticker.png\"\r\nContent-Type: image/png\r\n\r\nPNGBYTES\r\n--\(boundary)--\r\n"
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
      body: Data(body.utf8)
    )

    let parsed = try UploadedFileBody.parse(request, filePart: "attachment", uploads: store())
    #expect(parsed.values.string("chatGuid") == "any;-;person@example.com")
    // Form fields are strings; the typed reads coerce them the way the reference does.
    #expect(parsed.values.int("partIndex") == 2)
    #expect(parsed.values.bool("isAudioMessage") == true)
    #expect(parsed.values.double("xScalar") == 0.25)
    #expect((parsed.path as NSString).lastPathComponent == "sticker.png")
    #expect(try Data(contentsOf: URL(fileURLWithPath: parsed.path)) == Data("PNGBYTES".utf8))
  }

  @Test("A JSON body names a file this server already staged")
  func jsonRequest() throws {
    // The path a client gets back from `POST /attachment/upload`, handed straight back in.
    // Accepting ANY absolute path here is the arbitrary-file-read primitive
    // `UploadStore.confined` closes, so the path is one the store staged.
    let uploads = store()
    let staged = try uploads.write(Data("PNGBYTES".utf8), named: "already-there.png")
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "application/json"],
      body: Data(
        #"{"chatGuid":"any;-;person@example.com","path":"\#(staged)"}"#.utf8)
    )
    let parsed = try UploadedFileBody.parse(request, filePart: "attachment", uploads: uploads)
    #expect(parsed.path == UploadStore.canonical(staged))
    #expect(parsed.values.string("chatGuid") == "any;-;person@example.com")
  }

  @Test("A JSON body naming a file outside the upload store is refused")
  func jsonRequestOutsideTheStore() throws {
    // The whole point of the change. A caller holding the API password must not be able to
    // name `chat.db`, a keychain or an SSH key and have it sent to a chat of their choosing:
    // this process holds Full Disk Access, so the path decides what it can read.
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "application/json"],
      body: Data(
        #"{"chatGuid":"any;-;person@example.com","path":"/etc/passwd"}"#.utf8)
    )
    #expect(throws: (any Error).self) {
      _ = try UploadedFileBody.parse(request, filePart: "attachment", uploads: store())
    }
  }

  @Test("A form without the file part is refused")
  func missingFilePart() throws {
    let boundary = "bb-test-boundary"
    let body =
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"chatGuid\"\r\n\r\nx\r\n--\(boundary)--\r\n"
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
      body: Data(body.utf8)
    )
    #expect(throws: BadRequest.self) {
      try UploadedFileBody.parse(request, filePart: "attachment", uploads: store())
    }
  }

  /// The group icon route passes the reference's one sentence for every way of not carrying
  /// an icon ("Icon not provided or was empty!"), including a zero-byte part, which the
  /// reference refuses by its `size === 0` check.
  @Test("A route's own refusal covers no part, an empty part, an empty body and no path")
  func missingFileRefusal() throws {
    let boundary = "bb-test-boundary"
    func form(_ parts: String) -> APIRequestContext {
      APIRequestContext(
        method: .post, path: "/api/v1/chat/any;+;chat000000000000000001/icon",
        headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
        body: Data((parts + "--\(boundary)--\r\n").utf8))
    }
    let emptyIcon =
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"icon\"; "
      + "filename=\"icon.png\"\r\nContent-Type: image/png\r\n\r\n\r\n"
    let noIcon = "--\(boundary)\r\nContent-Disposition: form-data; name=\"x\"\r\n\r\ny\r\n"
    let emptyBody = APIRequestContext(
      method: .post, path: "/",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"], body: Data())
    let noPath = APIRequestContext(
      method: .post, path: "/", headers: ["Content-Type": "application/json"],
      body: Data("{}".utf8))

    for request in [form(emptyIcon), form(noIcon), emptyBody, noPath] {
      do {
        _ = try UploadedFileBody.parse(
          request, filePart: "icon", uploads: store(), nameField: nil,
          missingFile: ReferenceMessages.chatIconNotProvided)
        Issue.record("expected a refusal")
      } catch let refusal as any HTTPError {
        #expect(refusal.errorMessage == "Icon not provided or was empty!")
      }
    }
  }

  /// Without a route's own sentence, a zero-byte part is still accepted: only the routes
  /// whose reference refuses one say so.
  @Test("Without a route's refusal an empty file part is still accepted")
  func emptyPartWithoutRefusal() throws {
    let boundary = "bb-test-boundary"
    let body =
      "--\(boundary)\r\nContent-Disposition: form-data; name=\"attachment\"; "
      + "filename=\"empty.txt\"\r\n\r\n\r\n--\(boundary)--\r\n"
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"],
      body: Data(body.utf8))
    let parsed = try UploadedFileBody.parse(request, filePart: "attachment", uploads: store())
    #expect((parsed.path as NSString).lastPathComponent == "empty.txt")
  }

  // MARK: - What a send leaves behind

  private struct SendFailed: Error {}

  private func formRequest(in uploads: UploadStore) throws -> UploadedFileBody {
    let (contentType, body) = try recordedAttachmentForm()
    let form = try MultipartForm.parse(body: body, contentType: contentType)
    return try UploadedFileBody.parse(form: form, filePart: "attachment", uploads: uploads)
  }

  /// A file that came in the form is the send's alone: a retry uploads it again, and
  /// Messages sends from its own copy. So it is deleted however the send ends.
  @Test("A file that arrived in the form is deleted once the send ends, sent or failed")
  func formFileIsDiscarded() async throws {
    let uploads = store()
    defer { try? FileManager.default.removeItem(at: uploads.directory) }

    let sent = try formRequest(in: uploads)
    #expect(sent.arrivedWithRequest)
    let answer = try await sent.sending(from: uploads) {
      #expect(FileManager.default.fileExists(atPath: sent.path), "deleted before the send")
      return "sent"
    }
    #expect(answer == "sent")
    #expect(!FileManager.default.fileExists(atPath: sent.path))

    let failed = try formRequest(in: uploads)
    await #expect(throws: SendFailed.self) {
      try await failed.sending(from: uploads) { () async throws -> Void in throw SendFailed() }
    }
    #expect(!FileManager.default.fileExists(atPath: failed.path))
  }

  /// A file `POST /attachment/upload` staged is one the client holds a path to and may send
  /// again, so a send of it leaves it for the sweep.
  @Test("A file named by a JSON path is kept after the send")
  func stagedFileIsKept() async throws {
    let uploads = store()
    defer { try? FileManager.default.removeItem(at: uploads.directory) }
    let staged = try uploads.stage(Data("PNGBYTES".utf8), named: "already-there.png")
    let request = APIRequestContext(
      method: .post, path: "/api/v1/message/attachment",
      headers: ["Content-Type": "application/json"],
      body: Data(#"{"chatGuid":"any;-;person@example.com","path":"\#(staged)"}"#.utf8))
    let parsed = try UploadedFileBody.parse(request, filePart: "attachment", uploads: uploads)
    #expect(!parsed.arrivedWithRequest)

    _ = try await parsed.sending(from: uploads) { "sent" }
    #expect(FileManager.default.fileExists(atPath: staged))
  }
}
