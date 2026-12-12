//  StickerInputs
//  What `/api/v2/sticker` reads: listing this Mac's sticker library, downloading from it,
//  adding to it and removing from it.

/// `GET sticker`.
package enum StickerListInput {
  package static let source = InputField.string("source", in: .query)
    .described(
      "Which shelf of the library to list. `all` is both, and is the default because a "
        + "client showing the user their stickers wants the whole picker. A "
        + "comma-separated pair (`saved,recent`) means the same as `all`. Every row says "
        + "which shelf it came from either way.",
      allowed: ["all", "saved", "recent"], default: "all")
  package static let limit = PagingInput.limit
  package static let offset = PagingInput.offset

  package static let input = RouteInput(Self.self, [source, limit, offset])
}

/// `GET sticker/:id/image`.
package enum StickerImageInput {
  package static let size = InputField.integer("size", .positive, in: .query)
    .described(
      "The longest edge wanted, in pixels, 1 to 1024: the size the client will draw. Picks "
        + "the smallest stored rendition at least this large and scales it down to it, so an "
        + "image is never enlarged past what is stored. Omitted serves the preferred "
        + "rendition, which is the full-size one, at its own size, except that an animation "
        + "is bounded at 512. The way to ask for a thumbnail: a rendition's role and size "
        + "are Apple's, and vary by sticker.")
  package static let role = InputField.string("role", in: .query)
    .described(
      "Picks a rendition by name instead: `still` is the full-size image and `keyboard` the "
        + "picker thumbnail; the store's own reverse-DNS role string is accepted too. With "
        + "`size`, that rendition is scaled to it. A role this sticker does not have falls "
        + "back to the choice `size` makes, or to the preferred rendition, rather than "
        + "404ing.",
      allowed: ["still", "keyboard"])
  package static let format = InputField.choice(
    "format", ["compatible", "original"],
    rejection: "`format` must be `compatible` or `original`", in: .query
  )
  .described(
    "`compatible` converts what not every client can decode, from what the bytes are: an "
      + "animation becomes `image/gif`, a still with transparency `image/png` and one "
      + "without `image/jpeg`, and a PNG, JPEG, GIF or WebP is sent as stored unless it "
      + "has to be scaled. `original` sends the chosen rendition's stored bytes untouched, "
      + "for sending the sticker on as it is; `size` still chooses the rendition.",
    default: "compatible")

  package static let input = RouteInput(Self.self, [size, role, format])
}

/// `POST sticker`. A file upload (`BodyDocumentation.form`), and these are its text fields.
package enum StickerSaveInput {
  package static let name = InputField.string("name")
    .described(
      "The sticker's own name. Messages leaves this empty for a sticker made on the Mac.")
  package static let accessibilityName = InputField.string("accessibilityName")
    .described(
      "What VoiceOver reads, and what the picker's search matches, for example `loudly "
        + "crying face`. Worth sending: the store has no other searchable text.")

  package static let input = RouteInput(
    Self.self,
    body: .form(
      FormDocumentation(
        "Puts a sticker in this Mac's own library, where Messages' picker reads it from. "
          + "Nothing here reaches a conversation. A JSON body naming a staged `filePath` is "
          + "accepted in place of the form; unlike the other file routes, `name` here is the "
          + "STICKER's name and does not rename the file.",
        files: [
          FilePart(
            "attachment",
            "The sticker image. PNG and HEIC are what Messages writes; the store reads the "
              + "type out of the bytes, so no type field is needed.")
        ],
        example: .obj([
          ("name", .string("Sunset")),
          ("accessibilityName", .string("sun setting over water")),
        ]))),
    [name, accessibilityName])
}

/// `DELETE sticker/:id`.
package enum StickerDeleteInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The sticker is the path. A saved one takes its recent copies with it and is removed "
        + "on every device on this iCloud account; a recent one goes alone."),
    [])
}
