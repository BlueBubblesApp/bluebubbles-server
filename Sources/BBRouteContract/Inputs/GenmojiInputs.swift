//  GenmojiInputs
//  What `/api/v2/genmoji` reads: generating a Genmoji, and the library of the ones the
//  person has.

/// `POST genmoji`.
package enum GenmojiCreateInput {
  package static let description = InputField.string("description")
    .described(
      "What the Genmoji should show, in words, as a person would type into the Genmoji "
        + "picker. Required, non-empty, and at most 500 characters after trimming; Image "
        + "Playground condenses a long description itself."
    )
    .required()
  package static let count = InputField.integer("count", .deliverable)
    .described(
      "How many variations to draw, 1 to 4. Default 1. Every one is a full model run, so ask "
        + "for more only when the person will choose between them.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Draws a Genmoji from a description with Apple Intelligence, on this Mac, and stages "
        + "each result as a PNG the send routes take as `filePath`. Needs macOS 15.4 or newer "
        + "with Apple Intelligence on, and on macOS 27 a server the BlueBubbles app hosts; "
        + "`GET genmoji/status` says beforehand whether this Mac can, and the refusal here is "
        + "the same sentence. Each image is a model run of about ten seconds. To revise one, "
        + "send the amended description as a new request. Every refusal is a 400 with the "
        + "sentence in `error.message` and a stable word in `data.reason`: the status route's "
        + "`reason` words, `creation_failed`, `no_answer` (most likely a declined "
        + "description: reword it) or `no_image`.",
      example: .obj([
        ("description", .string("a smiling cactus wearing sunglasses")),
        ("count", .int(1)),
      ])),
    [description, count])
}

/// `GET genmoji/library`.
package enum GenmojiLibraryInput {
  package static let limit = PagingInput.limit
  package static let offset = PagingInput.offset

  package static let input = RouteInput(Self.self, [limit, offset])
}

/// `GET genmoji/library/:id/image`.
package enum GenmojiLibraryImageInput {
  package static let size = InputField.integer("size", .positive, in: .query)
    .described(
      "The longest edge wanted, in pixels, 1 to 1024. Served from the smallest stored size "
        + "at least this large and resized to it, so it is never enlarged past what is "
        + "stored. Ignored for `heic`, which sends a stored size as it is.",
      default: "320")
  package static let format = InputField.choice(
    "format", ["png", "heic"], rejection: "`format` must be `png` or `heic`", in: .query
  )
  .described(
    "`png` keeps the transparency and every client can decode it. `heic` sends the stored "
      + "image untouched, at the stored size nearest above `size`.",
    default: "png")

  package static let input = RouteInput(Self.self, [size, format])
}

/// `POST genmoji/library/images`.
package enum GenmojiLibraryImagesInput {
  package static let identifiers = InputField.strings("identifiers")
    .described(
      "The Genmoji to read, as `GET genmoji/library` lists them: 1 to 50. One that names "
        + "nothing here is reported in `missing` rather than refused."
    )
    .required()
    .refusing("`identifiers` is required: the Genmoji to read, by identifier")
  package static let size = InputField.integer("size", .deliverable)
    .described(
      "The longest edge wanted, in pixels, 1 to 320. Default 320. For a larger image, use "
        + "`GET genmoji/library/:id/image`.")
  package static let format = InputField.choice(
    "format", ["png", "heic"], rejection: "`format` must be `png` or `heic`"
  )
  .described("`png` (the default) or `heic`, as on `GET genmoji/library/:id/image`.")

  package static let input = RouteInput(
    Self.self,
    body: .json(
      "Reads several Genmoji from the library at one size, inline, so a client fills its "
        + "cache in one request rather than one per image. Ask only for the identifiers the "
        + "client does not already hold.",
      example: .obj([
        ("identifiers", .array([.string("6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60")])),
        ("size", .int(96)),
        ("format", .string("png")),
      ])),
    [identifiers, size, format])
}

/// `DELETE genmoji/library/:id`.
package enum GenmojiLibraryDeleteInput {
  package static let input = RouteInput(
    Self.self,
    body: .none(
      "The Genmoji is the path. It is removed on every device on this iCloud account."),
    [])
}
