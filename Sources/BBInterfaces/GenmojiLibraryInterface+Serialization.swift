//  GenmojiLibraryInterface+Serialization
//  The Genmoji library routes' wire shapes.
//
//  Each answer is a `ResponseShape` (`GenmojiResponses.swift` in BBRouteContract), built here
//  from the library's values: the type is both the payload and the schema the document
//  declares, so the two cannot disagree. A listed Genmoji carries no bytes: the images are
//  their own requests, by identifier, so a client that already holds one never downloads it
//  again.

import BBCore
import BBIMessage
import BBRouteContract
import Foundation

extension GenmojiLibraryInterface {

  /// One entry of `GET genmoji/library`.
  package static func serialize(_ genmoji: GenmojiRow) -> GenmojiLibraryRowResponse {
    GenmojiLibraryRowResponse(
      identifier: genmoji.identifier,
      description: genmoji.description,
      language: genmoji.languageIdentifier,
      createdAt: genmoji.createdAt.map { Int($0.epochMilliseconds) },
      lastUsedAt: genmoji.lastUsedAt.map { Int($0.epochMilliseconds) },
      // Saved first, the shelf that syncs, so the order says something rather than nothing.
      shelves: StickerShelf.allCases.reversed().filter(genmoji.shelves.contains).map(\.rawValue),
      stickerIdentifiers: genmoji.stickerIdentifiers,
      sizes: Array(Set(genmoji.renditions.map(\.width))).sorted())
  }

  /// `DELETE genmoji/library/:id`.
  package static func serialize(_ deleted: Deleted) -> GenmojiDeletedResponse {
    GenmojiDeletedResponse(
      identifier: deleted.identifier, stickerIdentifiers: deleted.stickerIdentifiers)
  }

  /// One image, inline, for the batch route.
  package static func serialize(_ image: Image) -> GenmojiLibraryImageResponse {
    GenmojiLibraryImageResponse(
      identifier: image.identifier, contentType: image.contentType, width: image.width,
      height: image.height, byteCount: image.data.count,
      data: image.data.base64EncodedString())
  }

  /// `POST genmoji/library/images`.
  package static func serialize(_ batch: Batch) -> GenmojiLibraryImagesResponse {
    GenmojiLibraryImagesResponse(images: batch.images.map(serialize), missing: batch.missing)
  }

}
