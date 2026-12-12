//  GenmojiResponses
//  What the `/api/v2/genmoji` routes answer with. Each example is a real answer from the
//  BlueBubbles app on macOS 27, with `data` cut short.

/// `GET genmoji/status`.
package struct GenmojiStatusResponse: ResponseShape {
  package let available: Bool
  package let reason: String
  package let detail: String?
  package let method: String?
  package let maximumDescriptionLength: Int
  package let minimumMacos: String
  package let withdrawnFromMacos: String

  package init(
    available: Bool, reason: String, detail: String?, method: String?,
    maximumDescriptionLength: Int, minimumMacos: String, withdrawnFromMacos: String
  ) {
    self.available = available
    self.reason = reason
    self.detail = detail
    self.method = method
    self.maximumDescriptionLength = maximumDescriptionLength
    self.minimumMacos = minimumMacos
    self.withdrawnFromMacos = withdrawnFromMacos
  }

  package static let example = Self(
    available: true, reason: "available", detail: nil, method: "playground_sheet",
    maximumDescriptionLength: 500, minimumMacos: "15.4", withdrawnFromMacos: "27")

  package static let otherExamples = [
    Self(
      available: false, reason: "needs_app",
      detail: "Start the server from the BlueBubbles app to make Genmoji on this Mac.",
      method: nil, maximumDescriptionLength: 500, minimumMacos: "15.4",
      withdrawnFromMacos: "27")
  ]

  package static let fieldDescriptions = [
    "available": "Whether a `POST genmoji` would succeed right now.",
    "reason":
      "A stable word to branch on: `available`, `release_too_old` (below macOS 15.4), "
      + "`needs_app` (macOS 27 with the server running headless: start it from the "
      + "BlueBubbles app), `withdrawn` (macOS 27 where neither method can be driven), "
      + "`apple_intelligence_unavailable` (off, or its model still downloading, so worth "
      + "retrying later), `device_not_eligible`, `unsupported_language`, or `undetermined` "
      + "(Image Playground could not be reached).",
    "detail":
      "The refusal as a sentence for the person, naming what to change where something can "
      + "be. Null when `available` is true.",
    "method":
      "How a Genmoji would be made: `image_creator` (Apple's headless API, macOS 15.4 "
      + "through 26) or `playground_sheet` (the Image Playground sheet in a hidden window, "
      + "macOS 27, inside the BlueBubbles app). Null when one cannot be.",
    "maximum_description_length":
      "The longest `description` `POST genmoji` accepts, in characters: `500`.",
    "minimum_macos": "The oldest release that can generate: `15.4`.",
    "withdrawn_from_macos":
      "The first release where Apple's headless API is withdrawn and the sheet is used "
      + "instead: `27`.",
  ]
}

/// One image `POST genmoji` drew and staged.
package struct GenmojiStagedImageResponse: ResponseShape {
  package let filePath: String
  package let contentType: String
  package let width: Int
  package let height: Int
  package let byteCount: Int
  package let data: String

  package init(
    filePath: String, contentType: String, width: Int, height: Int, byteCount: Int,
    data: String
  ) {
    self.filePath = filePath
    self.contentType = contentType
    self.width = width
    self.height = height
    self.byteCount = byteCount
    self.data = data
  }

  package static let example = Self(
    filePath: "507bc48e-7e83-4a35-8b82-a4e26d229fe7/genmoji-1.png", contentType: "image/png",
    width: 320, height: 320, byteCount: 104_768, data: "iVBORw0KGgoAAAANSUhEUgAA...")

  package static let fieldDescriptions = [
    "file_path": "The staged PNG, in the form the send routes' `filePath` resolves.",
    "content_type": "Always `image/png`.",
    "width": "Pixels.",
    "height": "Pixels.",
    "byte_count": "Size of the PNG.",
    "data": "The PNG, base64.",
  ]
}

/// `POST genmoji`.
package struct GenmojiCreatedResponse: ResponseShape {
  package let description: String
  package let images: [GenmojiStagedImageResponse]

  package init(description: String, images: [GenmojiStagedImageResponse]) {
    self.description = description
    self.images = images
  }

  package static let example = Self(
    description: "BB test a smiling cactus wearing sunglasses",
    images: [GenmojiStagedImageResponse.example])

  package static let fieldDescriptions = [
    "description": "The description as it was sent to Image Playground, trimmed.",
    "images": "One entry per image, in the order Image Playground produced them.",
  ]
}

/// One row of `GET genmoji/library`.
package struct GenmojiLibraryRowResponse: ResponseShape {
  package let identifier: String
  package let description: String
  package let language: String?
  package let createdAt: Int?
  package let lastUsedAt: Int?
  package let shelves: [String]
  package let stickerIdentifiers: [String]
  package let sizes: [Int]

  package init(
    identifier: String, description: String, language: String?, createdAt: Int?,
    lastUsedAt: Int?, shelves: [String], stickerIdentifiers: [String], sizes: [Int]
  ) {
    self.identifier = identifier
    self.description = description
    self.language = language
    self.createdAt = createdAt
    self.lastUsedAt = lastUsedAt
    self.shelves = shelves
    self.stickerIdentifiers = stickerIdentifiers
    self.sizes = sizes
  }

  package static let example = Self(
    identifier: "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60",
    description: "a smiling cactus wearing sunglasses", language: "en_US",
    createdAt: 1_793_558_931_000, lastUsedAt: 1_793_558_932_000, shelves: ["saved", "recent"],
    stickerIdentifiers: [
      "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", "0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D",
    ],
    sizes: [40, 64, 96, 160, 320, 1024])

  package static let fieldDescriptions = [
    "identifier":
      "The Genmoji's identifier: the content identifier a sent one carries, and what the "
      + "image routes take.",
    "description": "The prompt as Image Playground condensed it: what VoiceOver reads.",
    "language": "The prompt's language, such as `en_US`, or null.",
    "created_at": "When it was made, in epoch milliseconds, or null.",
    "last_used_at": "When it was last used, in epoch milliseconds, or null.",
    "shelves":
      "`saved` when it is in the drawer iCloud syncs, `recent` when it was used lately; saved "
      + "first.",
    "sticker_identifiers":
      "The sticker store's own rows behind it, saved first: what `GET sticker/:id` takes.",
    "sizes":
      "The stored sizes, in pixels, smallest first. Any `size` up to 1024 can be asked for; "
      + "these are what it is served from.",
  ]
}

/// `DELETE genmoji/library/:id`.
package struct GenmojiDeletedResponse: ResponseShape {
  package let identifier: String
  package let stickerIdentifiers: [String]

  package init(identifier: String, stickerIdentifiers: [String]) {
    self.identifier = identifier
    self.stickerIdentifiers = stickerIdentifiers
  }

  package static let example = Self(
    identifier: "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60",
    stickerIdentifiers: [
      "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", "0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D",
    ])

  package static let fieldDescriptions = [
    "identifier": "The Genmoji that was removed.",
    "sticker_identifiers": "The sticker store's rows that went with it, saved first.",
  ]
}

/// One image of `POST genmoji/library/images`.
package struct GenmojiLibraryImageResponse: ResponseShape {
  package let identifier: String
  package let contentType: String
  package let width: Int
  package let height: Int
  package let byteCount: Int
  package let data: String

  package init(
    identifier: String, contentType: String, width: Int, height: Int, byteCount: Int,
    data: String
  ) {
    self.identifier = identifier
    self.contentType = contentType
    self.width = width
    self.height = height
    self.byteCount = byteCount
    self.data = data
  }

  package static let example = Self(
    identifier: "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", contentType: "image/png", width: 96,
    height: 96, byteCount: 14_210, data: "iVBORw0KGgoAAAANSUhEUgAA...")

  package static let fieldDescriptions = [
    "identifier": "The Genmoji this image is.",
    "content_type": "`image/png`, or `image/heic` for `heic`.",
    "width": "Pixels.",
    "height": "Pixels.",
    "byte_count": "Size of the image.",
    "data": "The image, base64.",
  ]
}

/// `POST genmoji/library/images`.
package struct GenmojiLibraryImagesResponse: ResponseShape {
  package let images: [GenmojiLibraryImageResponse]
  package let missing: [String]

  package init(images: [GenmojiLibraryImageResponse], missing: [String]) {
    self.images = images
    self.missing = missing
  }

  package static let example = Self(
    images: [GenmojiLibraryImageResponse.example], missing: [])

  package static let otherExamples = [
    Self(images: [], missing: ["0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D"])
  ]

  package static let fieldDescriptions = [
    "images": "One entry per Genmoji found, once each however often it was asked for.",
    "missing":
      "Identifiers that name no Genmoji here, as they were sent: deleted since the client "
      + "last listed, or never valid.",
  ]
}

extension ResponseDeclaration {
  /// What `GET genmoji/status` answers with.
  package static let genmojiStatus = Self.object(
    GenmojiStatusResponse.self,
    summary:
      "Whether `POST genmoji` would work on this Mac, and if not, why. Never refused: it is the "
      + "call a client makes before offering the feature. The example is a real answer from the "
      + "BlueBubbles app on macOS 27.")

  /// What `POST genmoji` answers with.
  package static let genmojiCreate = Self.object(
    GenmojiCreatedResponse.self,
    summary:
      "The generated images, each staged in the upload store. `data` is the PNG inline so the "
      + "client can show it; `file_path` is the same bytes as `POST message/sticker` and "
      + "`POST message/attachment` take in `filePath`, so sending the one the person picks "
      + "needs no second upload. The example is a real answer from the BlueBubbles app on "
      + "macOS 27, with `data` cut short.")

  /// What `GET genmoji/library` answers with, one row per Genmoji.
  package static let genmojiLibrary = Self.list(
    GenmojiLibraryRowResponse.self,
    summary:
      "The Genmoji this Mac has, newest first: the library Messages' own picker shows, which "
      + "the saved shelf syncs through iCloud. Metadata only; images are "
      + "`GET genmoji/library/:id/image` or `POST genmoji/library/images`. Empty, with "
      + "`metadata.reason`, when the sticker store cannot be read or this macOS keeps no "
      + "Genmoji (Sonoma). `metadata.revision` changes whenever anything listed does, and the "
      + "response carries it as a weak `ETag` with `Cache-Control: private, no-cache`: send it "
      + "back in `If-None-Match` and an unchanged library is a 304 with no body.")

  /// What `DELETE genmoji/library/:id` answers with.
  package static let genmojiLibraryDelete = Self.object(
    GenmojiDeletedResponse.self,
    summary:
      "Removes a Genmoji from the library: every sticker-store row behind it, saved and recent, "
      + "so it leaves the picker on this Mac and, through iCloud, on every device on the "
      + "account. Needs the Private API, because the sticker service removes rows only for "
      + "Messages. Answered once the store no longer lists it; a removal Messages accepted that "
      + "the store still shows is a 400 with `data.reason` `not_removed`. A Genmoji this Mac "
      + "does not have is a 404.")

  /// What `POST genmoji/library/images` answers with.
  package static let genmojiLibraryImages = Self.object(
    GenmojiLibraryImagesResponse.self,
    summary:
      "The Genmoji that were found, inline, in the order asked for, and the identifiers that "
      + "were not.")
}
