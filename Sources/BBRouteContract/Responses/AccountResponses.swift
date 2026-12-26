//  AccountResponses
//  What `/api/v2/icloud/sync` answers with, Messages in iCloud on this Mac, and the shared
//  contact card `GET /api/v2/icloud/contact` reads.

/// Both `icloud/sync` routes answer with this: the state, read straight after any request to
/// sync. A field this Mac could not read is `null`, never dropped and never `false`.
package struct CloudSyncResponse: ResponseShape {
  package let enabled: Bool
  package let syncing: Bool
  package let lastSyncAt: Int64?
  package let paused: Bool?
  package let failed: Bool?
  package let statusText: String?

  package init(
    enabled: Bool, syncing: Bool, lastSyncAt: Int64?, paused: Bool?, failed: Bool?,
    statusText: String?
  ) {
    self.enabled = enabled
    self.syncing = syncing
    self.lastSyncAt = lastSyncAt
    self.paused = paused
    self.failed = failed
    self.statusText = statusText
  }

  /// A real `GET` from macOS 27, taken while a requested sync was running.
  package static let example = Self(
    enabled: true, syncing: true, lastSyncAt: 1_794_145_008_891, paused: false, failed: false,
    statusText: "Syncing 153 messages")

  package static let fieldDescriptions = [
    "enabled": "Whether Messages in iCloud is switched on for this account on this Mac.",
    "syncing": "Whether a sync is running, or has been asked for and has not started yet.",
    "last_sync_at":
      "When the last sync finished, in epoch milliseconds. Null when this Mac has never "
      + "finished one.",
    "paused":
      "Whether Messages has paused syncing. Null when this Mac could not say, which is not "
      + "the same as `false`.",
    "failed": "Whether the last sync ended in an error. Null when this Mac could not say.",
    "status_text":
      "The line Messages shows under Sync Now, in the Mac's own language: for a person to "
      + "read, never to branch on. Null when Messages shows none.",
  ]
}

extension ResponseDeclaration {
  /// What `GET icloud/sync` answers with.
  package static let icloudSyncState = Self.object(
    CloudSyncResponse.self,
    summary:
      "Messages in iCloud on this Mac: whether it is on, whether a sync is running, and when "
      + "the last one finished. What Messages > Settings > iMessage shows above its Sync Now "
      + "button. Needs the Private API.")

  /// What `POST icloud/sync` answers with.
  package static let icloudStartSync = Self.object(
    CloudSyncResponse.self,
    summary:
      "Asks Messages to sync with iCloud now, which is what its Sync Now button does, and "
      + "answers the state straight after asking. `syncing` is usually still `false` here: "
      + "the daemon starts the sync on its own schedule, so read `GET sync` again to watch it "
      + "run and `last_sync_at` move. Refused with a 500 `iMessage Error` when Messages in "
      + "iCloud is off. Needs the Private API.")

  /// What `GET /api/v2/icloud/contact` answers with.
  package static let icloudContactCardV2 = Self.object(
    ContactCardResponse.self,
    summary:
      "The contact card shared with this account: whose handle it is, the name and photo, "
      + "and whether a card was shared at all, which v1 cannot say. Needs the Private API.")
}

/// The shared contact card, with everything the helper reports. Every key is always sent: a
/// person who shared nothing and a person who shared an empty card differ here by
/// `has_shared_nickname`, where v1 reduces both to `{}`.
package struct ContactCardResponse: ResponseShape {
  package let handle: String?
  package let name: String?
  package let hasSharedNickname: Bool
  package let avatar: String?

  package init(handle: String?, name: String?, hasSharedNickname: Bool, avatar: String?) {
    self.handle = handle
    self.name = name
    self.hasSharedNickname = hasSharedNickname
    self.avatar = avatar
  }

  package static let example = Self(
    handle: "someone@example.com", name: "BB Test", hasSharedNickname: true, avatar: "QkI=")

  package static let fieldDescriptions = [
    "handle": "The handle the card belongs to. Null for this account's own card.",
    "name": "The name on the card. Null when the card carries none.",
    "has_shared_nickname":
      "Whether a card was shared at all. `false` with every other field null is \"nothing "
      + "shared\"; `true` with them null is an empty card.",
    "avatar":
      "The photo, base64. Null when there is none, or it is not on this Mac yet: the name is "
      + "still worth answering.",
  ]
}
