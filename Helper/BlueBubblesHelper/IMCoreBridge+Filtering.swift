//  IMCoreBridge+Filtering
//  Known senders, spam, junk reporting and the filter a chat sits in.
//  `ChatFiltering`.
//
//  One role's worth of `IMCoreBridge`; the class and its shared plumbing
//  are in `IMCoreBridge.swift`.

import AppKit
import BBPrivateAPIContract
import Foundation
import HelperShared

extension IMCoreBridge {

  /// Destructive and synced: the messages go from every device on the account. The gate is
  /// above this: the route demands an explicit confirmation and raises a user alert,
  /// because a helper cannot tell an intended clear from an accidental one.
  package func clearChatHistory(_ chat: ChatIdentifier) async throws -> Bool {
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).deleteAllHistory()
    }
  }

  package func chatFilterState(chat: ChatIdentifier) async throws -> ChatFilterState {
    try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue).filterState()
    }
  }

  /// The completion is bridged rather than ignored: it fires after IMCore has updated the
  /// filter, so returning before it would report the state as it was. A completion that
  /// never fires becomes a timeout, not a hang; IMCore calling back is not something this
  /// process can guarantee.
  package func markSenderKnown(
    chat: ChatIdentifier, saveInContacts: Bool
  ) async throws -> ChatFilterState {
    let conversation = try translating {
      try IMChatRegistry.requireChat(guid: chat.rawValue)
    }
    // The completion is not a promise: after ten seconds the state is read anyway: the
    // write has normally landed, and reporting the CURRENT state is more useful than
    // failing a call that probably worked.
    //
    // `.none`, ZERO PARAMETERS. The header for this selector is `id /* block */`, so the
    // block's arity is not knowable from it, and a block declared with an argument IMCore
    // does not pass reads whatever is in the register as an object (`CompletionBridge`).
    // This site discards the value either way, so declaring it would buy nothing.
    //
    // THE INVOKE THROWS. A `do/catch` that logged and carried on to the state read below
    // would turn both of its failures into a success: a selector this release does not have
    // (every macOS below 26) and a refusal from IMCore (every macOS, including the one where
    // the feature works). Either way the caller would be handed the filter state as it
    // already was, with a 200 on it, and no client can tell that from "it worked and the
    // flag did not move".
    //
    // The tolerance this method deliberately keeps is for the COMPLETION, not for the call:
    // `wait(timeout:)` returns whether or not IMCore calls back, so a completion that never
    // fires still reports the current state rather than hanging or failing.
    let pending = try translating {
      try CompletionBridge.start(
        conversation.object,
        EvidenceSelectors.markKnownAndSaveInContacts,
        leading: [saveInContacts],
        shape: .none)
    }
    await pending.wait(timeout: .seconds(10))

    return try translating { try conversation.filterState() }
  }

  /// What Messages' own transcript would present for this conversation.
  ///
  /// NEW: no reference implementation, and nothing in IMCore answers it. See
  /// `IMCoreConversationUI` for why it is read through ChatKit.
  package func chatPresentationState(chat: ChatIdentifier) async throws -> ChatPresentationState {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: chat.rawValue)
      return try IMCoreConversationUI.presentationState(for: conversation)
    }
  }

  package func markChatAsSpam(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: request.chat.rawValue)
      let count = try conversation.messagesToReportAsSpamCount()
      guard !request.dryRun else {
        return ChatSpamResult(
          messageCount: count,
          reportedToCarrier: false,
          wasDryRun: true,
          filter: try conversation.filterState()
        )
      }
      let reported = try conversation.markAsSpam(
        count: count, reportToCarrier: request.reportToCarrier
      )
      return ChatSpamResult(
        messageCount: reported,
        reportedToCarrier: request.reportToCarrier,
        wasDryRun: false,
        filter: try conversation.filterState()
      )
    }
  }

  package func reportChatAsJunk(_ request: ChatSpamRequest) async throws -> ChatSpamResult {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: request.chat.rawValue)
      let count = try conversation.messagesToReportAsSpamCount()
      guard !request.dryRun else {
        return ChatSpamResult(
          messageCount: count,
          reportedToCarrier: false,
          wasDryRun: true,
          filter: try conversation.filterState()
        )
      }
      let report = try conversation.reportJunk(
        toCarrier: request.reportToCarrier, pendingCount: count)
      // What the call did, not what was asked: macOS 27 has no relay to make.
      return ChatSpamResult(
        messageCount: report.reported ? count : 0,
        reportedToCarrier: report.relayedToCarrier,
        wasDryRun: false,
        filter: try conversation.filterState()
      )
    }
  }

  package func setChatFilter(chat: ChatIdentifier, category: Int) async throws -> ChatFilterState {
    try translating {
      let conversation = try IMChatRegistry.requireChat(guid: chat.rawValue)
      let current = try conversation.filterState()
      // Leaving Junk is `recoverFromJunkTo:`; everything else is `updateIsFiltered:`.
      // Junk is category 2 as measured on this machine; `docs/PRIVATE_API_SURFACE.md` §3.
      try conversation.updateFilter(
        category: category, recovering: current.isFiltered != 0 && category == 0
      )
      return try conversation.filterState()
    }
  }
}
