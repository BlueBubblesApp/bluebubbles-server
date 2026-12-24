//  AddedReaction
//  Which reaction a row adds, by the name every client is sent for it.
//
//  Read through `ReactionWireType`, which owns the numbers, so an assistant and a client call
//  the same tapback by the same name. The two it has no name for are named here: a client is
//  sent their digits, which say nothing to a reader.

import BBIMessageModel
import BBSerialization

package struct AddedReaction: Sendable, Equatable {
  /// `love`, `like`, `dislike`, `laugh`, `emphasize`, `question`, `emoji` or `sticker`.
  package let name: String
  /// The emoji, for a reaction that is one.
  package let emoji: String?

  /// Nil for a row that adds no reaction, a removal included.
  package init?(_ row: IMessageRow) {
    switch row.associatedMessageType {
    case 2006: (name, emoji) = ("emoji", row.associatedMessageEmoji)
    case 2007: (name, emoji) = ("sticker", nil)
    case let type where (2000...2005).contains(type):
      guard let name = ReactionWireType.name(for: type) else { return nil }
      (self.name, emoji) = (name, nil)
    default: return nil
    }
  }
}
