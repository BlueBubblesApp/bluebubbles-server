//  BinaryResponses
//  The routes that do not answer with the envelope: the ones whose body is bytes, and the one
//  whose success is not a 200.
//
//  Most of the API returns `{status, message, data?}`, and the emitter assumes it. Describing
//  these as though they did is worse than saying nothing: a generated client would try to
//  JSON-decode a JPEG, and a reader would be told to expect a `200` from a route that sends
//  `201`. So each declares what it answers with on the route (`response:`), and a DEBUG build
//  refuses any other answer (`ResponseDeclarationCheck`): a route declared as bytes that
//  answers with the envelope, or the reverse, is a 500 in every suite that drives it.
//
//  The attachment routes serve whatever the file happens to be (a photo, a video, a voice
//  memo), so they are `application/octet-stream`. The ones that always produce one kind say
//  which kind, because a viewer can preview an image and cannot preview "some bytes".
//
//  See docs/api/README.md § What the document does and does not describe.

extension ResponseDeclaration {

  // MARK: - Bytes

  package static let attachmentDownload = Self.bytes(
    contentType: "application/octet-stream",
    summary:
      "The attachment's bytes. The actual Content-Type is the attachment's own: an image, a "
      + "video, a voice memo, and is set per response. Unless `?original` is set, what most "
      + "clients cannot open is converted, and the attachment's `mimeType` and `transferName` "
      + "already describe the result: a HEIC photo becomes `image/jpeg`, a HEIC with "
      + "transparency (a sticker) `image/png`, an animated HEICS `image/gif`, and a CAF voice "
      + "note `audio/x-m4a`.")

  package static let attachmentForceDownload = Self.bytes(
    contentType: "application/octet-stream",
    summary:
      "The attachment's bytes, after asking iCloud to re-download a purged file. Waits for the "
      + "transfer, so this can take a while on a large attachment.")

  package static let attachmentDownloadLive = Self.bytes(
    contentType: "application/octet-stream",
    summary: "The Live Photo's paired video component, as bytes.")

  package static let attachmentBlurhash = Self.bytes(
    contentType: "image/jpeg",
    summary:
      "A tiny JPEG rendering of the attachment's BlurHash, for a placeholder while the real "
      + "image loads.")

  package static let chatGroupIcon = Self.bytes(
    contentType: "application/octet-stream",
    summary: "The conversation's group photo, as bytes.")

  package static let chatBackground = Self.bytes(
    contentType: "application/octet-stream",
    summary: "The conversation's wallpaper image, as bytes.")

  package static let contactAvatar = Self.bytes(
    contentType: "application/octet-stream",
    summary:
      "The contact's picture, as bytes: the one a client uploaded for a contact it created, or "
      + "the address book's thumbnail. `:id` is a contact id, or a phone number or email. The "
      + "actual Content-Type is read from the bytes and set per response. Sent with a weak "
      + "`ETag` and `Cache-Control: private, no-cache`; a request whose `If-None-Match` names "
      + "that tag is answered 304 with no body. For an uploaded picture the tag is the "
      + "contact's `avatarHash`. A contact that is switched off, or has no picture, is a 404.")

  package static let messageEmbeddedMedia = Self.bytes(
    contentType: "application/octet-stream",
    summary: "The media embedded in a digital-touch or handwritten message.")

  package static let genmojiLibraryImage = Self.bytes(
    contentType: "image/png",
    summary:
      "The Genmoji's image: a PNG by default, or the stored HEIC with `?format=heic`. Sent with "
      + "a weak `ETag` and `Cache-Control: private, max-age=31536000, immutable`; a request "
      + "whose `If-None-Match` names that tag is answered 304 with no body.")

  package static let stickerImage = Self.bytes(
    contentType: "application/octet-stream",
    summary:
      "The sticker's image bytes, with the Content-Type set per response. By default what not "
      + "every client can decode is converted: a HEIC with transparency becomes `image/png`, "
      + "an animated HEICS `image/gif` and an opaque HEIC `image/jpeg`. With "
      + "`?format=original` it is the chosen rendition's own bytes and type. Sent with a weak "
      + "`ETag` and `Cache-Control: private, max-age=31536000, immutable`; a request whose "
      + "`If-None-Match` names that tag is answered 304 with no body.")

  package static let uiIndex = Self.bytes(
    contentType: "text/html",
    summary:
      "What the server's bare address answers, chosen by the operator. By default a bare 404, "
      + "the same response as a path the server does not have; otherwise a bare 403, or an "
      + "HTML page of the operator's own. Never the JSON envelope.")

  // MARK: - A success that is not 200

  /// The reference server's behavior rather than a choice: `.noData` answers 201, and the
  /// parity harness asserts it. Documenting it as 200 would make a strict client treat a
  /// correct response as a failure.
  package static let facetimeLeave = Self.noContent(
    status: 201,
    summary:
      "Left the call. Answers **201**, not 200, and carries no body: inherited from the "
      + "reference server and asserted by the parity harness.")
}
