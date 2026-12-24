//  StickerResponses
//  What the `/api/v2/sticker` routes answer with: the sticker as the store holds it, the
//  acknowledgment a save gives when the store cannot be read back, and a removal.
//
//  One sticker shape for every route that reports one (the list, the detail read and the
//  save), so a client writes one decoder. The examples are real stickers off a live Mac,
//  trimmed to one representation.

/// One rendition of a sticker.
package struct StickerRepresentationResponse: ResponseShape {
  package let identifier: String
  package let role: String
  package let uti: String
  package let mimeType: String
  package let width: Double
  package let height: Double
  package let byteCount: Int
  package let isPreferred: Bool

  package init(
    identifier: String, role: String, uti: String, mimeType: String, width: Double,
    height: Double, byteCount: Int, isPreferred: Bool
  ) {
    self.identifier = identifier
    self.role = role
    self.uti = uti
    self.mimeType = mimeType
    self.width = width
    self.height = height
    self.byteCount = byteCount
    self.isPreferred = isPreferred
  }

  package static let example = Self(
    identifier: "6F696C19-523D-4F5C-B0F4-15C3317BB676", role: "", uti: "public.png",
    mimeType: "image/png", width: 420, height: 420, byteCount: 109_962, isPreferred: true)

  package static let fieldDescriptions = [
    "identifier": "The representation's own UUID.",
    "role":
      "`com.apple.stickers.role.still`, `com.apple.stickers.role.keyboard`, or an EMPTY "
      + "string for a sticker with a single rendition. Send it back as `?role=`.",
    "uti": "The store's uniform type identifier, e.g. `public.heic`.",
    "mime_type": "That UTI as a MIME type, so a client need not map it.",
    "width": "Width the store draws it at. Not always integral.",
    "height": "Height, same unit.",
    "byte_count": "This rendition's size.",
    "is_preferred": "The rendition `:id/image` serves when no role is asked for.",
  ]
}

/// One sticker, as every sticker-library route reports one.
package struct StickerResponse: ResponseShape {
  package let identifier: String
  package let shelf: String
  package let externalURI: String
  package let kind: String
  package let name: String?
  package let accessibilityName: String?
  package let searchText: String?
  package let byteCount: Int
  package let effect: Int
  package let createdAt: Int?
  package let lastUsedAt: Int?
  package let libraryIndex: Double?
  package let attributionName: String?
  package let attributionBundleID: String?
  package let representations: [StickerRepresentationResponse]

  package init(
    identifier: String, shelf: String, externalURI: String, kind: String, name: String?,
    accessibilityName: String?, searchText: String?, byteCount: Int, effect: Int,
    createdAt: Int?, lastUsedAt: Int?, libraryIndex: Double?, attributionName: String?,
    attributionBundleID: String?, representations: [StickerRepresentationResponse]
  ) {
    self.identifier = identifier
    self.shelf = shelf
    self.externalURI = externalURI
    self.kind = kind
    self.name = name
    self.accessibilityName = accessibilityName
    self.searchText = searchText
    self.byteCount = byteCount
    self.effect = effect
    self.createdAt = createdAt
    self.lastUsedAt = lastUsedAt
    self.libraryIndex = libraryIndex
    self.attributionName = attributionName
    self.attributionBundleID = attributionBundleID
    self.representations = representations
  }

  /// A real sticker saved from the Mac, read back from the store.
  package static let example = Self(
    identifier: "EADAA97E-1126-409E-9000-74BD19B39E32", shelf: "recent",
    externalURI: "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
    kind: "user", name: "BB Test", accessibilityName: "teal circle", searchText: nil,
    byteCount: 528, effect: -1, createdAt: 1_788_396_119_000, lastUsedAt: 1_788_396_119_000,
    libraryIndex: 14336, attributionName: "Stickers", attributionBundleID: nil,
    representations: [
      StickerRepresentationResponse(
        identifier: "2E9C7A10-4D3B-41F8-9A62-0C5B7E1D8F44", role: "", uti: "public.png",
        mimeType: "image/png", width: 160, height: 160, byteCount: 528, isPreferred: true)
    ])

  /// A real Memoji sticker, which carries the attribution the saved one lacks. Its
  /// `search_text` is ILLUSTRATIVE: both stickers measured had none, and the field is a
  /// string where the store keeps one, which is what this is here to type.
  package static let otherExamples = [
    Self(
      identifier: "7608FF1D-006B-4E00-B15A-DDB5001BCBF6", shelf: "recent",
      externalURI: "sticker:///memoji/cow/cow_smiling_face_with_heart-shaped_eyes",
      kind: "memoji", name: nil, accessibilityName: "Smiling face with heart-shaped eyes",
      searchText: "cow", byteCount: 109_962, effect: -1, createdAt: 1_788_393_987_536,
      lastUsedAt: 1_788_393_987_536, libraryIndex: 13312, attributionName: "Stickers",
      attributionBundleID:
        "com.apple.messages.MSMessageExtensionBalloonPlugin:0000000000:"
        + "com.apple.Stickers.UserGenerated.MessagesExtension",
      representations: [StickerRepresentationResponse.example])
  ]

  package static let fieldDescriptions = [
    "identifier": "The sticker's own UUID, and the `:id` every other sticker route takes.",
    "shelf":
      "`saved` for the sticker drawer, `recent` for recently used. Emoji and Memoji "
      + "stickers only ever appear as `recent`.",
    "external_uri":
      "Where the sticker came from: `sticker:///emoji/identifier/😭`, "
      + "`sticker:///memoji/cow/…`, or `sticker:///user/identifier/<UUID>`.",
    "kind":
      "The external URI's source, parsed for you: `emoji`, `memoji`, `user`, or `unknown` "
      + "for a source this server does not recognize.",
    "name": "The sticker's own name. Usually null; Messages leaves it empty.",
    "accessibility_name":
      "What VoiceOver reads, e.g. `loudly crying face`. The only searchable text the store "
      + "keeps, so it is what a client should filter on.",
    "search_text": "Additional search text. Usually null.",
    "byte_count": "Total size of every representation.",
    "effect": "`-1` for a plain sticker; `0` or more when an effect is applied.",
    "created_at": "When it entered the store, epoch MILLISECONDS.",
    "last_used_at": "When it was last sent, epoch MILLISECONDS.",
    "library_index":
      "The store's own ordering value within a shelf. Larger is newer, and it is what the "
      + "list is sorted by; it does not always agree with `last_used_at`.",
    "attribution_name": "Shown on the sticker detail sheet, e.g. `Stickers`.",
    "attribution_bundle_id": "The balloon bundle id behind that attribution.",
    "representations":
      "Every rendition the store holds. A sticker Messages made has two: a full-size "
      + "`still` and a small `keyboard` preview; an emoji sticker has one.",
  ]
}

/// What `sticker.save` answers when the store took the sticker and cannot be read back.
///
/// Four fields, and `saved` appears nowhere else in the API. It exists because the other
/// three cannot say on their own that the operation SUCCEEDED: a client seeing a response with
/// no `identifier` would otherwise have to guess whether the sticker was added.
package struct StickerSavedUnreadableResponse: ResponseShape {
  package let externalURI: String
  package let byteCount: Int
  package let shelf: String
  package let saved: Bool

  package init(externalURI: String, byteCount: Int) {
    self.externalURI = externalURI
    self.byteCount = byteCount
    // A newly added sticker lands in recents; stated so this shape and the full one agree.
    self.shelf = "recent"
    self.saved = true
  }

  package static let example = Self(
    externalURI: "sticker:///user/identifier/8A7657D3-E58A-440B-8FCA-7F4389F49DEA",
    byteCount: 528)

  package static let fieldDescriptions = [
    "external_uri":
      "The sticker's address in the store, which is what the donation was filed under. The "
      + "one identifier this response can offer that is not a lie.",
    "byte_count": "Size of the sticker's bytes as the store received them.",
    "shelf":
      "Always `recent`: a newly added sticker lands there. Stated rather than omitted so this "
      + "shape and the full one agree about the field.",
    "saved":
      "Always true, and present only on this shape. It is how a client tells `the sticker "
      + "was added but could not be read back` from a failure, the identifier is absent in "
      + "both cases, and only this says the operation succeeded.",
  ]
}

/// What `sticker.delete` answers.
package struct StickerDeletedResponse: ResponseShape {
  package let identifier: String
  package let shelf: String
  package let removedIdentifiers: [String]

  package init(identifier: String, shelf: String, removedIdentifiers: [String]) {
    self.identifier = identifier
    self.shelf = shelf
    self.removedIdentifiers = removedIdentifiers
  }

  package static let example = Self(
    identifier: "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", shelf: "saved",
    removedIdentifiers: [
      "6D1F0E2A-8C3B-4E5D-9A7F-1B2C3D4E5F60", "0B9A8C7D-6E5F-4A3B-8C2D-1E0F9A8B7C6D",
    ])

  package static let fieldDescriptions = [
    "identifier": "The sticker that was asked for.",
    "shelf": "The shelf it was on: `saved` or `recent`.",
    "removed_identifiers":
      "Every sticker-store row that went: the one asked for first, then any recent copies of "
      + "a saved sticker.",
  ]
}

extension ResponseDeclaration {
  /// What `GET sticker` answers with.
  package static let stickerList = Self.list(
    StickerResponse.self,
    summary:
      "The sticker library, newest first, from both shelves unless `?source=` names one. "
      + "No image bytes: `:id/image` is the download. `metadata` carries both shelf totals "
      + "(`saved`, `recent`) whatever was asked for; when the store cannot be read the list is "
      + "empty and `metadata.reason` says why.")

  /// What `GET sticker/:id` answers with.
  package static let stickerDetail = Self.object(
    StickerResponse.self,
    summary: "One sticker's metadata, with every representation it has.")

  /// What `POST sticker` answers with: one of two shapes, by whether the store can be read.
  package static let stickerSave = Self.oneOf(
    [
      ResponseVariant(
        StickerResponse.self,
        when:
          "When the sticker store is readable. Read back rather than echoed, so the "
          + "`identifier` is one the read routes accept and the representation carries the "
          + "UTI and size the store derived from the bytes. It lands on the `recent` shelf."),
      ResponseVariant(
        StickerSavedUnreadableResponse.self,
        when:
          "When the store took the sticker but this server cannot read it back: almost always "
          + "a Mac that has not granted Full Disk Access. The sticker IS saved. There is "
          + "deliberately no `identifier`: the only one available is the donation's, which "
          + "every read route answers 404 for, so sending it would be worse than sending "
          + "nothing. `metadata.reason` says what to fix."),
    ],
    summary:
      "The sticker as the store now holds it, or an acknowledgment that it was added and "
      + "could not be read back. Which one arrives depends on whether this server can read "
      + "the sticker store, so a client has to handle both.")

  /// What `DELETE sticker/:id` answers with.
  package static let stickerDelete = Self.object(
    StickerDeletedResponse.self,
    summary:
      "Removes a sticker from this Mac's library. A `saved` sticker takes its `recent` copies "
      + "with it, so it leaves the picker entirely, and through iCloud leaves every device on "
      + "the account; a `recent` is removed alone. Needs the Private API, because the sticker "
      + "service removes rows only for Messages. Answered once the store no longer lists any "
      + "of the rows; a removal Messages accepted that the store still shows is a 400 with "
      + "`data.reason` `not_removed`. A sticker this Mac does not have is a 404.")
}
