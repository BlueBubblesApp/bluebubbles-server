//  GenmojiInterface+Serialization
//  The Genmoji routes' wire shapes.
//
//  Here rather than in the handlers so the app and the tests reach the projection the routes
//  send, and so a handler stays parse, call, serialize. Each answer is a `ResponseShape`
//  (`GenmojiResponses.swift` in BBRouteContract): the type is both the payload and the schema
//  the document declares.

import BBCore
import BBGenmoji
import BBRouteContract
import Foundation

extension GenmojiInterface {

  /// `GET genmoji/status`.
  ///
  /// `reason` is a stable word a client can branch on; `detail` is the sentence for the
  /// person, null when generation is available. Both say the same thing in two registers.
  /// `method` says how a Genmoji would be made, null when one cannot be.
  package static func serialize(_ support: GenmojiSupport) -> GenmojiStatusResponse {
    GenmojiStatusResponse(
      available: support.isAvailable,
      reason: support.reason,
      detail: support.refusal,
      method: support.method?.rawValue,
      maximumDescriptionLength: maximumDescriptionLength,
      minimumMacos:
        "\(GenmojiSupport.minimumRelease.major).\(GenmojiSupport.minimumRelease.minor)",
      withdrawnFromMacos: "\(GenmojiSupport.withdrawnFrom)")
  }

  /// `POST genmoji`.
  ///
  /// `data` carries the PNG inline, base64, because the client's next step is to SHOW it to
  /// the person; `file_path` is the same bytes in the upload store, which the send routes
  /// take as `filePath`, so sending the one they pick costs no second upload.
  package static func serialize(_ created: Created) -> GenmojiCreatedResponse {
    GenmojiCreatedResponse(
      description: created.description,
      images: created.images.map { staged in
        GenmojiStagedImageResponse(
          filePath: staged.filePath, contentType: "image/png", width: staged.image.width,
          height: staged.image.height, byteCount: staged.image.png.count,
          data: staged.image.png.base64EncodedString())
      })
  }

}
