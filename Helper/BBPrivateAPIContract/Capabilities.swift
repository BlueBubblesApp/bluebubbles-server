//  BBPrivateAPIContract: Capabilities
//  What decides whether a version-dependent feature exists, spelled once for both sides.
//
//  The server's capability catalog (`PrivateAPICapability`) names, for each feature, the
//  class or selector that decides it, so a test can check the declared macOS minimum against
//  the header dumps. The helper needs the same spellings for the opposite reason: it is the
//  one place that can ASK the running Messages whether they resolve. With the selectors
//  written twice (the catalog's evidence and the helper's own ladder), a rename fixed in one
//  left the other describing a release that no longer exists.
//
//  So the spellings live here. The catalog's entries for these features take their evidence
//  from `HelperCapability`, the edit ladder in the helper takes its rungs from
//  `EvidenceSelectors`, and the helper reports, when it registers, which capabilities resolved
//  in the process it is running in (`HelperCapabilityReport`). The server gates on that report,
//  and falls back to the catalog's version table only when no helper has reported.
//
//  Foundation only: this is compiled into Messages.app.

import Foundation

/// What decides whether a capability exists, in terms a header dump can answer and the
/// running helper can check.
///
/// Not a version number: a version number is the CONCLUSION. Stating the evidence instead is
/// what lets the drift test re-derive the conclusion from `docs/headers/` and catch a wrong
/// one, and what lets the helper ask the running Messages directly.
package enum CapabilityEvidence: Sendable, Hashable {
  /// The whole class is absent below the minimum: `IMEmojiTapback`, `IMStickerTapback`.
  /// Apple added the feature; there is nothing to ladder onto.
  case classExists(String)
  /// The class is present throughout and only this selector arrived later.
  case selectorExists(String, onClass: String)
  /// A LADDER: the feature exists wherever any one of these spellings does.
  ///
  /// Needed because a laddered capability has no single selector present on every release:
  /// that is what laddering means. Editing a message is on every supported macOS, but under
  /// three different names, so asking about any one of them would report it missing
  /// somewhere it works. Checking the set makes the ladder itself testable: if a future
  /// release drops every rung, this fails instead of the feature quietly vanishing.
  case anySelectorExists([String], onClass: String)
  /// **No header dump can answer this one**, and the string says why.
  ///
  /// The drift test skips these and asserts the reason is non-empty, so adding one is a
  /// deliberate act rather than a way to quiet a failure. The helper reports nothing for one.
  case notVisibleInHeaders(reason: String)
}

/// Selector spellings that are both a capability's evidence and a helper call site's
/// selector. Spelled once, here, so the selector the helper calls is the selector its
/// capability report and the drift test look for: two spellings of one selector can drift,
/// and the report then measures something the call does not use.
package enum EvidenceSelectors {
  /// `-[IMChat editMessage…]`, newest first: macOS 26, then 14 and 15, then the oldest
  /// spelling. Apple's "Compatability" is not a typo on our part: a corrected spelling is a
  /// selector that does not exist.
  package static let editMessage = [
    "editMessageItem:atPartIndex:withNewPartText:newPartTranslation:backwardCompatabilityText:",
    "editMessageItem:atPartIndex:withNewPartText:backwardCompatabilityText:",
    "editMessage:atPartIndex:withNewPartText:backwardCompatabilityText:",
  ]

  /// `+[IMMessage …]`: the call a poll vote is built with.
  package static let pollVote =
    "customAcknowledgementMessageWithPayloadData:associatedMessageGUID:balloonBundleID:"
    + "messageSummaryInfo:threadIdentifier:"

  /// `-[IMChat …]`: refetches a chat's transcript background.
  package static let refetchChatBackground = "refetchLocalTranscriptBackgroundAssetIfNecessary"

  /// `-[IMChat …]`: accepts an unknown sender, optionally saving them to Contacts.
  package static let markKnownAndSaveInContacts = "markAsKnownAndSaveInContacts:completion:"
}

/// Class names that are both a capability's evidence and a helper call site's class, for
/// the reason `EvidenceSelectors` gives.
package enum EvidenceClasses {
  package static let emojiTapback = "IMEmojiTapback"
  package static let stickerTapback = "IMStickerTapback"
  package static let sendLaterPluginInfo = "CKSendLaterPluginInfo"
}

/// A capability the Messages helper checks in its own process and reports at registration.
///
/// The raw values are the catalog's capability ids, which is how the server pairs a report
/// with an entry. Only capabilities whose evidence lives in what Messages always loads
/// (IMCore, IMSharedUtilities, ChatKit) are here: a class that is merely not LOADED in
/// Messages would report absent on a release that has it.
package enum HelperCapability: String, Sendable, CaseIterable {
  case editMessage = "edit-message"
  case emojiReactions = "emoji-reactions"
  case stickerReactions = "sticker-reactions"
  case sendLater = "send-later"
  case textFormatting = "text-formatting"
  case polls
  case chatBackgrounds = "chat-backgrounds"
  case screenUnknownSenders = "screen-unknown-senders"

  /// The class or selector whose presence is the capability.
  package var evidence: CapabilityEvidence {
    switch self {
    case .editMessage:
      .anySelectorExists(EvidenceSelectors.editMessage, onClass: "IMChat")
    case .emojiReactions:
      .classExists(EvidenceClasses.emojiTapback)
    case .stickerReactions:
      .classExists(EvidenceClasses.stickerTapback)
    case .sendLater:
      .classExists(EvidenceClasses.sendLaterPluginInfo)
    case .textFormatting:
      // SENDING formatting is attribute names on the attributed body, which this Mac writes
      // on any release. What arrived in macOS 15 is Messages being able to APPLY a style,
      // and its own key command for doing so is the marker: `CKChatController` is present
      // on all three releases and only carries this selector from 15.
      .selectorExists("keyCommandApplyTextStyle:", onClass: "CKChatController")
    case .polls:
      // The call a vote is built with, rather than `IMPollHelper`: that class decides
      // nothing the helper does, and macOS 27 renamed it with polls still working.
      .selectorExists(EvidenceSelectors.pollVote, onClass: "IMMessage")
    case .chatBackgrounds:
      .selectorExists(EvidenceSelectors.refetchChatBackground, onClass: "IMChat")
    case .screenUnknownSenders:
      .selectorExists(EvidenceSelectors.markKnownAndSaveInContacts, onClass: "IMChat")
    }
  }

  /// What this capability needs, for `PrivateAPIError.unavailableOnThisOS`'s `requires`:
  /// derived from the evidence, so the sentence names what the helper actually looked for.
  package var requirement: String {
    switch evidence {
    case .classExists(let name): name
    case .selectorExists(let selector, let owner): "-[\(owner) \(selector)]"
    case .anySelectorExists(let selectors, let owner):
      "one of " + selectors.map { "-[\(owner) \($0)]" }.joined(separator: ", ")
    case .notVisibleInHeaders(let reason): reason
    }
  }
}

/// What a helper found when it checked each `HelperCapability` in its own process.
///
/// Carried in the registration `ping` under `capabilities`, as an object from capability id
/// to whether it resolved. A capability the report does not mention is one the helper did
/// not check, which is not the same as one it found missing: `subscript` answers nil for it,
/// and the server falls back to the catalog's version table.
package struct HelperCapabilityReport: Sendable, Equatable {
  package let resolved: [HelperCapability: Bool]

  package init(resolved: [HelperCapability: Bool]) {
    self.resolved = resolved
  }

  package subscript(capability: HelperCapability) -> Bool? { resolved[capability] }

  /// The registration's form: capability id to whether it resolved.
  package var wire: [String: Bool] {
    Dictionary(uniqueKeysWithValues: resolved.map { ($0.key.rawValue, $0.value) })
  }

  /// Reads the registration's form. An id this side does not know is skipped rather than
  /// refused: a capability added on one side is simply not consulted by the other.
  package init(wire ids: [String: Bool]) {
    var resolved: [HelperCapability: Bool] = [:]
    for (id, flag) in ids {
      guard let capability = HelperCapability(rawValue: id) else { continue }
      resolved[capability] = flag
    }
    self.init(resolved: resolved)
  }
}

/// One IMCore read that met a selector this macOS does not have.
///
/// What `HelperCapabilityReport` cannot see. That report asks, at registration, about the
/// capabilities a gate decides on; this names the getters the helper went to READ and found
/// absent while serving a request. A renamed getter does not fail the request that reads
/// it: the field it supplies falls back to its default (`false`, nil, an empty list), which
/// is plausible and wrong. Naming the selector is what makes that fallback visible.
///
/// `selector` is nil when the CLASS itself is absent. A selector present in a different
/// shape (a property that now answers a scalar where an object was read) is reported as
/// missing too: the selector the helper was written against is gone either way.
package struct HelperMissingSelector: Sendable, Hashable, Comparable, CustomStringConvertible {
  package let className: String
  package let selector: String?

  package init(className: String, selector: String?) {
    self.className = className
    self.selector = selector
  }

  /// `IMChat isFiltered`, or `IMFMFSession (class)` for an absent class. Names only, never
  /// a value, so it is safe in any log line.
  package var description: String {
    selector.map { "\(className) \($0)" } ?? "\(className) (class)"
  }

  package static func < (lhs: Self, rhs: Self) -> Bool {
    (lhs.className, lhs.selector ?? "") < (rhs.className, rhs.selector ?? "")
  }
}

/// Every `HelperMissingSelector` a helper has recorded since its process started.
///
/// Carried under `missingSelectors` in the registration `ping` (what was recorded before
/// this connection) and in every `heartbeat` reply (what was recorded since), as an array of
/// `{class, selector}` objects, and omitted while empty. Cumulative rather than a delta, so a
/// lost reply or a restarted server loses nothing: the next one carries the whole list. Small
/// by construction, one entry per selector however often it is read.
package struct HelperMissingSelectorReport: Sendable, Equatable {
  package let selectors: [HelperMissingSelector]

  package init(selectors: [HelperMissingSelector]) {
    self.selectors = Array(Set(selectors)).sorted()
  }

  package var isEmpty: Bool { selectors.isEmpty }

  /// The wire form, or nil when there is nothing to report, so the key is omitted.
  package var wire: [WireObject]? {
    guard !selectors.isEmpty else { return nil }
    return selectors.map(\.wire)
  }

  /// Reads the list under `key` of `reader`; an absent list is an empty report.
  package init(field key: WireKey, of reader: WireReader) throws {
    self.init(
      selectors: reader.contains(key)
        ? try reader.decodeList(key, as: HelperMissingSelector.self) : [])
  }
}

extension HelperMissingSelector: WireCodable {
  package var wire: WireObject { [.className: className, .selector: selector] }

  package init(wire: WireReader) throws {
    self.init(
      className: try wire.string(.className),
      // Absent when the class itself is missing.
      selector: try wire.optionalString(.selector))
  }
}
