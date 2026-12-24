//  ConversationPickerContent
//  What the conversation picker shows: the rows, or which of five reasons there are none.
//
//  FIVE situations, told apart by the read's own state rather than by asking whether the value
//  is empty. Reading `state.value` alone made a read in flight indistinguishable from a read
//  that came back with nothing, so opening the scheduling sheet on a Mac with hundreds of
//  conversations announced "No conversations were found" until the read returned. And a
//  search that matches nothing is not a Mac with no conversations: the access-token sheet once
//  said "No conversation matches." over both.
//
//  Decided here rather than in the picker's `body`, so the five can be asserted
//  (`ConversationPickerModelTests`): a closed `switch` the view draws.

import BBInterfaces
import Foundation

package enum ConversationPickerContent {
  /// The read failed, in the read's own words.
  case failed(String)
  /// There is no message database to ask yet. Not a failure: the server has nothing to answer
  /// with, so this must not read as an error.
  case waitingForDatabase
  /// The read is in flight. A spinner, never a sentence about what was not found.
  case loading
  /// The read came back, and this Mac has no conversation that can be chosen.
  case noConversations
  /// There are conversations; none matches what was typed.
  case noMatch(query: String)
  /// The conversations the search admits, in the order the read gave them.
  case results([ConversationChoice])

  /// Which of the six to draw.
  ///
  /// - Parameters:
  ///   - state: The conversation read.
  ///   - choices: Every conversation as a row, labeled.
  ///   - filtered: The rows the search admits.
  ///   - query: What was typed.
  package static func content(
    for state: ScreenState<[ChatInterface.ChatSummary]>,
    choices: [ConversationChoice],
    filtered: [ConversationChoice],
    query: String
  ) -> ConversationPickerContent {
    switch state {
    case .failed(let failure): .failed(failure)
    case .idle: .waitingForDatabase
    case .loading: .loading
    case .loaded:
      // On the ROWS rather than the chats: a chat with no GUID is not offered, so a read of
      // nothing but those is a Mac with nothing to choose, not a search that missed.
      if choices.isEmpty {
        .noConversations
      } else if filtered.isEmpty {
        .noMatch(query: query.trimmingCharacters(in: .whitespaces))
      } else {
        .results(filtered)
      }
    }
  }
}
