//  StickerHandlers
//  This Mac's sticker library: listing it, downloading from it, adding to it, removing
//  from it.
//
//  Every route is one `StickerInterface` call. The three reads need no Private API, so they
//  work on a Mac with no helper; the two writes need the helper, because the store's
//  container is entitled to `com.apple.stickersd.group` and this server is not, and
//  `stickersd` removes rows only for a process holding Messages' entitlement.
//
//  A Mac with no store at all is not an error: the listing answers with an empty list and a
//  `metadata.reason` saying why, rather than a 500 that a client cannot tell from a broken
//  server. See `StickerInterface+Library` and `docs/STICKER_LIBRARY.md`.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum StickerHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some StickerLibraryProviding & UploadStoring
  ) {

    /// The library, newest first.
    ///
    /// `?source=` selects a shelf: `saved`, `recent`, or `all`, which is the default
    /// because a client showing the user "my stickers" wants the whole picker rather than
    /// half of it. Every row says which shelf it came from, so one request is enough to
    /// render both sections. No bytes here; `:id/image` is the download.
    registry.register(.stickerList) { request in
      let shelves = try StickerInterface.shelves(v1: try request.read(StickerListInput.source))
      let page = Page(
        limit: try request.read(StickerListInput.limit),
        offset: try request.read(StickerListInput.offset), defaultLimit: 100)
      switch try await context.stickerInterface().library(
        shelves: shelves, limit: page.limit, offset: page.offset)
      {
      case .unavailable(let reason):
        return .encodedList(
          [StickerResponse](), metadata: .object(["count": .int(0), "reason": .string(reason)]))
      case .page(let library):
        // Both shelf totals, whatever `?source=` asked for.
        return .page(
          library.stickers.map(StickerInterface.serialize), page, total: library.total,
          extra: ["saved": .int(library.saved), "recent": .int(library.recent)])
      }
    }

    /// One sticker's metadata, including every representation it has.
    registry.register(.stickerDetail) { request in
      let sticker = try await context.stickerInterface().sticker(
        identifier: try request.requirePathParameter("id"))
      return .encoded(StickerInterface.serialize(sticker))
    }

    /// The image itself, at the size a client will draw it and in a form it can decode.
    ///
    /// `?size=` is the longest edge wanted (1 to 1024): it picks the smallest stored rendition
    /// at least that large and scales it down, never up. `?role=` picks a rendition by name
    /// instead: `still` for the full-size one, `keyboard` for the picker thumbnail, or the
    /// store's own role string; a role this sticker does not have falls back rather than
    /// 404ing, because "no thumbnail" is not "no sticker". With neither, the preferred
    /// rendition, which is the full-size image.
    ///
    /// `?format=` is `compatible` (the default: HEIC becomes PNG, or GIF for an animation) or
    /// `original` (the chosen rendition's stored bytes). Sent with an immutable `ETag`, so a
    /// client holding a current copy is answered 304 from the metadata alone.
    registry.register(.stickerImage) { request in
      let identifier = try request.requirePathParameter("id")
      let format =
        try request.read(StickerImageInput.format).flatMap(
          StickerInterface.ImageFormat.init(rawValue:)) ?? .compatible
      let size = try StickerInterface.validated(
        imageSize: request.read(StickerImageInput.size))
      let ifNoneMatch = request.header("If-None-Match")
      let answer = try await context.stickerInterface().image(
        identifier: identifier,
        role: StickerInterface.role(v1: try request.read(StickerImageInput.role)),
        size: size, format: format,
        isCurrent: { CacheValidation.immutable($0).isSatisfied(byIfNoneMatch: ifNoneMatch) })
      switch answer {
      case .current(let tag):
        return .notModified(.immutable(tag))
      case .image(let image, let tag):
        return .cached(.bytes(image.data, contentType: image.contentType), .immutable(tag))
      }
    }

    /// Puts a sticker on this Mac.
    ///
    /// Multipart, the same form as the attachment routes: the image under `attachment`,
    /// everything else as string fields. A JSON `filePath` naming a file an earlier
    /// `attachment/upload` staged is accepted too.
    ///
    /// It lands in RECENTS, not in the saved drawer, and the response says so in
    /// `shelf`. That is not a shortcut: donating to recents is the only write into the
    /// store Messages exposes, and creating a saved sticker is a Stickers-extension UI flow
    /// with no API behind it. `docs/STICKER_LIBRARY.md` has the measurements.
    registry.register(.stickerSave) { request in
      try await save(request, context: context)
    }

    /// Takes a sticker out of this Mac's library, by the identifier the read routes report.
    ///
    /// A saved sticker takes its recent copies with it and leaves every device on the iCloud
    /// account; a recent goes alone. `removed_identifiers` lists every store row that went.
    registry.register(.stickerDelete) { request in
      let deleted = try await context.stickerInterface().delete(
        identifier: try request.requirePathParameter("id"))
      return .encoded(StickerInterface.serialize(deleted))
    }
  }

  private static func save(
    _ request: APIRequestContext,
    context: some StickerLibraryProviding & UploadStoring
  ) async throws -> RouteResult {
    // `nameField: nil`: on every other file route `name` renames the staged file,
    // because there it means "what the recipient sees". Here it is the STICKER's name,
    // so the file keeps its own filename and, importantly, its extension.
    let body = try UploadedFileBody.parse(
      request, filePart: "attachment", uploads: context.uploads, nameField: nil
    )
    // Staged into Messages' container by the interface, as a sticker send is, and read
    // back from the store so the identifier answered is one the read routes accept.
    let result = try await body.sending(from: context.uploads) {
      try await context.stickerInterface().add(
        filePath: body.path,
        name: try body.values.read(StickerSaveInput.name),
        accessibilityName: try body.values.read(StickerSaveInput.accessibilityName)
      )
    }
    switch result {
    case .listed(let sticker):
      return .encoded(StickerInterface.serialize(sticker))
    case .unlisted(let saved):
      // Reported rather than 500'd, and without an `identifier`.
      return .encoded(
        StickerInterface.serialize(saved),
        metadata: .object([
          "reason": .string(StickerInterface.unreadableAfterAddSentence)
        ]))
    }
  }
}
