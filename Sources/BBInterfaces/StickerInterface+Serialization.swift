//  StickerInterface+Serialization
//  The sticker routes' wire shapes, projected from the store's rows.
//
//  Here rather than in the handlers so the app and the tests reach the projection the routes
//  send, and so a handler stays parse, call, serialize. The shapes are `StickerResponses`.

import BBCore
import BBIMessage
import BBPrivateAPIContract
import BBRouteContract
import Foundation

extension StickerInterface {

  /// What `sticker.save` answers when the store took the sticker and cannot be read back:
  /// the second of the route's two declared shapes (`ResponseDeclaration.stickerSave`).
  package static func serialize(_ saved: SavedSticker) -> StickerSavedUnreadableResponse {
    StickerSavedUnreadableResponse(externalURI: saved.externalURI, byteCount: saved.byteCount)
  }

  /// What `sticker.delete` answers.
  package static func serialize(_ deleted: Deleted) -> StickerDeletedResponse {
    StickerDeletedResponse(
      identifier: deleted.identifier, shelf: deleted.shelf.rawValue,
      removedIdentifiers: deleted.removedIdentifiers)
  }

  /// One sticker, as every sticker route reports one: the list, the detail read and the save.
  package static func serialize(_ sticker: StickerRow) -> StickerResponse {
    StickerResponse(
      identifier: sticker.identifier,
      shelf: sticker.shelf.rawValue,
      externalURI: sticker.externalURI,
      // What the URI's first path component says this is: `emoji`, `memoji` or `user`.
      // Derived here rather than left to every client to parse the URI itself.
      kind: Self.kind(of: sticker.externalURI),
      name: sticker.name,
      accessibilityName: sticker.accessibilityName,
      searchText: sticker.searchText,
      byteCount: sticker.byteCount,
      effect: sticker.effect,
      createdAt: Self.milliseconds(sticker.createdAt),
      lastUsedAt: Self.milliseconds(sticker.lastUsedAt),
      libraryIndex: sticker.libraryIndex,
      attributionName: sticker.attributionName,
      attributionBundleID: sticker.attributionBundleID,
      representations: sticker.representations.map(Self.serialize))
  }

  package static func serialize(_ representation: StickerRepresentationRow)
    -> StickerRepresentationResponse
  {
    StickerRepresentationResponse(
      identifier: representation.identifier,
      role: representation.role,
      uti: representation.uti,
      mimeType: FileTypes.mimeType(forIdentifier: representation.uti),
      width: representation.width,
      height: representation.height,
      byteCount: representation.byteCount,
      isPreferred: representation.isPreferred)
  }

  /// `sticker:///memoji/cow/…` → `memoji`. `unknown` for a URI in a shape this does not
  /// recognize, which is the honest answer for a scheme Apple adds later.
  package static func kind(of externalURI: String) -> String {
    guard let components = URL(string: externalURI)?.pathComponents else { return "unknown" }
    let named = components.first { $0 != "/" && !$0.isEmpty }
    switch named {
    case "emoji", "memoji", "user": return named ?? "unknown"
    default: return named?.isEmpty == false ? "unknown" : "unknown"
    }
  }

  fileprivate static func milliseconds(_ date: Date?) -> Int? {
    date.map { Int($0.epochMilliseconds) }
  }
}
