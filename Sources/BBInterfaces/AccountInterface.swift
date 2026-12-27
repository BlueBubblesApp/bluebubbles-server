//  AccountInterface
//  The signed-in iMessage account: its details, its aliases, and the contact card it shares.
//
//  Every operation here is the helper's `AccountAccess` role and nothing else, so this
//  interface reads no database and is built per call over whichever helper is connected,
//  the shape `FindMyInterface` has. The wire shapes stay in `SystemHandlers` and
//  `MediaHandlers`: the reference fixes them, and fixing a shape is a projection, not a
//  meaning.

import BBPrivateAPIContract
import Foundation
import Logging

package struct AccountInterface: MessagesBackedInterface {

  /// The roles this interface calls, and no more.
  package typealias Helper = any AccountAccess

  /// The helper, reachable only inside `withMessages`; see `MessagesDoor`.
  let door: MessagesDoor<Helper>

  package init(
    privateAPI: Helper?,
    logger: Logger = Logger(label: "bluebubbles.interface.account")
  ) {
    self.door = MessagesDoor(privateAPI, logger: logger)
  }

  // MARK: - The account

  package func info() async throws -> AccountInfo {
    try requireHelper(for: "reading account information")
    return try await withMessages(for: "reading account information") { api in
      try await api.accountInfo()
    }
  }

  /// Makes `alias` the address this account sends from.
  ///
  /// Checked against the account's aliases first. IMCore accepts one it does not have and
  /// then silently keeps sending from the old one, which looks like the server ignored the
  /// request.
  ///
  /// Both lists, where the reference checks `vetted_aliases` alone. Deliberately the more
  /// permissive of the two: narrowing it would refuse an alias a client may already be
  /// setting successfully, and turning that 200 into a 400 is the break this project does not
  /// take.
  package func setActiveAlias(_ alias: String) async throws {
    try requireHelper(for: "changing the active alias")
    let info = try await withMessages(for: "changing the active alias") { api in
      try await api.accountInfo()
    }
    let permitted = Set((info.aliases + info.vettedAliases).map(\.alias))
    guard permitted.contains(alias) else {
      throw InterfaceError.invalidRequest("`\(alias)` is not one of this account's aliases")
    }
    try await withMessages(for: "changing the active alias") { api in
      try await api.modifyActiveAlias(alias)
    }
  }

  // MARK: - Messages in iCloud

  /// Whether Messages in iCloud is on, whether it is syncing, and when it last finished.
  package func cloudSyncState() async throws -> CloudSyncState {
    try requireHelper(for: "reading the iCloud sync state")
    return try await withMessages(for: "reading the iCloud sync state") { api in
      try await api.cloudSyncState()
    }
  }

  /// Asks Messages to sync with iCloud now: the Sync Now button in its iMessage settings.
  ///
  /// For a Mac whose `chat.db` has stopped catching up, which happens after a restart or a
  /// long sleep on a Mac nobody is sitting at. Answers the state straight after asking, so
  /// `isSyncing` may still be false: the daemon starts the sync on its own schedule. Refused
  /// by the helper when Messages in iCloud is off, as a 500 `iMessage Error`.
  package func startCloudSync() async throws -> CloudSyncState {
    try requireHelper(for: "starting an iCloud sync")
    return try await withMessages(for: "starting an iCloud sync") { api in
      try await api.startCloudSync()
    }
  }

  // MARK: - The shared contact card

  /// The contact card `address` shared, or this account's own when it is nil.
  package func contactCard(for address: String?) async throws -> NicknameInfo {
    try requireHelper(for: "reading a contact card")
    return try await withMessages(for: "reading a contact card") { api in
      try await api.nicknameInfo(for: address)
    }
  }

  /// Whether Messages would offer to share this account's card with a chat.
  package func shouldOfferContactSharing(chatGUID: String) async throws -> Bool {
    try requireHelper(for: "contact sharing")
    return try await withMessages(for: "contact sharing") { api in
      try await api.shouldOfferNicknameSharing(chat: ChatIdentifier(chatGUID))
    }
  }

  package func shareContact(chatGUID: String) async throws {
    try requireHelper(for: "contact sharing")
    try await withMessages(for: "contact sharing") { api in
      try await api.shareNickname(chat: ChatIdentifier(chatGUID))
    }
  }

  /// Declines to share this account's card with a chat, as Not Now on Messages' banner does.
  package func declineContactSharing(chatGUID: String) async throws {
    try requireHelper(for: "contact sharing")
    try await withMessages(for: "contact sharing") { api in
      try await api.denyNickname(chat: ChatIdentifier(chatGUID))
    }
  }
}
