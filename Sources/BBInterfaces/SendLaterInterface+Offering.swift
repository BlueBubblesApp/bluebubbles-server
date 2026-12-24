//  SendLaterInterface+Offering
//  Handing Send Later a text it may not be able to take, for a caller with a scheduler of its
//  own to fall back on.
//
//  Send Later is the better holder: Apple sends the message whether or not this Mac is awake.
//  It is also the narrower one, so this asks by offering. Everything it needs (macOS 15, a
//  subscription, the helper, a chat that carries it) is judged by the send itself, at the gate
//  every Send Later call meets, and a refusal there means "use the other one".
//
//  **Nil is a promise that nothing will be sent.** The caller schedules the message again, so
//  a send nobody can account for is thrown instead: scheduling that twice would send it twice.

import BBCore
import BBIMessage
import BBIMessageModel
import Foundation
import Logging

extension SendLaterInterface {

  /// How far ahead Messages lets a person schedule. Not tested past that, so not relied on.
  package static let furthestAhead: TimeInterval = 14 * 86_400

  /// Gives Send Later `text` for the chat, to be sent at `date`.
  ///
  /// - Parameter service: the chat's service. Send Later is iMessage's alone.
  /// - Returns: the scheduled message's GUID, or nil when Send Later will not take it.
  /// - Throws: `InterfaceError.messagesUnconfirmed` when it may have been taken.
  package func offer(
    _ text: String, toChat chatGUID: String, service: String?, at date: Date,
    through sender: MessageSender
  ) async throws -> String? {
    guard service?.caseInsensitiveCompare("iMessage") == .orderedSame,
      date.timeIntervalSinceNow <= Self.furthestAhead
    else { return nil }
    let guid: String
    do {
      let sent = try await sender.sendText(
        MessageSender.SendTextRequest(
          chatGUID: chatGUID, text: text, scheduledFor: date, forcedBackend: .privateAPI))
      guard let reported = sent.messageGUID, !reported.isEmpty else { throw Self.unaccounted }
      guid = reported
    } catch let error where !InterfaceError.leavesOutcomeUnknown(error) {
      return nil
    }
    return try await isHeld(guid) ? guid : nil
  }

  /// Waits for Apple's answer to a message just scheduled. One it has not answered in that
  /// time is still Send Later's: it is in the pending list and can be canceled there.
  private func isHeld(_ guid: String) async throws -> Bool {
    let answer = try await poll(confirmation) { [reader] _ -> ScheduledMessageChange.Outcome? in
      try await reader.messageReads.message(guid: guid)
        .flatMap(ScheduledMessageChange.acceptance(of:))
    }
    if let answer { return answer == .accepted }
    guard try await reader.messageReads.message(guid: guid) != nil else { throw Self.unaccounted }
    return true
  }

  private static let unaccounted = InterfaceError.messagesUnconfirmed(
    "Messages was given the message to send later, and does not show it.")
}
