//  MediaHandlers
//  Controllers for attachments beyond the plain download, group icons, and media statistics.

import BBCore
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

package enum MediaHandlers {

  package static func register(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    registerAttachments(into: &registry, context: context)
    registerGroupIcons(into: &registry, context: context)
    registerBackgrounds(into: &registry, context: context)
    registerStatistics(into: &registry, context: context)
    registerNicknames(into: &registry, context: context)
  }

  // MARK: - Attachments

  private static func registerAttachments(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    // Same as `attachment.download`, except it insists on pulling a purged attachment
    // back from iCloud rather than reporting it missing. Separate route because that can
    // take minutes: the table gives it a one-hour timeout for exactly that reason.
    registry.register(.attachmentForceDownload, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let path = try await interfaces.attachment.forceDownload(guid: guid)
      let metadata = try await interfaces.attachment.find(guid: guid)
      return .file(
        path: path,
        filename: metadata?.transferName,
        contentType: metadata?.mimeType ?? FileTypes.mimeType(for: path)
      )
    }

    /// The video half of a Live Photo: a sidecar file chat.db has no row for, found where
    /// the serializer's `hasLivePhoto` looked. See `AttachmentInterface.livePhotoPath`.
    registry.register(.attachmentDownloadLive, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let motion = try await interfaces.attachment.livePhotoPath(guid: guid)
      return .file(
        path: motion,
        filename: (motion as NSString).lastPathComponent,
        contentType: "video/quicktime"
      )
    }
  }

  // MARK: - Group icons

  private static func registerGroupIcons(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    /// Reads the group photo off disk: no helper needed, which is why the route table
    /// scopes it to `attachments:read` rather than requiring the Private API.
    registry.register(.chatGroupIcon, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let path = try await interfaces.chat.groupIconPath(guid: guid)
      return .file(
        path: path,
        filename: (path as NSString).lastPathComponent,
        contentType: FileTypes.mimeType(for: path)
      )
    }

    registry.register(.chatRemoveGroupIcon, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      try await interfaces.chat.removeGroupPhoto(guid: guid)
      return .data(nil)
    }
  }

  // MARK: - Chat backgrounds
  //
  // The wallpaper a conversation shows. What there is, the download and the wait are
  // `ChatInterface.background(guid:waitingUpTo:)`; these routes read `wait` and say it in
  // HTTP.

  private static func registerBackgrounds(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    /// The image itself. Same shape as `chat.groupIcon`: bytes, or a 404 that says which
    /// of the two nothing-to-serve cases this is.
    registry.register(.chatBackground, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let background = try await interfaces.chat.background(
        guid: guid, waitingUpTo: try Self.requestedWait(try request.read(ChatBackgroundInput.wait)))
      switch background {
      case .available(let asset):
        return .bytes(asset.imageData, contentType: asset.contentType)
      case .none:
        throw NotFound("that chat has no background set")
      case .notDownloaded(let identifier, let requested):
        // NOT the same answer as "no background", and a client syncing wallpapers has to
        // tell them apart: this one is worth retrying, the other is not.
        throw NotFound(
          "that chat's background (\(identifier)) is not on this Mac yet"
            + (requested
              ? ": a download was requested; retry shortly"
              : ", and the Private API helper is not connected to fetch it")
        )
      }
    }

    /// Everything about the background except the bytes, which the bytes route cannot
    /// carry. See `ChatInterface.serialize(_:)`.
    registry.register(.chatBackgroundInfo, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let background = try await interfaces.chat.background(guid: guid)
      return .encoded(ChatInterface.serialize(background))
    }

    /// Explicitly asking Messages to download a conversation's background.
    ///
    /// Separate from the implicit request the bytes route makes, because a client syncing
    /// several conversations wants to start every download and collect them later rather
    /// than hold a GET open for each.
    registry.register(.chatFetchBackground, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      let fetch = try await interfaces.chat.fetchBackground(
        guid: guid,
        waitingUpTo: try Self.requestedWait(try request.read(ChatFetchBackgroundInput.wait)))
      return .encoded(ChatInterface.serialize(fetch))
    }
  }

  /// How long the caller is willing to wait for a download, in seconds, from `?wait=`.
  ///
  /// Zero (the default) means "do not wait", which keeps the plain GET fast; the interface
  /// caps it at `ChatInterface.longestBackgroundWait`. A value that is not a number reads as
  /// absent, as it always has.
  ///
  /// `inf` and `nan` are REFUSED: `Double.init` parses both, and neither is a length of
  /// time. `nan` reached the clamp, which answers `nan` for any comparison, and a deadline
  /// built from it; a 400 names the parameter instead.
  static func requestedWait(_ raw: String?) throws -> Double {
    guard let raw, let seconds = Double(raw) else { return 0 }
    guard seconds.isFinite else {
      throw BadRequest("`wait` must be a finite number of seconds, not `\(raw)`")
    }
    return seconds
  }

  // MARK: - Statistics

  private static func registerStatistics(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    registry.register(.serverStatMedia, reading: context) { request, interfaces in
      let wanted = Self.requestedCategories(try request.read(ServerStatMediaInput.only))
      return .data(
        AttachmentInterface.serializeMediaTotals(
          try await interfaces.attachment.mediaCounts(), only: wanted))
    }

    // NO `chatGuid` parameter, and the response is an ARRAY.
    //
    // Requiring one and answering with a single object would 400 a client calling the route
    // the way the reference defines it, with no parameters. Measured against a live Electron
    // server, which returns one entry per chat that has any media at all.
    registry.register(.serverStatMediaByChat, reading: context) { request, interfaces in
      let wanted = Self.requestedCategories(try request.read(ServerStatMediaByChatInput.only))
      let rows = try await interfaces.attachment.mediaCountsByChat()
      return .data(AttachmentInterface.serializeMediaTotals(byChat: rows, only: wanted))
    }
  }

  /// Parses `?only=images,videos`.
  ///
  /// The reference lower-cases each entry and strips ONE trailing `s`, so `images`, `image`
  /// and `Images` all mean the same thing. nil means every category.
  /// The `only` filter, normalized the way the reference normalizes it: comma-separated,
  /// lower-cased, and de-pluralized so `chats` and `chat` are the same ask.
  ///
  /// Not private: `AdminHandlers` applies the same parameter to
  /// `GET /server/statistics/totals`, and two copies of this would be two answers to
  /// "did the client say chats or chat".
  static func requestedCategories(_ only: String?) -> Set<String>? {
    guard let only, !only.isEmpty else { return nil }
    let names = only.split(separator: ",").map { raw -> String in
      let trimmed = raw.trimmingCharacters(in: .whitespaces).lowercased()
      return trimmed.hasSuffix("s") ? String(trimmed.dropLast()) : trimmed
    }
    return Set(names)
  }

  // MARK: - Nickname sharing
  //
  // Named `shareContact` on the wire. It shares the account's own contact card and
  // nickname with a chat, which IMCore calls nickname sharing.

  private static func registerNicknames(
    into registry: inout HandlerRegistry,
    context: some InterfaceProviding & AccountProviding
  ) {
    // Both look the chat up first: an unknown chat is the reference's 404, not whatever
    // Messages makes of the GUID.
    registry.register(.chatShouldShareContact, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      _ = try await interfaces.chat.row(guid: guid)
      let should = try await context.accountInterface().shouldOfferContactSharing(
        chatGUID: guid)
      // A BARE BOOLEAN, not an object. The reference sends the boolean as `data`, and
      // `get_api_v1_chat_…_share_contact_status`
      // records `"data": false`. Wrapping it in `{shouldShare: …}` made every answer
      // truthy to a client reading `data` directly, so "do not offer" read as "offer".
      return .data(.bool(should))
    }

    registry.register(.chatShareContact, reading: context) { request, interfaces in
      let guid = try request.requirePathParameter("guid")
      _ = try await interfaces.chat.row(guid: guid)
      try await context.accountInterface().shareContact(chatGUID: guid)
      return .data(nil)
    }

    // v2 asks Messages about the GUID the database holds rather than the client's spelling,
    // as `chat/:guid/typing` does: a legacy prefix a client cached names the chat macOS 26
    // stores under `any;`.
    registry.register(.chatDeclineContactSharing, reading: context) { request, interfaces in
      let chat = try await interfaces.chat.row(guid: try request.requirePathParameter("guid"))
      try await context.accountInterface().declineContactSharing(chatGUID: chat.guid)
      return .data(nil)
    }
  }
}
