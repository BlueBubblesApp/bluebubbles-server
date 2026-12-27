//  StickerInterface+Library
//  Reading this Mac's sticker library: a page of it, one sticker, one sticker's image, and a
//  saved sticker read back.
//
//  The reads go straight to `stickers.stickerdb` and need no helper, so they work on a Mac
//  with none. The store is held here and handed to nothing else: a caller that held it read
//  rows and decided paging, shelf totals and renditions for itself, where neither the app nor
//  a test could reach the decision without HTTP.
//
//  A Mac with no store is not an error. `stickers.stickerdb` does not exist until the user has
//  had a sticker, and a server without Full Disk Access cannot read the container it lives in;
//  a listing answers both with an empty page and `absentSentence`, and a lookup with a 404
//  carrying it, rather than a 500 a client cannot tell from a broken server. See
//  `docs/STICKER_LIBRARY.md`.

import BBCore
import BBIMessage
import BBPrivateAPIContract
import BBSerialization
import Foundation

extension StickerInterface {

  // MARK: - Reading the request

  /// `?source=saved|recent|all` as shelves, every shelf when absent.
  ///
  /// Comma-separated is accepted, so `saved,recent` means the same as `all` and a client
  /// building the parameter from a set of toggles does not have to special-case it. A name
  /// that is not a shelf is refused rather than read as `all`: a client asking for one shelf
  /// and handed both cannot tell.
  package static func shelves(v1 raw: String?) throws -> Set<StickerShelf> {
    guard let raw = raw?.lowercased(), !raw.isEmpty, raw != "all" else {
      return Set(StickerShelf.allCases)
    }
    let wanted = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    return Set(
      try wanted.map { name -> StickerShelf in
        guard let shelf = StickerShelf(rawValue: name) else {
          throw InterfaceError.invalidRequest(
            "`source` must be `saved`, `recent` or `all`; not `\(name)`")
        }
        return shelf
      })
  }

  /// `?role=` as a store role string, nil when absent.
  ///
  /// The shorthands exist because the real values are long reverse-DNS strings a client
  /// should not have to hard-code: `still` (or `full`) and `keyboard` (or `thumbnail`,
  /// `preview`) map onto them. Anything else is taken as the store's own role string.
  package static func role(v1 raw: String?) -> String? {
    guard let raw, !raw.isEmpty else { return nil }
    switch raw.lowercased() {
    case "still", "full": return StickerRepresentationRow.stillRole
    case "keyboard", "thumbnail", "preview": return StickerRepresentationRow.keyboardRole
    default: return raw
    }
  }

  // MARK: - Listing

  /// A page of the library.
  package struct LibraryPage: Sendable {
    /// The page, newest first.
    package let stickers: [StickerRow]
    /// How many stickers the asked shelves hold across every page.
    package let total: Int
    /// Each shelf's size, whichever shelves were asked for, so a client rendering one
    /// section knows whether the other has anything in it.
    package let saved: Int
    package let recent: Int
  }

  /// What a listing answers.
  package enum Library: Sendable {
    /// There is no store to read; `reason` says why, for `metadata.reason`.
    case unavailable(reason: String)
    case page(LibraryPage)
  }

  /// The stickers on `shelves`, newest first, a page at a time. Metadata only: the store
  /// keeps each image inline, and a page of six is already two megabytes of base64, so the
  /// bytes are `image(identifier:role:size:format:isCurrent:)`.
  package func library(
    shelves: Set<StickerShelf>, limit: Int, offset: Int
  ) async throws -> Library {
    try await subscription.require(.stickers)
    guard let repository else { return .unavailable(reason: Self.absentSentence) }
    let stickers = try await repository.stickers(shelves: shelves, limit: limit, offset: offset)
    let counts = try await repository.counts()
    return .page(
      LibraryPage(
        stickers: stickers,
        total: shelves.reduce(0) { $0 + (counts[$1] ?? 0) },
        saved: counts[.saved] ?? 0,
        recent: counts[.recent] ?? 0))
  }

  // MARK: - One sticker

  /// One sticker, with every representation it has.
  ///
  /// - Throws: `InterfaceError.notFound` when there is no store, or no such sticker.
  package func sticker(identifier: String) async throws -> StickerRow {
    try await subscription.require(.stickers)
    guard let repository else { throw InterfaceError.notFound(Self.absentSentence) }
    guard let sticker = try await repository.sticker(identifier: identifier) else {
      throw InterfaceError.notFound("this Mac has no sticker with identifier \(identifier)")
    }
    return sticker
  }

  /// What an image request answers.
  package enum ImageAnswer: Sendable, Equatable {
    /// The caller already holds these bytes: `isCurrent` accepted `tag`. Nothing was read.
    case current(tag: String)
    /// The bytes, and the tag that names them.
    case image(Image, tag: String)
  }

  /// One sticker's image at the size a client will draw it, in a form it can decode, unless
  /// the copy the caller holds is current.
  ///
  /// Which rendition answers, and in what form, is decided from the metadata alone
  /// (`imageSelection(of:role:size:format:)`), and its tag names exactly those bytes, so a
  /// current copy is answered before any image is read or converted.
  ///
  /// - Parameter isCurrent: whether the caller already holds the bytes `tag` names; over
  ///   HTTP, whether the request's `If-None-Match` matches it.
  /// - Throws: `InterfaceError.notFound` when there is no store, no such sticker, or no
  ///   rendition the store can still produce.
  package func image(
    identifier: String, role: String?, size: Int?, format: ImageFormat,
    isCurrent: (_ tag: String) -> Bool
  ) async throws -> ImageAnswer {
    try await subscription.require(.stickers)
    guard let repository else { throw InterfaceError.notFound(Self.absentSentence) }
    guard let sticker = try await repository.sticker(identifier: identifier),
      let selection = Self.imageSelection(of: sticker, role: role, size: size, format: format)
    else {
      throw InterfaceError.notFound("this Mac has no sticker image for identifier \(identifier)")
    }
    if isCurrent(selection.tag) { return .current(tag: selection.tag) }
    guard let image = try await Self.image(for: selection, in: repository) else {
      throw InterfaceError.notFound("this Mac has no sticker image for identifier \(identifier)")
    }
    return .image(image, tag: selection.tag)
  }

  // MARK: - Adding

  /// What adding a sticker answers.
  package enum Added: Sendable {
    /// The store lists it: the row the read routes report, under the identifier they accept.
    case listed(StickerRow)
    /// The store took it and this server cannot read the store back (no Full Disk Access).
    /// What the donation reported, WITHOUT an identifier, because the only one available is
    /// not one the read routes accept; `unreadableAfterAddSentence` says why.
    case unlisted(SavedSticker)
  }

  package static let unreadableAfterAddSentence =
    "the sticker was added, but this server cannot read the sticker store to report its "
    + "identifier; check Full Disk Access"

  /// Donates the image at `filePath` to the store, where it lands in RECENTS, and reads the
  /// row back.
  ///
  /// Looked up by EXTERNAL URI rather than by the identifier the donation was given. The
  /// store does not file the row under that identifier: it mints its own and records the
  /// given one as the external URI, so answering with the donation's identifier hands a
  /// client an id that every read route 404s on.
  package func add(
    filePath: String, name: String?, accessibilityName: String?
  ) async throws -> Added {
    try await subscription.require(.stickers)
    let saved = try await save(
      filePath: filePath, name: name, accessibilityName: accessibilityName)
    if let repository, let sticker = try await repository.sticker(externalURI: saved.externalURI) {
      return .listed(sticker)
    }
    return .unlisted(saved)
  }
}
