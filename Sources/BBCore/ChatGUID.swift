//  ChatGUID
//  Parsing chat GUIDs, and deciding which chat rows a requested GUID names.
//
//  Two databases, two answers
//  --------------------------
//  A chat GUID has always been `<service>;<separator>;<address>`: `iMessage;-;+12025550143`
//  for a direct chat, `iMessage;+;chat123456` for a group.
//
//  **macOS 26 replaced the service prefix with the literal `any`**, and it did so as a
//  MIGRATION, not just for new rows. Verified against a live macOS 26.5.2 chat.db:
//
//      chat rows with an `any;` prefix ........ 479  (100%)
//      chat rows with a legacy prefix .......... 0
//      of those, chats holding pre-2023 messages 325
//
//  and again on 27.0.1: every row `any;`, `chat.guid` declared `UNIQUE`, and no
//  `chat_identifier` on more than one row. So on 26 and later an address has ONE chat row
//  whatever services its messages traveled on, and the service lives in `chat.service_name`
//  and each `message.service`, never in the GUID. A client that cached `iMessage;-;X` before
//  the upgrade must still find `any;-;X`.
//
//  **Before 26 the prefix is what separates two conversations.** A Sonoma or Sequoia database
//  can hold `iMessage;-;X` and `SMS;-;X` as two rows for one address, each with its own
//  messages, and a client asking for one of them is asking for THAT one. Treating every prefix
//  as interchangeable answered an SMS request with the iMessage conversation's messages as
//  well, and sent to it on iMessage.
//
//  The rule
//  --------
//  An OBSERVED prefix carries no service: `any;` names none, and a service is never inferred
//  for a chat the database does not separate. A REQUESTED prefix that names a service is an
//  instruction, honored wherever the database can tell the services apart:
//
//    - `SMS;` or `RCS;` matches that spelling or `any;`, and nothing else. A legacy database
//      with no such row answers "no chat"; it never answers with the iMessage one.
//    - `iMessage;` matches that spelling or `any;`, and falls back to the `SMS;`/`RCS;` rows
//      only when neither exists, the way Messages itself falls back for an address that is
//      not on iMessage.
//    - `any;`, or a prefix that names no service, matches every spelling: nothing was asked.
//
//  `matchPlan()` states that once. `MessageQueryPlan.chatCondition` renders it as SQL and the
//  AppleScript send walks it in order; `ChatGUIDClausePolicyTests` fails the build on a caller
//  that expands a GUID any other way. Finding the row is half of it: Messages can hold both
//  rows as ONE conversation and send it on either service, so `requiredService` is what the
//  send paths check against the chat Messages actually resolved.
//
//  See `.claude/docs/imessage.md`.

import Foundation

/// The iMessage service a send should use.
public enum MessagingService: String, Sendable, CaseIterable {
  case iMessage
  case sms = "SMS"
  case rcs = "RCS"

  /// The `service type` enumerator, which is a bare AppleScript term rather than a string.
  package var appleScriptEnumerator: String {
    switch self {
    case .iMessage: "iMessage"
    case .sms: "SMS"
    case .rcs: "RCS"
    }
  }

  /// Whether a request for this service may go out on another, the way Messages falls back
  /// from iMessage for an address that is not on it. SMS and RCS are instructions.
  package var allowsFallback: Bool { self == .iMessage }

  /// Parses the service half of a chat GUID (`iMessage;-;+1555…`); anything unrecognized is
  /// iMessage.
  package static func parse(_ raw: String?) -> MessagingService {
    guard let raw, !raw.isEmpty else { return .iMessage }
    return MessagingService.allCases.first {
      $0.rawValue.caseInsensitiveCompare(raw) == .orderedSame
    } ?? .iMessage
  }
}

/// A parsed chat GUID.
public struct ChatGUID: Sendable, Equatable, CustomStringConvertible {

  /// The literal macOS 26 uses in place of a service name.
  package static let anyServicePrefix = "any"

  /// `-` for a direct chat, `+` for a group. Unchanged by the macOS 26 migration.
  package enum Separator: String, Sendable, Equatable {
    case direct = "-"
    case group = "+"
  }

  /// Exactly as it appeared in the input, which may be `any`.
  package let servicePrefix: String
  package let separator: Separator
  package let address: String

  package init(servicePrefix: String, separator: Separator, address: String) {
    self.servicePrefix = servicePrefix
    self.separator = separator
    self.address = address
  }

  /// Parses `service;sep;address`. Returns nil for anything not of that shape.
  public init?(_ raw: String) {
    let parts = raw.components(separatedBy: ";")
    guard parts.count >= 3,
      let separator = Separator(rawValue: parts[1])
    else { return nil }

    self.servicePrefix = parts[0]
    self.separator = separator
    // Re-joined: an address can itself contain a semicolon in principle, and splitting
    // it away would silently truncate.
    self.address = parts.dropFirst(2).joined(separator: ";")
  }

  public var description: String { "\(servicePrefix);\(separator.rawValue);\(address)" }

  package var isGroup: Bool { separator == .group }

  /// Whether the prefix is macOS 26's placeholder rather than a real service.
  package var hasAnyServicePrefix: Bool {
    servicePrefix.caseInsensitiveCompare(Self.anyServicePrefix) == .orderedSame
  }

  /// The service the prefix names, or nil when it names none.
  ///
  /// nil for `any` is not a failure; it means "ask `chat.service_name`", where macOS 26 and
  /// later keep the service.
  package var declaredService: MessagingService? {
    guard !hasAnyServicePrefix else { return nil }
    return MessagingService.allCases.first {
      $0.rawValue.caseInsensitiveCompare(servicePrefix) == .orderedSame
    }
  }

  /// The service a send to this GUID must go out on, or nil when it may fall back.
  ///
  /// `SMS` and `RCS` are instructions that cannot be substituted; `iMessage` is a preference
  /// Messages itself falls back from, and `any` names nothing. See the header.
  package var requiredService: MessagingService? {
    guard let declaredService, !declaredService.allowsFallback else { return nil }
    return declaredService
  }

  /// The comparison key: separator and address, with the service prefix dropped.
  ///
  /// What makes `iMessage;-;X` and `any;-;X` one CONVERSATION to a person; the Home screen's
  /// activity lists merge on it. It is not a lookup rule: a requested GUID is resolved
  /// through `matchPlan()`, which honors the service it names.
  package var identityKey: String {
    "\(separator.rawValue);\(address.lowercased())"
  }

  package func with(servicePrefix: String) -> ChatGUID {
    ChatGUID(servicePrefix: servicePrefix, separator: separator, address: address)
  }

  /// Every prefix spelling of this GUID, the caller's own first, with no regard for the
  /// service it names.
  ///
  /// Not a lookup rule: a request is resolved through `matchPlan()`, which honors the
  /// service. This is the set that plan draws from when nothing was asked, and how a test
  /// manufactures the other spellings of a GUID.
  package func lookupCandidates() -> [String] {
    var candidates = [description]
    for prefix in [Self.anyServicePrefix] + MessagingService.allCases.map(\.rawValue)
    where prefix.caseInsensitiveCompare(servicePrefix) != .orderedSame {
      candidates.append(with(servicePrefix: prefix).description)
    }
    return candidates
  }

  /// Which chat rows a request for this GUID names, as the header's rule states it.
  ///
  /// `preferred` always matches. `fallback` matches only when no `preferred` row exists,
  /// which is how an `iMessage;` request reaches an address's SMS conversation on a database
  /// that has no iMessage one, and never reaches it on a database that has both.
  public func matchPlan() -> ChatMatchPlan {
    guard let declared = declaredService else {
      return ChatMatchPlan(preferred: lookupCandidates(), fallback: [])
    }
    // The caller's own spelling; the canonical one when the caller's case differs (SQLite
    // compares `guid` case-sensitively, and the rows carry Apple's spelling); and `any;`,
    // the only spelling a migrated database has.
    var preferred: [String] = []
    for spelling in [
      description,
      with(servicePrefix: declared.rawValue).description,
      with(servicePrefix: Self.anyServicePrefix).description,
    ] where !preferred.contains(spelling) {
      preferred.append(spelling)
    }
    guard declared.allowsFallback else {
      return ChatMatchPlan(preferred: preferred, fallback: [])
    }
    let fallback = MessagingService.allCases.filter { !$0.allowsFallback }.map {
      with(servicePrefix: $0.rawValue).description
    }
    return ChatMatchPlan(preferred: preferred, fallback: fallback)
  }
}

/// The chat rows a requested GUID names; see `ChatGUID.matchPlan()`.
public struct ChatMatchPlan: Sendable, Equatable {
  /// Spellings that match whenever a row carries them.
  package let preferred: [String]
  /// Spellings that match only when no `preferred` row exists. Empty unless the request
  /// named iMessage.
  package let fallback: [String]

  package init(preferred: [String], fallback: [String]) {
    self.preferred = preferred
    self.fallback = fallback
  }

  /// Every spelling, in the order a backend that can try only one at a time should try
  /// them: the preferred ones first, so a fallback is reached only when they all miss.
  public var inOrder: [String] { preferred + fallback }
}

extension ChatGUID {

  /// Whether two GUIDs name the same conversation, ignoring the service prefix.
  ///
  /// For GUIDs this server OBSERVED (a row it read back, a send it is matching), where
  /// `any;` and a legacy spelling must agree. Not for resolving a request: that is
  /// `matchPlan()`, because a request's prefix can be an instruction.
  package static func sameChat(_ lhs: String, _ rhs: String) -> Bool {
    guard let left = ChatGUID(lhs), let right = ChatGUID(rhs) else {
      return lhs.caseInsensitiveCompare(rhs) == .orderedSame
    }
    return left.identityKey == right.identityKey
  }
}
