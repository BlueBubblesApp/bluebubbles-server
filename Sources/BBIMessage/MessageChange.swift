//  MessageChange
//  What the change detector reports: one tick's batch, each changed message, and the fields
//  that moved.
//
//  Apart from `ChangeDetector.swift` because these are what its readers name. A consumer
//  decides which event to send from them and needs nothing of how they were found.

import BBIMessageModel
import Foundation

/// What changed about a message. Lets a consumer emit `new-message` versus `updated-message`
/// without re-deriving it, and lets a subscriber filter on the specific field.
package struct MessageChange: Sendable {
  package let message: IMessageRow
  package let isNew: Bool
  package let changedFields: Set<MessageField>
  /// Set when the row is gone. `message` is then the row as it was last seen.
  package let deletion: MessageDeletion?

  package init(
    message: IMessageRow, isNew: Bool, changedFields: Set<MessageField>,
    deletion: MessageDeletion? = nil
  ) {
    self.message = message
    self.isNew = isNew
    self.changedFields = changedFields
    self.deletion = deletion
  }
}

/// What is known about a message whose row has been deleted, beyond the row itself.
package struct MessageDeletion: Sendable, Equatable {
  /// When the deletion was noticed. chat.db records no time for it.
  package let detectedAt: Date
  /// The chats it was in. Its `chat_message_join` rows went with it, so this cannot be read.
  package let chatRowIDs: [Int64]

  package init(detectedAt: Date, chatRowIDs: [Int64]) {
    self.detectedAt = detectedAt
    self.chatRowIDs = chatRowIDs
  }
}

/// Everything one tick found worth saying.
///
/// One value rather than a second stream, because both halves come from the same commit and
/// the same `PRAGMA data_version` gate: a consumer that read them separately could see a chat
/// marked read before the message that was read in it.
package struct ChangeBatch: Sendable {
  package let messages: [MessageChange]
  /// Chats whose `last_read_message_timestamp` moved forward, oldest read first.
  package let chatReads: [ChatReadMark]

  package init(messages: [MessageChange] = [], chatReads: [ChatReadMark] = []) {
    self.messages = messages
    self.chatReads = chatReads
  }

  package var isEmpty: Bool { messages.isEmpty && chatReads.isEmpty }
}

package enum MessageField: String, Sendable, CaseIterable, Hashable {
  case delivered
  case read
  case played
  case edited
  case retracted
  case notifiedRecipient
  case error
  /// `associated_message_type` moved: an app session's first turn rewritten to 3 by a later
  /// turn's arrival. See `MessageFingerprint.associatedMessageType`.
  case association
  /// A Send Later message was taken, refused, moved to another time or sent. See
  /// `MessageFingerprint.scheduleType`.
  case schedule
  /// The row is gone. Reported only for a Send Later message that was still pending, which is
  /// what canceling one does. See `ChangeDetector.PendingScheduled`.
  case deleted
}
