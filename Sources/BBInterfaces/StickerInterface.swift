//  StickerInterface
//  This Mac's sticker library: adding a sticker to the store and removing one here, and
//  reading it in `StickerInterface+Library`.
//
//  The reads go straight to `stickers.stickerdb` and need no helper; the writes need one,
//  because the store's container is entitled to `com.apple.stickersd.group` and this server
//  is not. Built per call over whichever helper is connected, the shape `FindMyInterface`
//  has.
//
//  A deletion reads the store as well as writing it: it resolves the row it was asked for
//  before the helper is asked (so an unknown identifier is a 404, not a request Messages
//  answers with nothing), and answers only once the store no longer lists what went, because
//  `stickersd` accepting a removal is not the same as the row being gone.

import BBCore
import BBIMessage
import BBLicenseModel
import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Logging

package struct StickerInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any StickerLibrary

  /// What a deletion removed.
  package struct Deleted: Sendable, Equatable {
    /// The sticker that was asked for.
    package let identifier: String
    /// The shelf it was on.
    package let shelf: StickerShelf
    /// Every store row that went: the one asked for first, then the recent copies a saved
    /// sticker takes with it.
    package let removedIdentifiers: [String]

    package init(identifier: String, shelf: StickerShelf, removedIdentifiers: [String]) {
      self.identifier = identifier
      self.shelf = shelf
      self.removedIdentifiers = removedIdentifiers
    }
  }

  package static let absentSentence =
    "this Mac has no sticker store: either nothing has ever been added to it, or the "
    + "server does not have Full Disk Access to read it"

  /// How long a deletion waits for the store to stop listing what `stickersd` removed. The
  /// daemon answers once it has saved, and the read-only connection sees the commit on its
  /// next read, so this is slack rather than an expected wait.
  package static let defaultRemovalConfirmation = RetrySchedule.every(
    .milliseconds(250), attempts: 20)

  let subscription: SubscriptionGate
  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>
  let repository: StickerRepository?
  /// Where a sticker's image is copied so Messages can read it; see `AttachmentStaging`.
  let staging: AttachmentStaging
  let removalConfirmation: RetrySchedule
  let logger: Logger

  /// - Parameters:
  ///   - privateAPI: the connected helper; nil makes every write the standard refusal.
  ///   - repository: the store every read and a deletion's confirmation go to; nil when it
  ///     cannot be opened, which makes a listing empty and a lookup or deletion a 404.
  ///     `save` does not read it.
  ///   - removalConfirmation: how often, and how many times, a deletion reads the store back.
  package init(
    subscription: SubscriptionGate,
    staging: AttachmentStaging,
    privateAPI: Helper?,
    repository: StickerRepository? = nil,
    removalConfirmation: RetrySchedule = defaultRemovalConfirmation,
    logger: Logger = Logger(label: "bluebubbles.interface.sticker")
  ) {
    self.subscription = subscription
    self.door = MessagesDoor(privateAPI, logger: logger)
    self.repository = repository
    self.staging = staging
    self.removalConfirmation = removalConfirmation
    self.logger = logger
  }

  /// Donates the image at `filePath` to the store, where it lands in RECENTS.
  ///
  /// Staged into Messages' container first, exactly as a sticker SEND is: the helper runs
  /// inside Messages and inherits its sandbox, so a read of the server's own uploads
  /// directory fails with EPERM. See `AttachmentStaging`.
  package func save(
    filePath: String, name: String?, accessibilityName: String?
  ) async throws -> SavedSticker {
    try await subscription.require(.stickers)
    try requireHelper(for: "saving a sticker")
    // Staged before `withMessages`: a copy that fails is this server's, not Messages'.
    let staged = try staging.stage(filePath)
    return try await withMessages(for: "saving a sticker") { api in
      try await api.saveSticker(
        SaveStickerRequest(
          filePath: staged,
          name: name,
          accessibilityName: accessibilityName
        )
      )
    }
  }

  /// Removes rows from the store by the store's own identifiers. A saved row is removed from
  /// every device on the iCloud account, because the store mirrors that shelf.
  package func remove(identifiers: [String]) async throws {
    try await subscription.require(.stickers)
    try requireHelper(for: "removing a sticker")
    try await withMessages(for: "removing a sticker") { api in
      try await api.removeStickers(identifiers: identifiers)
    }
  }

  /// Removes one sticker from the library, by the identifier the read routes report.
  ///
  /// A SAVED sticker takes its recent copies with it (`StickerRepository.recentCopies(of:)`):
  /// they are the same sticker used lately, and leaving them would keep it in the picker
  /// after the person removed it. Its removal reaches every device through iCloud. A RECENT
  /// is removed alone: taking one out of the recents row says nothing about the saved
  /// sticker it may be a copy of.
  ///
  /// Answered once the store no longer lists any of the rows, read back rather than taken on
  /// the daemon's word; a removal the daemon accepted and the store still shows after the
  /// confirmation window is refused with `not_removed`.
  package func delete(identifier: String) async throws -> Deleted {
    try await subscription.require(.stickers)
    guard let repository else { throw InterfaceError.notFound(Self.absentSentence) }
    guard let sticker = try await repository.sticker(identifier: identifier) else {
      throw InterfaceError.notFound("this Mac has no sticker with identifier \(identifier)")
    }
    let removed = [sticker.identifier] + (try await repository.recentCopies(of: sticker))
    try await remove(identifiers: removed)

    let gone = try await poll(removalConfirmation) { _ -> Bool? in
      for row in removed {
        if try await repository.sticker(identifier: row) != nil { return nil }
      }
      return true
    }
    guard gone != nil else {
      throw InterfaceError.declined(
        "Messages accepted the removal of sticker \(sticker.identifier), but the sticker "
          + "store still lists it",
        reason: "not_removed")
    }
    logger.info(
      "removed a sticker from the store",
      metadata: ["shelf": "\(sticker.shelf.rawValue)", "rows": "\(removed.count)"])
    return Deleted(
      identifier: sticker.identifier, shelf: sticker.shelf, removedIdentifiers: removed)
  }
}
