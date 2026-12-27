//  BBPrivateAPIContract: Identifiers
//  The two opaque identifiers every other type in this module is keyed by.
//
//  Both are `RawRepresentable` wrappers over `String` rather than bare strings, and that is
//  load-bearing rather than decorative: a chat identifier and a message GUID are both
//  strings of similar shape, and the compiler is the only thing that stops one being passed
//  where the other is wanted. They are in their own file because everything else here
//  depends on them and nothing here depends on anything else.

import Foundation

package struct ChatIdentifier: Hashable, Sendable, Codable, RawRepresentable,
  CustomStringConvertible
{
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }

  /// Group chats use the `;+;` infix; direct messages use `;-;`.
  package var isGroup: Bool { rawValue.contains(";+;") }

  /// Whether this is shaped like a chat GUID at all: `<service>;<-|+>;<address>`.
  ///
  /// Not a validation of the service or the address, either of which this side has no
  /// business judging (macOS 26 writes the service as `any`, and an address can be a phone
  /// number, an email or a `chat…` room name). It answers one question: could Messages
  /// possibly have a chat under this string?
  ///
  /// It exists because the answer "no" has a specific, common cause worth naming. A
  /// semicolon is a metacharacter in more than one place a GUID travels through — `curl -F`
  /// reads it as the start of a field option and sends only `any` — so a truncated GUID
  /// arrives here as a plausible-looking string that can never match, and the failure reads
  /// as "the chat is missing" rather than "the request was mangled in transit".
  package var isWellFormed: Bool { isGroup || rawValue.contains(";-;") }

  /// The service a SEND to this chat must go out on, or nil when Messages may choose.
  ///
  /// `SMS` or `RCS` when the prefix names one: the caller asked for that conversation and
  /// that service, and on a macOS before 26 Messages can hold an address's iMessage and SMS
  /// conversations as ONE chat that either GUID resolves to, so the chat a GUID finds is not
  /// proof of the service it sends on. `iMessage` is nil because Messages falls back from it
  /// on its own; `any` names nothing. The server's `ChatGUID.requiredService` states the
  /// same rule over its own type; the helper cannot link BBCore, so the rule is here too and
  /// `RequestedServiceTests` holds the two to the same answers.
  package var requiredService: String? {
    // swiftlint:disable:next chat_guid_parsing - ChatGUID.requiredService's copy; no BBCore here
    guard let prefix = rawValue.split(separator: ";", maxSplits: 1).first else { return nil }
    return Self.strictServices.first {
      $0.caseInsensitiveCompare(String(prefix)) == .orderedSame
    }
  }

  /// The services a GUID's prefix can require. Spelled as Messages spells `serviceName`.
  package static let strictServices = ["SMS", "RCS"]

  /// Why a send to this chat must not go through a chat on `chatService`, or nil when it
  /// may.
  ///
  /// The decision the helper makes before every send, kept pure so a test can ask it what a
  /// live Messages cannot be made to show here. `chatService` is the resolved chat's
  /// `account.serviceName`; nil (unreadable) refuses a request that named a service, because
  /// sending without knowing is exactly the substitution being prevented.
  package func refusal(sendingOn chatService: String?) -> String? {
    guard let required = requiredService else { return nil }
    if let chatService, chatService.caseInsensitiveCompare(required) == .orderedSame {
      return nil
    }
    return "\(rawValue) asks for \(required), and Messages holds this conversation on "
      + "\(chatService ?? "an unknown service"), so nothing was sent. \(required) needs "
      + "Text Message Forwarding from an iPhone; to send on whatever service Messages "
      + "chooses, use the chat's iMessage GUID."
  }
}

package struct MessageGUID: Hashable, Sendable, Codable, RawRepresentable, CustomStringConvertible {
  package let rawValue: String
  package init(rawValue: String) { self.rawValue = rawValue }
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }
}

/// A conversation the helper has just created, and the message it sent into it.
///
/// **Two identifiers, each named.** The reference helper answered a create with the GUID
/// of the first MESSAGE; this one creates the chat directly and knows the chat's GUID. A
/// server that reads one as the other waits for a row that never comes, and fails a create
/// after Messages has already sent into the new chat, so a retry sends twice.
package struct NewChat: Codable, Sendable, Equatable {
  package let chat: ChatIdentifier
  /// The first message, when the create sent one. Nil for a create with no message.
  package let firstMessage: MessageGUID?

  package init(chat: ChatIdentifier, firstMessage: MessageGUID?) {
    self.chat = chat
    self.firstMessage = firstMessage
  }
}
