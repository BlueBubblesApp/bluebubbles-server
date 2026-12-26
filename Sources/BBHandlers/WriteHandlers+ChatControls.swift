//  WriteHandlers+ChatControls
//  Muting, filtering, spam and history: the conversation controls that answer with the
//  RESULTING state, so a client never has to read back to find out what it did. Also the
//  typing read, which is a per-conversation state read like the mute one.
//
//  One slice of `WriteHandlers`; the entry point that registers every slice is in
//  `WriteHandlers.swift`.

import BBCore
import BBDiagnostics
import BBHTTPAPI
import BBInterfaces
import BBPrivateAPIContract
import BBRouteContract
import BBSerialization
import Foundation

extension WriteHandlers {
  static func registerChatControls(
    into registry: inout HandlerRegistry,
    context: some AlertProviding & InterfaceProviding
  ) {
    registry.register(.chatMuteState, reading: context) {
      try await chatMuteState($0, interfaces: $1)
    }
    registry.register(.chatTypingStatus, reading: context) {
      try await chatTypingStatus($0, interfaces: $1)
    }
    registry.register(.chatMute, reading: context) { try await chatMute($0, interfaces: $1) }
    registry.register(.chatUnmute, reading: context) { try await chatUnmute($0, interfaces: $1) }
    registry.register(.chatFilterState, reading: context) {
      try await chatFilterState($0, interfaces: $1)
    }
    registry.register(.chatPresentationState, reading: context) {
      try await chatPresentationState($0, interfaces: $1)
    }
    registry.register(.chatSetFilter, reading: context) {
      try await chatSetFilter($0, interfaces: $1)
    }
    registry.register(.chatMarkKnown, reading: context) {
      try await chatMarkKnown($0, interfaces: $1)
    }
    for (name, isJunk): (HandlerID, Bool) in [(.chatMarkSpam, false), (.chatReportJunk, true)] {
      registry.register(name, reading: context) {
        try await chatMarkSpamOrJunk($0, interfaces: $1, context: context, isJunk: isJunk)
      }
    }
    registry.register(.chatClearHistory, reading: context) {
      try await chatClearHistory($0, interfaces: $1, context: context)
    }
  }

  private static func chatMuteState(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let state = try await interfaces.chat.muteState(
      guid: try request.requirePathParameter("guid")
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatTypingStatus(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let typing = try await interfaces.chat.typingStatus(
      guid: try request.requirePathParameter("guid")
    )
    return .encoded(ChatInterface.serialize(typing: typing))
  }

  private static func chatMute(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let guid = try request.requirePathParameter("guid")
    let values = try request.values()
    let state = try await interfaces.chat.setMute(
      guid: guid,
      until: try Self.muteExpiry(values),
      // Defaults to true: what Messages' own toggle does.
      syncToPairedDevice: try values.read(ChatMuteInput.syncToPairedDevice) ?? true
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatUnmute(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let values = try request.values()
    let state = try await interfaces.chat.unmute(
      guid: try request.requirePathParameter("guid"),
      syncToPairedDevice: try values.read(ChatUnmuteInput.syncToPairedDevice) ?? true
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatFilterState(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let state = try await interfaces.chat.filterState(
      guid: try request.requirePathParameter("guid")
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatPresentationState(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let state = try await interfaces.chat.presentationState(
      guid: try request.requirePathParameter("guid")
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatSetFilter(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let values = try request.values()
    let category = try values.require(ChatSetFilterInput.category)
    let state = try await interfaces.chat.setFilter(
      guid: try request.requirePathParameter("guid"), category: category
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatMarkKnown(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces
  ) async throws -> RouteResult {
    let values = try request.values()
    let state = try await interfaces.chat.markSenderKnown(
      guid: try request.requirePathParameter("guid"),
      // Writing to the address book is opt-in. A client that omits the field is
      // accepting a sender, not editing the user's contacts.
      saveInContacts: try values.read(ChatMarkKnownInput.saveInContacts) ?? false
    )
    return .encoded(ChatInterface.serialize(state))
  }

  private static func chatMarkSpamOrJunk(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces,
    context: some AlertProviding & InterfaceProviding,
    isJunk: Bool
  ) async throws -> RouteResult {
    let guid = try request.requirePathParameter("guid")
    let values = try request.values()
    // FALSE by default, and this is the field that most needs it: reporting to a
    // carrier sends an SMS to a shortcode from the user's own number and cannot
    // be withdrawn.
    let toCarrier =
      try values.read(
        isJunk ? ChatReportJunkInput.reportToCarrier : ChatMarkSpamInput.reportToCarrier)
      ?? false
    let dryRun =
      try values.read(isJunk ? ChatReportJunkInput.dryRun : ChatMarkSpamInput.dryRun) ?? false

    let result =
      isJunk
      ? try await interfaces.chat.reportJunk(
        guid: guid, reportToCarrier: toCarrier, dryRun: dryRun
      )
      : try await interfaces.chat.markSpam(
        guid: guid, reportToCarrier: toCarrier, dryRun: dryRun
      )

    if !dryRun {
      // A remote client just reclassified a conversation on every device on
      // this account. Logging that is not enough: the person at the Mac is
      // the one who has to undo it if it was not them.
      await context.alerts.raise(
        UserAlert(
          severity: .warning,
          title: isJunk ? "A chat was reported as junk" : "A chat was marked as spam",
          body: "\(guid): \(result.messageCount) message(s)"
            + (toCarrier ? ", reported to the carrier" : "")
            + ". This came from an API client.",
          source: .chat
        )
      )
    }
    return .encoded(ChatInterface.serialize(result))
  }

  /// Empties a conversation. The conversation itself stays; `chat.delete` is the one
  /// that removes it.
  private static func chatClearHistory(
    _ request: APIRequestContext,
    interfaces: ServerInterfaces,
    context: some AlertProviding & InterfaceProviding
  ) async throws -> RouteResult {
    let guid = try request.requirePathParameter("guid")
    let values = try request.values()

    // An explicit confirmation, because this is not recoverable and the URL alone is
    // one typo away from a conversation nobody meant to empty. Deliberately NOT a
    // query parameter: those get copied between requests.
    guard try values.read(ChatClearHistoryInput.confirm) == true else {
      throw BadRequest(
        "clearing a chat's history is not reversible: send `{\"confirm\": true}`"
      )
    }

    let deleted = try await interfaces.chat.clearHistory(guid: guid)
    await context.alerts.raise(
      UserAlert(
        severity: .warning,
        title: "A chat's history was cleared",
        body: "\(guid) was emptied by an API client. The messages are gone from "
          + "every device on this account.",
        source: .chat
      )
    )
    return .encoded(ChatClearedResponse(deleted: deleted))
  }

  /// When a mute should lift, from whichever form the client sent.
  ///
  /// Three accepted spellings, and the ABSENCE of all three means indefinitely, which is
  /// the common case ("Hide Alerts") and should not require a magic value:
  ///
  ///   - `mutedUntil`: epoch milliseconds, matching every other timestamp on this API, or
  ///     an ISO 8601 string, because half the clients that talk to this server send those
  ///     and rejecting them buys nothing.
  ///   - `durationSeconds`: relative, computed against the SERVER's clock. This exists
  ///     because a phone with a skewed clock computing an absolute instant is how a
  ///     one-hour mute becomes a mute that already expired.
  ///   - `indefinite: true`: explicit, for a client that would rather say so.
  /// Bounds on timed mutes: 100 years relative, or timestamps through year 9999. Anything
  /// beyond that is either a client unit bug or an attempt to overflow `Date.epochMilliseconds`.
  private static let maximumMuteDurationSeconds: TimeInterval = 100 * 365.25 * 24 * 3600
  private static let maximumMuteEpochMilliseconds: Double = 253_402_300_799_000

  static func muteExpiry(_ values: RequestValues) throws -> Date? {
    if try values.read(ChatMuteInput.indefinite) == true { return nil }

    if let seconds = try values.read(ChatMuteInput.durationSeconds) {
      guard seconds.isFinite, seconds > 0, seconds <= Self.maximumMuteDurationSeconds else {
        throw BadRequest("`durationSeconds` must be greater than zero and within 100 years")
      }
      return Date().addingTimeInterval(seconds)
    }

    guard let raw = try values.read(ChatMuteInput.mutedUntil), raw != .null else { return nil }
    if let milliseconds = raw.numberValue {
      guard milliseconds.isFinite, abs(milliseconds) <= Self.maximumMuteEpochMilliseconds else {
        throw BadRequest("`mutedUntil` is out of range")
      }
      return Date(epochMilliseconds: milliseconds)
    }
    if let text = raw.stringValue, let parsed = WireDate.parse(text) {
      return parsed
    }
    throw BadRequest(
      "`mutedUntil` must be epoch milliseconds or an ISO 8601 date"
    )
  }
}
