//  UnansweredQuery
//  What `ChatReads.unanswered(_:)` is asked.

import Foundation

/// Which side of a conversation owes the next message.
package enum UnansweredSide: Sendable, Hashable {
  /// Somebody else wrote last.
  case me
  /// This account wrote last.
  case them
}

package struct UnansweredQuery: Sendable {
  package var waitingOn: UnansweredSide
  /// Only conversations whose last message was sent in this window, both ends included. The
  /// answer is as of `before`: a message after it is not seen, so a page stays put while new
  /// messages arrive, and one scheduled for later is not the last word.
  package var since: Date
  package var before: Date
  package var includeGroups: Bool
  /// Only these chats, by GUID. Nil for every chat that is not archived.
  package var chats: [String]?
  /// Chats left out, by ROWID.
  package var excluding: Set<Int64>
  package var limit: Int
  package var offset: Int

  package init(
    waitingOn: UnansweredSide, since: Date, before: Date, includeGroups: Bool = false,
    chats: [String]? = nil, excluding: Set<Int64> = [], limit: Int, offset: Int = 0
  ) {
    self.waitingOn = waitingOn
    self.since = since
    self.before = before
    self.includeGroups = includeGroups
    self.chats = chats
    self.excluding = excluding
    self.limit = limit
    self.offset = offset
  }
}
