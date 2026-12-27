//  UploadedFileBody
//  A request that carries a file, in either of the two shapes clients send one.
//
//  The reference's file routes read the file as a part of a `multipart/form-data` body, and
//  that is what the Flutter client builds: `FormData.fromMap` with the file under
//  `attachment` and every other field as a form STRING. The recorded fixture for
//  `POST /message/attachment` is exactly that form. `ReplayDenyListTests` keeps the send
//  routes out of fixture replay, so the parity harness cannot check this shape: the OpenAPI
//  document declares it, and this is what honors it.
//
//  Both shapes are accepted here, and the choice is the Content-Type's, not the route's:
//
//    - `multipart/form-data`: the file part lands in the upload store and the text parts
//      become the request's values. This is what clients send. On a route declared
//      `body: .file` the part is already on disk when this runs, written as it arrived, and
//      is moved into place; `APIRequestContext.multipartForm()` is the form either way.
//    - anything else: a JSON body naming a `filePath` (or `path`) already on this Mac;
//      what `POST /attachment/upload` answered with. Kept because staging a file first is
//      how a multipart message names its attachment parts, and a sticker or a single
//      attachment should be sendable from a staged file too.
//
//  Form fields are strings whatever the client meant, which is why `RequestValues` reads a
//  number or a boolean out of a string as readily as out of a JSON literal.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBMedia
import BBSerialization
import Foundation

struct UploadedFileBody {
  /// The text fields, or the JSON body.
  let values: RequestValues
  /// Where the file is on disk: the freshly written upload, or the path the JSON named (under
  /// the request's `name` when it gives one; see `UploadStore.renamed(_:to:)`).
  let path: String
  /// Whether the file arrived in this request's form, so nothing else can name it. A JSON
  /// `filePath` is a file the client staged and holds a path to.
  let arrivedWithRequest: Bool

  /// Runs a send of the file, then deletes the file if it arrived with this request,
  /// however the send ends. See `UploadStore.discard(_:)` for why that is safe and why a
  /// staged `filePath` is kept.
  func sending<Result>(
    from uploads: UploadStore, _ send: () async throws -> Result
  ) async throws -> Result {
    guard arrivedWithRequest else { return try await send() }
    defer { uploads.discard(path) }
    return try await send()
  }

  /// Reads the request in whichever shape it arrived.
  ///
  /// - Parameters:
  ///   - filePart: the form part the file travels under: `attachment` on the message
  ///     routes, `icon` on the group photo. The first part that carries a filename is
  ///     accepted when that name is absent, so a client that spelled it differently still
  ///     works.
  ///   - uploads: where a multipart file lands. A JSON path is used in place.
  ///   - missingFile: the route's own refusal for a request that carries no file, used for
  ///     every way of not carrying one: an empty body, no file part, a ZERO-BYTE file part,
  ///     and a JSON body with no path. Nil keeps the generic sentences, which say which of
  ///     those it was. A route whose reference has a sentence for this passes it: a client
  ///     that shows `error.message` has been showing that sentence.
  static func parse(
    _ request: APIRequestContext, filePart: String, uploads: UploadStore,
    nameField: String? = "name", missingFile: String? = nil
  ) throws -> UploadedFileBody {
    if let contentType = request.header("content-type"),
      contentType.lowercased().contains("multipart/form-data")
    {
      guard let form = try request.multipartForm() else {
        throw BadRequest(missingFile ?? "the request body is empty")
      }
      return try parse(
        form: form, filePart: filePart, uploads: uploads, nameField: nameField,
        missingFile: missingFile)
    }
    let values = try request.values()
    // CONFINED, not taken verbatim. See `UploadStore.confined(_:extraRoots:)` for what this
    // refuses and why doing so breaks no client.
    let named = try values.requireString("filePath", or: "path", message: missingFile)
    // The same rule as the form's: a `name` outranks the staged file's own.
    let path = try uploads.sendable(named, presentedAs: nameField.flatMap { values.string($0) })
    return UploadedFileBody(values: values, path: path, arrivedWithRequest: false)
  }

  /// The multipart half, separable so the recorded form can be replayed through it.
  static func parse(
    form: MultipartForm, filePart: String, uploads: UploadStore,
    nameField: String? = "name", missingFile: String? = nil
  ) throws -> UploadedFileBody {
    guard let file = form[filePart] ?? form.parts.first(where: { $0.filename != nil }),
      file.filename != nil || file.name == filePart
    else {
      throw BadRequest(missingFile ?? "no `\(filePart)` part in the form")
    }
    if let missingFile, file.isEmpty { throw BadRequest(missingFile) }
    // `name` is the reference's own field for what the recipient sees, and it outranks
    // the part's filename because the client sets both from the same value and a client
    // that sets only one sets `name`.
    //
    // `nameField` exists for the route where that is NOT true. The sticker-library save
    // takes a `name` meaning the STICKER's name (`STKSticker.name`, what the picker shows
    // which has nothing to do with what the file on disk is called). Passing nil there
    // keeps the part's own filename, and its extension with it.
    let fields = form.parts.filter { $0.filename == nil }
    let name =
      nameField.flatMap({ field in fields.first(where: { $0.name == field })?.text })
      ?? file.filename
      ?? filePart
    // Staged under that name, not `write`'s prefixed one: the filename travels to the
    // recipient, and "F72FD2F0-…-IMG_0001.jpg" is not what anyone sent.
    let path = try uploads.stage(file, named: name)

    return UploadedFileBody(values: RequestValues(form: form), path: path, arrivedWithRequest: true)
  }
}

extension UploadStore {
  /// Lands a form's file part in the store under `name`: moved when it was written to disk
  /// as it arrived, written when it is in memory. See `stage(movingFileAt:named:)`.
  func stage(_ part: MultipartForm.Part, named name: String) throws -> String {
    switch part.content {
    case .memory(let data): try stage(data, named: name)
    case .file(let url, _): try stage(movingFileAt: url, named: name)
    }
  }
}
