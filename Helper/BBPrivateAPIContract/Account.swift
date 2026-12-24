//  BBPrivateAPIContract: Account
//  The sending account: its addresses, its display name and its nickname.
//
//  These shapes are transcribed from what the Objective-C helper sent rather than from what
//  IMCore exposes, because a client reads them positionally and a thinner payload is a crash
//  rather than a smaller response. Each type's header says which recorded fixture pins it.

import Foundation

/// One address the account can send from, as the wire carries it.
///
/// **An OBJECT, not a string, and the capitalized keys are the contract.** IMCore's
/// `aliases` and `vettedAliases` are arrays of plain strings; the ObjC helper enriched each
/// one through `[account _aliasInfoForAlias:]` before sending it, and the recorded
/// `get_api_v1_icloud_account-5baa61-200.json` shows the result: `{"Alias", "Status",
/// "IsUserVisible"}`. The client's profile panel reads `e['Alias']` off every element, so
/// a bare string there is not a thinner payload — it is a crash,
/// `type 'String' is not a subtype of type 'int' of 'index'`, because Dart's `String.[]`
/// takes an integer.
///
/// `status` and `isUserVisible` are optional because the helper's own fallback omits them:
/// when `_aliasInfoForAlias:` answers nil it sends `{"Alias": <the string>}` alone.
package struct AccountAlias: Codable, Sendable, Equatable {
  package let alias: String
  package let status: Int?
  package let isUserVisible: Bool?

  package init(alias: String, status: Int? = nil, isUserVisible: Bool? = nil) {
    self.alias = alias
    self.status = status
    self.isUserVisible = isUserVisible
  }
}

package struct AccountInfo: Codable, Sendable, Equatable {
  package let appleId: String?
  /// The person's name, from `[[account loginIMHandle] fullName]`. Not the Apple ID.
  package let accountName: String?
  package let activeAlias: String?
  package let aliases: [AccountAlias]
  package let vettedAliases: [AccountAlias]
  /// `[account loginStatusMessage]` — "Connected" and friends. The app renders it verbatim
  /// and compares it to `"Connected"` to color its indicator.
  package let loginStatusMessage: String?
  /// Both read from the SMS account rather than the iMessage one, which is a separate
  /// `IMAccount`: `activeSMSAccount`, not `activeIMessageAccount`.
  package let smsForwardingEnabled: Bool
  package let smsForwardingCapable: Bool

  package init(
    appleId: String?,
    accountName: String? = nil,
    activeAlias: String?,
    aliases: [AccountAlias],
    vettedAliases: [AccountAlias],
    loginStatusMessage: String? = nil,
    smsForwardingEnabled: Bool = false,
    smsForwardingCapable: Bool = false
  ) {
    self.appleId = appleId
    self.accountName = accountName
    self.activeAlias = activeAlias
    self.aliases = aliases
    self.vettedAliases = vettedAliases
    self.loginStatusMessage = loginStatusMessage
    self.smsForwardingEnabled = smsForwardingEnabled
    self.smsForwardingCapable = smsForwardingCapable
  }
}

/// A shared contact card: the name and photo someone chose to share, which is distinct
/// from anything in Contacts.
///
/// `handle` is nil for the LOCAL user's own card, which is what `icloud.contactCard`
/// returns when no address is given. That case is not a degenerate one: it is the request
/// the reference server's fixture records.
package struct NicknameInfo: Codable, Sendable, Equatable {
  package let handle: String?
  package let name: String?
  package let hasSharedNickname: Bool
  /// Where Messages keeps the shared photo, or nil when there is none.
  ///
  /// A PATH rather than the bytes, matching the reference implementation: the file lives on
  /// the same Mac, the server already requires Full Disk Access, and an avatar is large
  /// enough that routing it through the helper socket would be paid on every call. The
  /// server reads it and base64-encodes it; see `SystemHandlers`.
  package let avatarPath: String?

  package init(
    handle: String?, name: String?, hasSharedNickname: Bool, avatarPath: String? = nil
  ) {
    self.handle = handle
    self.name = name
    self.hasSharedNickname = hasSharedNickname
    self.avatarPath = avatarPath
  }
}
