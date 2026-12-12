//  AccountInterface+Serialization
//  The account and contact-card routes' wire shapes.
//
//  Here rather than in the handlers so the app and the tests reach the projection the routes
//  send, and so a handler stays parse, call, serialize. Both v1 shapes are FROZEN and diffed
//  against recorded fixtures; see each function.

import BBCore
import BBPrivateAPIContract
import BBRouteContract
import Foundation

extension AccountInterface {

  /// The contact card as v1 sends it, beside `serialize(_:)`, the v2 card.
  ///
  /// Both read the avatar through `avatar(of:)`, so it is read one way. The **v1 shape is
  /// frozen** at the reference's two keys; see `ContactCardWireShapeTests` and
  /// `Fixtures/http/get_api_v1_icloud_contact-5baa61-200.json`, and the differences are not
  /// cosmetic:
  ///
  /// - v1 OMITS a key it has no value for; v2 emits `null`. The reference builds its object
  ///   by assignment and deletes `avatar_path`, so a card with no photo simply has no
  ///   `avatar` key, and a client checking `"avatar" in data` would break if one appeared.
  /// - v1 cannot say whether a card was shared at all. A person who shared nothing and a
  ///   person who shared an empty card both reduce to `{}`. That is what `v2` adds.
  ///
  /// The avatar is read HERE, by the server, rather than in the helper: the helper reports a path, the
  /// server reads the bytes. Keeping file I/O out of code injected into Messages.app is the
  /// reason: the helper runs inside someone else's sandboxed process and every byte it reads
  /// is a byte read under that process's rules. An unreadable path omits the key rather
  /// than failing the request: the name is still worth returning, and a photo can be
  /// referenced before it has been downloaded.
  package static func serialize(v1 card: NicknameInfo) -> [String: JSONValue] {
    var data: [String: JSONValue] = [:]
    if let name = card.name { data["name"] = .string(name) }
    if let avatar = avatar(of: card) { data["avatar"] = .string(avatar) }
    return data
  }

  /// The contact card as `GET /api/v2/icloud/contact` sends it: every key, `null` where the
  /// card has no value, and `has_shared_nickname`, which v1 cannot express.
  package static func serialize(_ card: NicknameInfo) -> ContactCardResponse {
    ContactCardResponse(
      handle: card.handle, name: card.name, hasSharedNickname: card.hasSharedNickname,
      avatar: avatar(of: card))
  }

  /// The card's photo, base64, or nil when it has none or the file cannot be read.
  private static func avatar(of card: NicknameInfo) -> String? {
    guard let path = card.avatarPath, let bytes = FileManager.default.contents(atPath: path)
    else { return nil }
    return bytes.base64EncodedString()
  }

  /// `GET /api/v1/icloud/account`'s `data`, as the reference sends it.
  ///
  /// A static beside `serialize(v1:)` for the same reason: the shape is the contract and
  /// a test has to be able to reach it without a helper. `AccountWireShapeTests` diffs it
  /// against `Fixtures/http/get_api_v1_icloud_account-5baa61-200.json`.
  package static func serialize(_ info: AccountInfo) -> [String: JSONValue] {
    func aliases(_ values: [AccountAlias]) -> JSONValue {
      .array(
        values.map { alias in
          var object: [String: JSONValue] = ["Alias": .string(alias.alias)]
          // Omitted rather than nulled when IMCore did not describe the alias, which is
          // what the helper's own `{"Alias": …}` fallback produces.
          if let status = alias.status { object["Status"] = .int(status) }
          if let visible = alias.isUserVisible { object["IsUserVisible"] = .bool(visible) }
          return .object(object)
        })
    }

    return [
      "apple_id": info.appleId.map(JSONValue.string) ?? .null,
      "account_name": info.accountName.map(JSONValue.string) ?? .null,
      "active_alias": info.activeAlias.map(JSONValue.string) ?? .null,
      "aliases": aliases(info.aliases),
      "vetted_aliases": aliases(info.vettedAliases),
      "login_status_message": info.loginStatusMessage.map(JSONValue.string) ?? .null,
      "sms_forwarding_enabled": .bool(info.smsForwardingEnabled),
      "sms_forwarding_capable": .bool(info.smsForwardingCapable),
    ]
  }

  /// `/api/v2/icloud/sync`'s `data`, for both the read and the request.
  ///
  /// Every key is always present. The three `IMCloudKitSyncState` fields are `null` when the
  /// helper could not read them, which is "this Mac could not say" and is distinct from
  /// `false`. `last_sync_at` is epoch milliseconds, the convention for a value that is not a
  /// TypeORM entity.
  package static func serialize(_ state: CloudSyncState) -> CloudSyncResponse {
    CloudSyncResponse(
      enabled: state.isEnabled,
      syncing: state.isSyncing,
      lastSyncAt: state.lastSyncDate?.epochMilliseconds(rounded: .toNearestOrAwayFromZero),
      paused: state.isPaused,
      failed: state.failed,
      statusText: state.statusText)
  }
}
