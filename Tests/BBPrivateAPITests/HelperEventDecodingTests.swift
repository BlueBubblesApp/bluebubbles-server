//  HelperEventDecodingTests
//  The typing and alias-removal events: which names the server reads, what each decodes to,
//  and what a frame that does not fit becomes.
//
//  The event names are the vocabulary a helper and the server agree on, and they are the
//  names the reference helper sends too (`started-typing`, `stopped-typing`,
//  `aliases-removed`). There is ONE spelling per event: a frame under any other name is
//  unknown and dropped, never guessed at, and a frame whose fields do not decode is refused by
//  the contract and dropped by the transport. A tolerance added on either side would let the
//  two drift apart with nothing failing, so these pin the absence of one as well.
//
//  FaceTime and FindMy have their own suites (`FaceTimeCallStatusTests`,
//  `FindMyEventDecodingTests`).
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPIContract
import Foundation
import Testing

@testable import BBPrivateAPI

@Suite("Helper event decoding")
struct HelperEventDecodingTests {

  static let chat = "any;-;someone@example.com"

  /// What the transport does with a frame: an unknown name is nil here and dropped there, a
  /// known one is decoded by the contract (throwing on fields that do not fit) and projected.
  private func decode(_ name: String, _ fields: [String: WireJSON]) throws -> PrivateAPIEvent? {
    guard let known = HelperEventName(rawValue: name) else { return nil }
    return HelperEventDecoder.decode(try HelperEvent(name: known, fields: fields))
  }

  // MARK: - The vocabulary

  /// Every event name, spelled exactly. A rename here is a helper whose events the server
  /// silently stops hearing.
  @Test("The event names are exactly the agreed spellings")
  func vocabulary() {
    #expect(
      Set(HelperEventName.allCases.map(\.rawValue)) == [
        "ping", "started-typing", "stopped-typing", "aliases-removed", "new-findmy-location",
        "ft-call-status-changed",
      ])
  }

  /// No other spelling of a typing event is read: not the client's event name, not a bare
  /// `typing`, not an underscore form. Each is unknown, which the transport drops.
  @Test(
    "A typing event under any other name is not an event the server knows",
    arguments: ["typing", "typing-indicator", "started_typing", "typing-started", "stopped"])
  func otherTypingSpellingsAreUnknown(name: String) {
    #expect(HelperEventName(rawValue: name) == nil)
  }

  // MARK: - Typing

  @Test("started-typing decodes to typing, stopped-typing to not typing, for the named chat")
  func typingBothWays() throws {
    let fields: [String: WireJSON] = ["chatGuid": .string(Self.chat)]

    guard case .typingChanged(let started, let isTyping)? = try decode("started-typing", fields)
    else {
      Issue.record("started-typing did not decode to a typing change")
      return
    }
    #expect(started.rawValue == Self.chat)
    #expect(isTyping)

    guard case .typingChanged(let stopped, let stillTyping)? = try decode("stopped-typing", fields)
    else {
      Issue.record("stopped-typing did not decode to a typing change")
      return
    }
    #expect(stopped.rawValue == Self.chat)
    #expect(!stillTyping)
  }

  /// Whether someone is typing is the event's NAME, so a stray field cannot contradict it.
  @Test("A typing frame's state comes from its name, not from a field beside it")
  func typingStateIsTheName() throws {
    let event = try decode(
      "stopped-typing", ["chatGuid": .string(Self.chat), "isTyping": .bool(true)])
    guard case .typingChanged(_, let isTyping)? = event else {
      Issue.record("decoded as \(String(describing: event))")
      return
    }
    #expect(!isTyping)
  }

  /// The encoding a helper writes is the one the server reads, in both states.
  @Test("A typing event round-trips through its own wire form")
  func typingRoundTrips() throws {
    for isTyping in [true, false] {
      let sent = HelperEvent.typing(
        TypingEvent(chat: ChatIdentifier(Self.chat), isTyping: isTyping))
      let read = try HelperEvent(name: sent.name, fields: sent.wire.fields)
      #expect(read == sent)
    }
  }

  /// Malformed: no chat, an empty chat, a chat that is not a string, and the chat under the key the
  /// reference helper uses (`guid`), which this contract does not read. Each is refused as a
  /// protocol mismatch, which the transport logs and drops.
  @Test(
    "A typing frame without a readable chat is refused",
    arguments: [
      [String: WireJSON](),
      ["chatGuid": .string("")],
      ["chatGuid": .number(1)],
      ["chatGuid": .null],
      ["chatGuid": .array([.string(HelperEventDecodingTests.chat)])],
      ["guid": .string(HelperEventDecodingTests.chat)],
    ])
  func malformedTypingIsRefused(fields: [String: WireJSON]) {
    for name in ["started-typing", "stopped-typing"] {
      #expect(throws: PrivateAPIError.self, "\(name) with \(fields)") {
        try decode(name, fields)
      }
    }
  }

  // MARK: - Aliases removed

  @Test("aliases-removed decodes to the list of aliases, in order")
  func aliasesList() throws {
    let event = try decode(
      "aliases-removed",
      ["aliases": .array([.string("someone@example.com"), .string("+12025550143")])])
    guard case .iMessageAliasesRemoved(let aliases)? = event else {
      Issue.record("decoded as \(String(describing: event))")
      return
    }
    #expect(aliases == ["someone@example.com", "+12025550143"])
  }

  /// An empty list is a list: decoded, not refused, and announced as removing nothing.
  @Test("An empty alias list decodes to no aliases")
  func emptyAliasList() throws {
    let event = try decode("aliases-removed", ["aliases": .array([])])
    guard case .iMessageAliasesRemoved(let aliases)? = event else {
      Issue.record("decoded as \(String(describing: event))")
      return
    }
    #expect(aliases.isEmpty)
  }

  @Test("An alias-removal event round-trips through its own wire form")
  func aliasesRoundTrip() throws {
    let sent = HelperEvent.aliasesRemoved(AliasesRemovedEvent(aliases: ["someone@example.com"]))
    #expect(try HelperEvent(name: sent.name, fields: sent.wire.fields) == sent)
  }

  /// Malformed: a bare string where the list goes, which is NOT read as a one-element list;
  /// a list holding something other than strings, which is refused whole rather than
  /// filtered; no list at all; and the reference helper's shape, the aliases nested under
  /// `data`. Each is refused, which the transport logs and drops.
  @Test(
    "An alias-removal frame without a list of strings is refused",
    arguments: [
      ["aliases": .string("someone@example.com")],
      ["aliases": .array([.string("someone@example.com"), .number(1)])],
      ["aliases": .null],
      [String: WireJSON](),
      ["data": .object(["aliases": .array([.string("someone@example.com")])])],
    ])
  func malformedAliasesAreRefused(fields: [String: WireJSON]) {
    #expect(throws: PrivateAPIError.self, "aliases-removed with \(fields)") {
      try decode("aliases-removed", fields)
    }
  }

  // MARK: - Registration

  /// `ping` is the transport's to handle, because it needs the connection: reaching the
  /// decoder, it announces nothing.
  @Test("A registration frame is announced as nothing")
  func registrationIsNotAnnounced() {
    let ping = HelperEvent.registration(HelperRegistration(host: .messages, eventRung: "none"))
    #expect(HelperEventDecoder.decode(ping) == nil)
  }
}
