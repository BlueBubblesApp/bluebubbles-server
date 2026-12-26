//  AdditiveRoutes+Stickers
//  The sticker library and Genmoji.
//
//  Part of `AdditiveRoutes`, whose header says what an additive route is. The order of
//  the routes inside each group is the order they register in, and is load-bearing;
//  the order the groups mount in is `AdditiveRoutes.all`, not the order of these files.

import BBAuth
import BBLicenseModel
import BBRouteContract
import Foundation

extension AdditiveRoutes {

  /// This Mac's sticker library: what is in the picker, putting something new in it, and
  /// taking something out.
  ///
  /// Separate from `stickers` above because it is not messaging: nothing here reaches a
  /// conversation. It exists so a client can show the user their own stickers. Sending one
  /// is still a file upload: there is no send-by-identifier, so a client downloads
  /// `:id/image` and hands those bytes to `message/sticker`.
  ///
  /// The three READS need no Private API, which is why they carry no `.privateAPI`
  /// requirement: the store is a SQLite file this server opens read-only, so listing and
  /// downloading work on a Mac with no helper. The two WRITES do need it: the store's
  /// container is entitled to `com.apple.stickersd.group` and this server is not, and
  /// `stickersd` removes rows only for a process with Messages' private stickers
  /// entitlement.
  package static let stickerLibrary = RouteGroup(
    "Sticker Library", prefix: "sticker", apiVersion: RouteTable.latestVersion,
    feature: .stickers,
    routes: [
      // MORE SPECIFIC FIRST. `:id/image` has to register ahead of `:id`, and both ahead of
      // nothing: the bare path is the collection and takes no parameter at all.
      .init(
        .get, ":id/image", .stickerImage, scope: .attachmentsRead,
        input: StickerImageInput.input, response: .stickerImage),
      .init(.get, ":id", .stickerDetail, scope: .messagesRead, response: .stickerDetail),
      .init(
        .get, "", .stickerList, scope: .messagesRead, input: StickerListInput.input,
        response: .stickerList),
      .init(
        .post, "", .stickerSave, scope: .messagesWrite, requires: .privateAPI,
        body: .file, input: StickerSaveInput.input, response: .stickerSave),
      .init(
        .delete, ":id", .stickerDelete, scope: .messagesWrite, requires: .privateAPI,
        input: StickerDeleteInput.input, response: .stickerDelete),
    ])

  /// Generating a Genmoji through Image Playground, and asking first whether this Mac can.
  ///
  /// Additive by definition: the Node server predates Genmoji. NO `.privateAPI` requirement
  /// on either route, because generation runs in this process through Image Playground (the
  /// headless creator on 15.4 through 26, the sheet on 27); the helper takes no part. What
  /// gates it is the Mac itself, and that is decided at the interface rather than here
  /// (`GenmojiInterface.requireSupported`), because the refusal differs by release and by
  /// host and a person needs the sentence: macOS 15.4 is the floor, and on 27 the sheet needs
  /// the BlueBubbles app rather than the headless CLI. `GET status` is the
  /// discovery call that lets a client hide the feature instead of offering it and failing;
  /// it is never refused, which is why there is no `RouteGate` for the group.
  ///
  /// Each image is a model run measured in seconds, and a request may ask for up to four
  /// (`GenmojiInterface.maximumCount`), so the create route's response timeout is sized for
  /// that rather than for a database read.
  ///
  /// The `library` routes read the Genmoji the person already has, which live in the sticker
  /// store, not in anything this server keeps (`GenmojiLibraryInterface`). Like the sticker
  /// library's reads they need Full Disk Access and no helper, except the delete, which
  /// runs inside Messages. They carry the group's tier
  /// like the rest, the image routes included: a free image route would serve the library
  /// the listing is gated on.
  package static let genmoji = RouteGroup(
    "Genmoji", prefix: "genmoji", apiVersion: RouteTable.latestVersion,
    feature: .genmoji,
    routes: [
      // LITERALS BEFORE THE COLLECTION AND BEFORE `:id`. `status`, `library` and
      // `library/images` register ahead of the bare path and of `library/:id/image` for the
      // same reason every group's literals do. Nothing would swallow them today (the bare
      // path is a POST, and `library/images` is a POST beside a GET), and the order is kept
      // so that stays true.
      .init(.get, "status", .genmojiStatus, response: .genmojiStatus),
      .init(
        .get, "library", .genmojiLibrary, scope: .messagesRead, input: GenmojiLibraryInput.input,
        response: .genmojiLibrary),
      .init(
        .post, "library/images", .genmojiLibraryImages, scope: .attachmentsRead,
        input: GenmojiLibraryImagesInput.input, response: .genmojiLibraryImages),
      .init(
        .get, "library/:id/image", .genmojiLibraryImage, scope: .attachmentsRead,
        input: GenmojiLibraryImageInput.input, response: .genmojiLibraryImage),
      // The one write, and the one route here that needs the helper: `stickersd` removes
      // rows only for a process with Messages' private stickers entitlement.
      .init(
        .delete, "library/:id", .genmojiLibraryDelete, scope: .messagesWrite,
        requires: .privateAPI, input: GenmojiLibraryDeleteInput.input,
        response: .genmojiLibraryDelete),
      .init(
        .post, "", .genmojiCreate, scope: .messagesWrite, responseTimeout: .seconds(300),
        input: GenmojiCreateInput.input, response: .genmojiCreate),
    ])
}
