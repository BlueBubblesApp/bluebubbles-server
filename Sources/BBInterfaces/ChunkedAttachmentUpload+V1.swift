//  ChunkedAttachmentUpload+V1
//  `POST /message/attachment/chunk` as the reference's contract has it, read into a `Chunk`,
//  and the reply to a slice that does not complete its transfer.
//
//  Each request is a multipart form with the slice in a `chunk` part beside
//  `attachmentGuid`, `chunkIndex` and `totalChunks`; the request carrying a truthy
//  `isComplete` joins the slices into a file named `name` and sends it. The declarative rules
//  have already required every field read here, so the refusals below are the reference
//  validator's own two, in its order (the slice, then its index), and a guard for a rule set
//  that ever changes.

import BBCore
import BBRouteContract
import BBSerialization
import Foundation

extension ChunkedAttachmentUpload.Chunk {

  /// One request's fields and its slice.
  ///
  /// - Parameter bytes: the form's `chunk` part, nil when it has none. A body that is not a
  ///   form has none, and is refused with the same sentence as an empty one, which is the
  ///   reference's answer too.
  package init(v1 values: RequestValues, bytes: ChunkedAttachmentUpload.Bytes?) throws {
    guard let bytes, !bytes.isEmpty else {
      throw InterfaceError.invalidRequest(ReferenceMessages.chunkNotProvided)
    }
    let transferID = try values.require(MessageSendAttachmentChunkInput.attachmentGuid)
    let name = try values.require(MessageSendAttachmentChunkInput.name)
    let index = try Self.number(MessageSendAttachmentChunkInput.chunkIndex, in: values)
    let total = try Self.number(MessageSendAttachmentChunkInput.totalChunks, in: values)
    guard index >= 0, total > 0, index < total else {
      throw InterfaceError.invalidRequest(ReferenceMessages.chunkIndexOutOfRange)
    }
    self.init(
      transferID: transferID, name: name, index: index, total: total, bytes: bytes,
      values: values)
  }

  /// `chunkIndex` or `totalChunks` as the reference's message validator reads it:
  /// `parseInt(value, 10)` after the `numeric` rule has passed, so `"2.5"` is 2 there and is
  /// 2 here.
  ///
  /// The declared reading first, which keeps every whole number exact however large; then
  /// the same key as any finite number, truncated toward zero, for the fraction the rule
  /// passes and the whole-number reading does not.
  static func number(_ field: InputField<Int>, in values: RequestValues) throws -> Int {
    if let whole = try values.read(field) { return whole }
    if let decimal = values.double(field.name), decimal.isFinite,
      let truncated = Int(exactly: decimal.rounded(.towardZero))
    {
      return truncated
    }
    throw InterfaceError.invalidRequest("`\(field.name)` must be a number")
  }

  /// The same, by wire name, for a caller holding the recorded form rather than the route.
  static func number(_ name: String, in values: RequestValues) throws -> Int {
    try number(InputField.integer(name, .wholeJSON), in: values)
  }
}

extension ChunkedAttachmentUpload {

  /// The reply to a slice that does not complete its transfer: the reference's own keys.
  /// A key added here fails the parity diff exactly like a dropped one.
  package static func serialize(_ receipt: Receipt) -> JSONValue {
    .object([
      "attachmentGuid": .string(receipt.transferID),
      "chunkIndex": .int(receipt.index),
      "totalChunks": .int(receipt.total),
      "remainingChunks": .int(receipt.remaining),
    ])
  }

  /// The reference's message for that reply. The index counts to `total - 1`.
  package static func message(for receipt: Receipt) -> String {
    "Chunk \(receipt.index)/\(receipt.total - 1) uploaded successfully."
  }
}
