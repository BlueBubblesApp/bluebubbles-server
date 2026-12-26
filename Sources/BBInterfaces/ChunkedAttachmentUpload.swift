//  ChunkedAttachmentUpload
//  A large file sent a slice at a time: storing each slice, and sending the file the last
//  request completes.
//
//  One send spread over many requests, identified across them by its transfer id
//  (`attachmentGuid`). Each slice is stored under its index in `UploadStore`, in any order,
//  and only the request carrying a truthy `isComplete` joins them and sends: never the last
//  index, because a client uploading slices in parallel sends that one before the others
//  have landed.
//
//  The slices are deleted after the send and ONLY after it: a final request whose send
//  failed leaves every slice in place, so retrying it finds the transfer whole. A transfer
//  past the store's ceiling is the other way they go (`UploadStore.storeChunk`).
//
//  Who claims the transfer id against a duplicate send is the route's (`SendCache`, in the
//  handlers), around `send(_:through:)`: a claim is per request, and this is the operation.

import BBCore
import BBMedia
import BBRouteContract
import Foundation

package struct ChunkedAttachmentUpload: Sendable {

  /// A slice's bytes: in memory, or already on disk where the request body was written as
  /// it arrived, in which case it is moved rather than written a second time.
  package enum Bytes: Sendable, Equatable {
    case data(Data)
    case file(URL, byteCount: Int)

    var isEmpty: Bool {
      switch self {
      case .data(let data): data.isEmpty
      case .file(_, let byteCount): byteCount == 0
      }
    }
  }

  /// One request of a transfer, read and validated; see `init(v1:bytes:)`.
  package struct Chunk: Sendable {
    package let transferID: String
    /// The name the joined file is given, which is the name a recipient sees.
    package let name: String
    package let index: Int
    package let total: Int
    package let bytes: Bytes
    /// The request's fields, for what only the completing request reads: `isComplete`,
    /// then the send's own fields. The route claims its send under them too, so a retried
    /// final request is matched to the send it repeats.
    package let values: RequestValues
  }

  /// What storing a slice answers.
  package struct Receipt: Sendable, Equatable {
    package let transferID: String
    package let index: Int
    package let total: Int
    /// Whether this request completes the transfer and the file should now be sent.
    package let isComplete: Bool

    package var remaining: Int { total - index - 1 }
  }

  private let uploads: UploadStore

  package init(uploads: UploadStore) {
    self.uploads = uploads
  }

  /// Stores `chunk` under its index, replacing an earlier copy of the same slice, and says
  /// whether its request completes the transfer.
  ///
  /// `isComplete` is read after the slice is stored, which is the order the route has
  /// always taken: a malformed flag on a slice that was otherwise fine leaves the slice.
  ///
  /// - Throws: `UploadError.transferTooLarge` past the store's ceiling, after deleting the
  ///   transfer's slices.
  package func receive(_ chunk: Chunk) throws -> Receipt {
    switch chunk.bytes {
    case .data(let data):
      try uploads.storeChunk(data, transfer: chunk.transferID, index: chunk.index)
    case .file(let url, _):
      try uploads.storeChunk(movingFileAt: url, transfer: chunk.transferID, index: chunk.index)
    }
    return Receipt(
      transferID: chunk.transferID, index: chunk.index, total: chunk.total,
      isComplete: try chunk.values.read(MessageSendAttachmentChunkInput.isComplete) ?? false)
  }

  /// Joins the transfer `chunk` completes and sends it to the chat its request names.
  ///
  /// The chat is required here and not before, on the request that sends, because that is
  /// the only request that has to name one. The slices are discarded once the send has
  /// worked, and kept when anything before that throws, so a retry of this request finds
  /// the transfer whole. The joined file is discarded however the send ends: a retry joins
  /// the slices again, and nothing else can name it (`UploadStore.discard(_:)`).
  ///
  /// - Throws: `InterfaceError.invalidRequest` without `chatGuid`;
  ///   `UploadError.missingChunks` when the store holds fewer than `total` slices; whatever
  ///   the send throws.
  package func send(
    _ chunk: Chunk, through sender: MessageSender
  ) async throws -> MessageSender.SendOutcome {
    let chatGUID = try chunk.values.require(MessageSendAttachmentChunkInput.chatGuid)
    let path = try uploads.assembleChunks(
      transfer: chunk.transferID, expecting: chunk.total, named: chunk.name)
    defer { uploads.discard(path) }
    let sent = try await sender.sendAttachment(
      try MessageSender.SendAttachmentRequest.chunk(
        v1: chunk.values, chatGUID: chatGUID, filePath: path, transferID: chunk.transferID))
    uploads.discardChunks(transfer: chunk.transferID)
    return sent
  }
}
