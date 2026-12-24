//  IMCoreBridge+Identity
//  Who this Mac is and who it can reach: availability checks, the account, aliases
//  and nicknames. `HandleAvailability` and `AccountAccess`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  /// Forces an IDS refresh rather than reading `IMHandle.IDStatus`. That cached value is 0
  /// (UNKNOWN) until something asks IDS, and an earlier pass of this port read it directly,
  /// so a real iMessage address came back unavailable and a client would send it as SMS.
  /// Verified live: the cached read returned false for an address that is on iMessage.
  package func checkIMessageAvailability(address: String) async throws -> Bool {
    try await IMCoreQueries.idsStatus(address: address, service: "com.apple.madrid")
  }

  /// A DIFFERENT IDS service from iMessage, and that is the whole content of this method.
  /// An earlier pass delegated to `checkIMessageAvailability`, which answers a different
  /// question: an address can be on one service and not the other.
  package func checkFaceTimeAvailability(address: String) async throws -> Bool {
    try await IMCoreQueries.idsStatus(
      address: address, service: "com.apple.private.alloy.facetime.multi")
  }

  /// `IMHandleAvailabilityManager`, refreshed then read, not a `focusStatus` property on
  /// the handle, which an earlier pass invented and which does not exist.
  package func checkFocusStatus(address: String) async throws -> String {
    guard let handle = try IMAccountController.handle(for: address) else {
      throw PrivateAPIError.rejectedByMessages(reason: "no handle for \(address)")
    }
    let availability = try await IMCoreQueries.focusStatus(handle: handle.object)
    return FocusStatus.wireValue(availability: availability)
  }

  /// The first ACTIVE account, not the first account: a Mac signed out of iMessage still
  /// has an account object, and reporting its login as the user's identity is how a client
  /// ends up showing an address that cannot send anything.
  package func accountInfo() async throws -> AccountInfo {
    try translating {
      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMAccountController")
      // `activeIMessageAccount`, which is what the ObjC helper asked for, rather than the
      // first of `activeAccounts`. The two are not the same list: the SMS account is also
      // active, and `activeAccounts.first` is whichever IMCore happens to order first.
      // Falls back to `activeAccounts.first` so a release that drops the accessor still
      // answers.
      let account =
        IMCoreRuntime.readObject(controller, "activeIMessageAccount")
        ?? IMCoreRuntime.readObjects(controller, "activeAccounts").first
      guard let account else {
        throw PrivateAPIError.rejectedByMessages(
          reason:
            "no active iMessage account: this Mac is signed out of Messages"
        )
      }
      // A SEPARATE account, and the only place the forwarding flags live. Optional: a Mac
      // with no SMS account reports both as false, which is what the ObjC helper's
      // `?: FALSE` produced for the same case.
      let smsAccount = IMCoreRuntime.readObject(controller, "activeSMSAccount")

      // Each alias string, enriched into the object the wire carries.
      //
      // IMCore hands back plain strings; `_aliasInfoForAlias:` turns one into
      // `{Alias, Status, IsUserVisible}`. The ObjC helper did exactly this, and its
      // fallback — the bare `{"Alias": …}` — is reproduced too, because an alias IMCore
      // will not describe still has to reach the client under the key it reads.
      let aliasObjects: (String) -> [AccountAlias] = { selector in
        IMCoreRuntime.readObjects(account, selector)
          .compactMap { $0 as? String }
          .map { alias in
            guard
              let info =
                IMCoreRuntime.readObject(
                  account, "_aliasInfoForAlias:", alias),
              let dictionary = info as? [String: Any]
            else {
              return AccountAlias(alias: alias)
            }
            return AccountAlias(
              // The dictionary's own `Alias` where it has one, so a canonicalized form
              // IMCore prefers wins over the string we looked it up by.
              alias: dictionary[WireKey.aliasName.rawValue] as? String ?? alias,
              status: (dictionary[WireKey.aliasStatus.rawValue] as? NSNumber)?.intValue,
              isUserVisible: (dictionary[WireKey.aliasIsUserVisible.rawValue] as? NSNumber)?
                .boolValue
            )
          }
      }
      let aliases = aliasObjects("aliases")

      return AccountInfo(
        // `strippedLogin` drops the `E:` / `P:` service prefix IMCore carries
        // internally; `login` keeps it, and a client displaying `E:me@example.com`
        // looks broken.
        appleId: IMCoreRuntime.readString(account, "strippedLogin")
          ?? IMCoreRuntime.readString(account, "login"),
        // The PERSON's name, off the login handle, not the account's display name: that
        // one is the active alias and is reported separately below.
        accountName: IMCoreRuntime.readObject(account, "loginIMHandle")
          .flatMap { IMCoreRuntime.readString($0, "fullName") },
        activeAlias: IMCoreRuntime.readString(account, "displayName")
          ?? aliases.first?.alias,
        aliases: aliases,
        vettedAliases: aliasObjects("vettedAliases"),
        loginStatusMessage: IMCoreRuntime.readString(account, "loginStatusMessage"),
        smsForwardingEnabled:
          smsAccount
          .flatMap { IMCoreRuntime.readBool($0, "allowsSMSRelay") } ?? false,
        smsForwardingCapable:
          smsAccount
          .flatMap { IMCoreRuntime.readBool($0, "isSMSRelayCapable") } ?? false
      )
    }
  }

  /// A nickname is the name and photo someone chose to share, which is distinct from
  /// anything in Contacts. Not having one is the common case, so an absent nickname is an
  /// empty result rather than an error.
  ///
  /// **Two selectors, chosen by whether an address was given.** A nil address means the
  /// LOCAL user's own card (the shape `icloud.contactCard` returns by default, and the one
  /// the reference server's fixture records) and the controller exposes that as
  /// `personalNickname` rather than as a lookup of one's own handle.
  ///
  /// Both return an **`IMNickname` object, not a dictionary.** Subscripting the result of
  /// `currentNicknameForHandleIDs:` as `[String: Any]` and reading `entry["name"]` cannot
  /// work: the values are objects, so every lookup returns nil and the method reports "no
  /// shared nickname" for everyone. The properties are read through `IMCoreRuntime` here,
  /// verified against the live class:
  ///
  ///     IMNickname       displayName, firstName, lastName, handle, avatar
  ///     IMNicknameAvatarImage   imageFilePath, imageExists, hasImage
  ///
  /// See `docs/headers/macos-26.6.2/IMNickname.h`.
  package func nicknameInfo(for address: String?) async throws -> NicknameInfo {
    try translating {
      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMNicknameController")

      // `nicknameForHandleIDs:` takes an ARRAY OF STRINGS. Its sibling
      // `nicknameForHandle:` takes an `IMHandle` OBJECT, and handing it a string raises
      // `-[Swift.__StringStorage ID]: unrecognized selector`; measured, and contained by
      // `IMCoreRuntime` rather than terminating Messages, which is what that layer is for.
      var nickname: AnyObject?
      if let address {
        let found = try IMCoreRuntime.invoke(
          controller, "nicknameForHandleIDs:", [[address]]
        )
        // Keyed by handle when several are requested, and a bare nickname when one is;
        // both spellings are accepted rather than assuming which.
        if let byHandle = found as? [String: AnyObject] {
          nickname = byHandle[address] ?? byHandle.values.first
        } else {
          nickname = found as AnyObject?
        }
      } else {
        nickname = try IMCoreRuntime.invoke(controller, "personalNickname", []) as AnyObject?
      }
      guard let nickname else {
        return NicknameInfo(handle: address, name: nil, hasSharedNickname: false)
      }

      // `displayName` is what Messages shows. Falling back to the name components rather
      // than to nil: a card can carry a first and last name with no composed display name,
      // and reporting "no nickname" for one would be wrong.
      let display = IMCoreRuntime.readString(nickname, "displayName")
      let first = IMCoreRuntime.readString(nickname, "firstName")
      let last = IMCoreRuntime.readString(nickname, "lastName")
      let composed = [first, last].compactMap { $0 }.joined(separator: " ")
      let name = display ?? (composed.isEmpty ? nil : composed)

      // The avatar is a separate object, and it may exist while its file does not: the
      // photo is fetched lazily, so a card can name a path nothing has downloaded yet.
      // `imageExists` is checked so the server is not handed a path it cannot read.
      var avatarPath: String?
      if let avatar = IMCoreRuntime.readObject(nickname, "avatar"),
        IMCoreRuntime.readBool(avatar, "imageExists") ?? false
      {
        avatarPath = IMCoreRuntime.readString(avatar, "imageFilePath")
      }

      return NicknameInfo(
        handle: address ?? IMCoreRuntime.readString(nickname, "handle"),
        name: name,
        hasSharedNickname: name != nil || avatarPath != nil,
        avatarPath: avatarPath
      )
    }
  }

  /// On the CONTROLLER, taking the chat, not a property of the chat. Asking the chat
  /// reports it as unavailable on this macOS when it is not.
  package func shouldOfferNicknameSharing(chat: ChatIdentifier) async throws -> Bool {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: chat.rawValue)
      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMNicknameController")
      let result = try IMCoreRuntime.invoke(
        controller, "shouldOfferNicknameSharingForChat:", [conversation.object]
      )
      return (result as? NSNumber)?.boolValue ?? false
    }
  }

  /// FOUR selector generations, newest first, because Apple has changed the ARITY rather
  /// than the name. The two the reference knows about (`whitelistHandlesForNicknameSharing:`
  /// and the two-argument `allowHandlesForNicknameSharing:forChat:`) are **absent on all
  /// three dumped releases**: `IMNicknameController.h` carries only the four- and
  /// three-argument forms on 14.6.1, 15.6.1 and 26.5.2 alike. A method that tries only those
  /// two reports `unavailableOnThisOS` on every release this server supports. The bottom
  /// two rungs stay as a floor for a release nobody has dumped; nothing measured reaches
  /// them.
  ///
  ///   macOS 26   …ForNicknameSharing:forChat:fromHandle:forceSend:
  ///   macOS 26   …ForNicknameSharing:fromHandle:forceSend:      (no chat scope)
  ///   older      …ForNicknameSharing:forChat:
  ///   oldest     whitelistHandlesForNicknameSharing:forChat:
  ///
  /// `fromHandle:` is **this Mac's own handle**, not a participant's: it is the "from" of
  /// the share. That it is an `IMHandle` and not a handle-ID string was read off the
  /// disassembly rather than guessed: the local method converts every OTHER handle argument
  /// with `_handleIDsForHandle:` before forwarding to
  /// `IMDaemonAnyProtocol.allowHandleIDsForNicknameSharing:onChatGUIDs:fromHandle:forceSend:`,
  /// and the daemon's parameter names record each of those conversions: `allowHandles` →
  /// `allowHandleIDs`, `forChat` → `onChatGUIDs`. `fromHandle:` keeps its name across the
  /// boundary, so it keeps its type.
  ///
  /// `forceSend:` is false. True re-sends a nickname the recipient already has, which is
  /// not what a client asking to share one is asking for.
  package func shareNickname(chat: ChatIdentifier) async throws {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: chat.rawValue)
      let participants =
        IMCoreRuntime.readObjects(
          conversation.object, "participants"
        )
      guard !participants.isEmpty else {
        throw PrivateAPIError.rejectedByMessages(reason: "that conversation has no participants")
      }

      // NSNull, not a skipped argument: the modern selectors take `fromHandle:`
      // positionally, and IMCore forwards it without messaging it, so an explicit nil
      // is a valid "no local handle" rather than a crash waiting to happen.
      let sender: Any = IMAccountController.loginHandle() ?? NSNull()
      let force = NSNumber(value: false)

      let candidates: [(String, [Any])] = [
        (
          "allowHandlesForNicknameSharing:forChat:fromHandle:forceSend:",
          [participants, conversation.object, sender, force]
        ),
        (
          "allowHandlesForNicknameSharing:fromHandle:forceSend:",
          [participants, sender, force]
        ),
        (
          "allowHandlesForNicknameSharing:forChat:",
          [participants, conversation.object]
        ),
        (
          "whitelistHandlesForNicknameSharing:forChat:",
          [participants, conversation.object]
        ),
      ]

      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMNicknameController")
      let (selector, arguments) = try IMCoreRuntime.requireResponding(
        controller, among: candidates)
      try IMCoreRuntime.invoke(controller, selector, arguments)
    }
  }

  /// One selector on every dumped release, 14.6.1 through 27.0.1, taking the participants'
  /// `IMHandle`s as `allowHandlesForNicknameSharing:…` does: the daemon's counterpart is
  /// `denyHandleIDsForNicknameSharing:`, the same handle-to-ID conversion `shareNickname`
  /// documents. Asked through a ladder of one so a release that drops it answers
  /// `unavailableOnThisOS` rather than raising inside Messages.
  package func denyNickname(chat: ChatIdentifier) async throws {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: chat.rawValue)
      let participants = IMCoreRuntime.readObjects(conversation.object, "participants")
      guard !participants.isEmpty else {
        throw PrivateAPIError.rejectedByMessages(reason: "that conversation has no participants")
      }
      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMNicknameController")
      let (selector, arguments) = try IMCoreRuntime.requireResponding(
        controller, among: [("denyHandlesForNicknameSharing:", [participants])])
      try IMCoreRuntime.invoke(controller, selector, arguments)
    }
  }

  /// `IMAccount` has no `setActiveAlias:`, and looking for one is the wrong search: the
  /// active sending alias IS the account's display name, which the reference sets directly.
  /// A dump of `IMAccount` confirms `setDisplayName:` is present.
  package func modifyActiveAlias(_ alias: String) async throws {
    try translating {
      let controller = try IMCoreRuntime.sharedInstance(ofClass: "IMAccountController")
      guard let account = try IMCoreRuntime.send(controller, "activeIMessageAccount") else {
        throw PrivateAPIError.rejectedByMessages(
          reason:
            "no active iMessage account: this Mac is signed out of Messages"
        )
      }
      // Refused rather than set to something the account does not own: an alias that
      // is not on the account is silently ignored by Messages, so the caller would see
      // success and no change.
      let aliases = IMCoreRuntime.readObjects(account, "aliases")
        .compactMap { $0 as? String }
      guard aliases.isEmpty || aliases.contains(alias) else {
        throw PrivateAPIError.invalidRequest(
          "\(alias) is not one of this account's aliases"
        )
      }
      try IMCoreRuntime.invoke(account, "setDisplayName:", [alias])
    }
  }

  /// `IMCloudKitHooks`, plus `IMCloudKitSyncState` where it can be read. See `IMCloudSync`.
  package func cloudSyncState() async throws -> CloudSyncState {
    try translating { try IMCloudSync.state() }
  }

  /// `-[IMCloudKitHooks startUserInitiatedSync]`: the Sync Now button, without the window.
  package func startCloudSync() async throws -> CloudSyncState {
    try translating {
      try IMCloudSync.start()
      return try IMCloudSync.state()
    }
  }
}
