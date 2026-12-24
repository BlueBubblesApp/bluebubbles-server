//  ChatListing
//  What a chat listing or count covers, and the order a listing comes back in.
//
//  Two values rather than two flags, so a call says which it wants: a pair of booleans reads
//  as a pair of switches, and a caller that left one out got its default without saying so.

/// Whether a listing or a count takes in the chats the person archived.
package enum ArchivedChats: Sendable, Equatable {
  case included
  case excluded

  /// From a request's `includeArchived` answer.
  package init(including: Bool) {
    self = including ? .included : .excluded
  }
}

/// The order a chat listing comes back in.
package enum ChatOrder: Sendable, Equatable {
  /// By row, oldest chat first.
  case byRowID
  /// By the date of each chat's last message, newest first.
  case byLastMessage
}
