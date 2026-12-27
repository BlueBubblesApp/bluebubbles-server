//  UploadHandlers
//  Attachment upload: whole-file and chunked.
//
//  Both land the bytes in `UploadStore`. The whole-file route hands back a path and sending
//  is a separate call, which keeps a large file out of the send timeout and lets a client
//  retry the send without re-uploading. The chunked route sends the file itself, on the
//  request that completes it.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum UploadHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & UploadStoring & SendDeduplicating
  ) {
    registry.register(.attachmentUpload) { request in
      let form = try uploadForm(request)
      guard let file = form.parts.first(where: { $0.filename != nil }) else {
        throw BadRequest("no file part in the form")
      }
      // The part's own filename, and only that: the reference names the copy after
      // `attachment.name`, which koa-body 4's formidable sets from the part's `filename`, and
      // reads no `name` field on this route.
      let staged = try context.uploads.stage(file, named: file.filename ?? "attachment")

      // `{ path }` and nothing else, with `path` in the reference's `<uuid>/<file>` form. This
      // Mac's absolute path, or a `name` and `size` beside it, would be drift that nothing
      // reads and no `acceptedDifferences` entry declares.
      // `UploadStore.confined` resolves the relative form back when a send names it.
      return .data(.object(["path": .string(context.uploads.clientPath(of: staged))]))
    }

    /// A large file sent a slice at a time: `POST /message/attachment/chunk`, a multipart
    /// form per slice. What each request means is `ChunkedAttachmentUpload`; this reads the
    /// form, stores the slice, and on the completing request claims and sends.
    ///
    /// Not a JSON body (base64 chunk data, a name and an index): no such request can reach
    /// this route, because the validation layer applies the reference's rule set, which
    /// requires `name`, `chunkIndex` and `totalChunks`, and nothing sends that shape.
    registry.register(.messageSendAttachmentChunk) { request in
      let (values, bytes) = try chunkRequest(request)
      let chunk = try ChunkedAttachmentUpload.Chunk(v1: values, bytes: bytes)
      let receipt = try context.chunkedUploads.receive(chunk)
      guard receipt.isComplete else {
        return .data(
          ChunkedAttachmentUpload.serialize(receipt),
          message: ChunkedAttachmentUpload.message(for: receipt))
      }

      // Keyed by the TRANSFER, which is what the reference claims here (it adds
      // `attachmentGuid`, not `tempGuid`): the transfer id is the only thing that identifies
      // the send across its requests. Claimed on the FINAL request, where the send happens:
      // the others are stores, and refusing a re-sent slice would break a client retrying
      // one.
      //
      // The message, and only the message, with no error check: the reference's chunk route
      // answers exactly as its attachment route does, which is 200 whatever the row's `error`
      // says.
      //
      // The one route that reads the database on only some of its requests, so it declares no
      // `.chatDatabase` and asks here: a slice is stored without one, and only the final
      // request, which sends, needs it.
      let interfaces = try await context.requireInterfaces()
      return try await WriteHandlers.send(
        claiming: SendClaim(chunk.transferID, for: request, fields: chunk.values), on: context,
        interfaces: interfaces, reply: .message
      ) {
        try await context.chunkedUploads.send(chunk, through: interfaces.sender)
      }
    }
  }

  /// The form `POST /attachment/upload` carries, with this route's refusals for a request
  /// that is not one, in the order they have always come: no body, no Content-Type, and a
  /// body that is not a multipart form.
  static func uploadForm(_ request: APIRequestContext) throws -> MultipartForm {
    if let form = try request.multipartForm() { return form }
    guard let body = request.body, !body.isEmpty else {
      throw BadRequest("the request body is empty")
    }
    guard let contentType = request.header("content-type") else {
      throw BadRequest("a Content-Type header is required")
    }
    return try MultipartForm.parse(body: body, contentType: contentType)
  }

  /// The form's text fields as values, and the `chunk` part's bytes if it has one.
  ///
  /// A body that is not a multipart form has no `chunk`, which is the reference's answer for
  /// it too: only a form carries a file part, and it refuses with "Chunk not provided or was
  /// empty!".
  static func chunkRequest(
    _ request: APIRequestContext
  ) throws -> (RequestValues, ChunkedAttachmentUpload.Bytes?) {
    guard let form = try request.multipartForm() else {
      return (try request.values(), nil)
    }
    return (RequestValues(form: form), form["chunk"].map(ChunkedAttachmentUpload.Bytes.init))
  }
}

extension ChunkedAttachmentUpload.Bytes {
  /// A form part's bytes, where the body reader left them: in memory, or on disk as written
  /// while the request arrived.
  init(_ part: MultipartForm.Part) {
    switch part.content {
    case .memory(let data): self = .data(data)
    case .file(let url, let byteCount): self = .file(url, byteCount: byteCount)
    }
  }
}
