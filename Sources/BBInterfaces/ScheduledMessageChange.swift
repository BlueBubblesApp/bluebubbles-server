//  ScheduledMessageChange
//  What became of a change to a Send Later message, read off its `chat.db` row.
//
//  IMCore's calls return nothing, and Messages writes the change to the row BEFORE Apple's
//  servers answer. When they refuse, the row keeps the new text or time and only a list in its
//  summary says so. A reader that looked at the text or the date alone would report a change
//  the recipient will never see, so every rule here waits for the answer.

import BBIMessage
import BBIMessageModel
import Foundation

package enum ScheduledMessageChange {

  package enum Outcome: Equatable, Sendable {
    case accepted
    case refused
  }

  /// The two changes Messages makes by sending the scheduled message again.
  package enum Update: Sendable {
    case text
    case time(to: Date)
  }

  /// How an edit or a reschedule ended, or nil while Messages is still waiting to hear.
  ///
  /// `is_sent` is 0 until Apple answers, and a refusal is a part listed in
  /// `failedEditPartIndexes`. That list outlives the failure, so it is read only once the
  /// change has been written and the row has settled. Each change is written to a column of
  /// its own, MEASURED on macOS 27: an edit moves `date_edited`, and a reschedule moves `date`
  /// and never touches `date_edited`.
  ///
  /// An edit needs one more sign: its new text is written about 12 ms before `is_sent` drops
  /// to 0, so for that long the row looks finished. The edit history (`ec`) is there from that
  /// first write and goes only when Apple accepts. A reschedule writes both at once, and may
  /// carry the history of an earlier edit that was refused.
  ///
  /// - Parameter before: the row as it stood when the change was asked for.
  package static func outcome(
    of update: Update, in row: IMessageRow, since before: IMessageRow
  ) -> Outcome? {
    guard row.isSent else { return nil }
    let summary = summary(of: row)
    let failed = (summary["edfp"] as? [Any])?.isEmpty == false
    switch update {
    case .text:
      guard (row.dateEdited?.rawValue ?? 0) > (before.dateEdited?.rawValue ?? 0) else {
        return nil
      }
      if failed { return .refused }
      return summary["ec"] == nil ? .accepted : nil
    case .time(let requested):
      if row.date != before.date { return failed ? .refused : .accepted }
      // Asked for the time it already has, nothing moves. A failure listed then may be an
      // earlier one, whose time the row kept, so it is waited out rather than believed.
      return isDue(row, at: requested) && !failed ? .accepted : nil
    }
  }

  /// Whether the row's delivery time is `date`, to the millisecond a client states one in.
  private static func isDue(_ row: IMessageRow, at date: Date) -> Bool {
    guard let due = row.date?.date else { return false }
    return abs(due.timeIntervalSince(date)) < 0.001
  }

  /// How a send-now ended, or nil while the message is still held or on its way.
  ///
  /// A released message is an ordinary one, so a refusal is the row's own `error`.
  package static func release(of row: IMessageRow) -> Outcome? {
    guard !isScheduled(row) else { return nil }
    if row.error != 0 { return .refused }
    return row.isSent ? .accepted : nil
  }

  /// Whether Send Later took a message just handed to it, or nil while Apple has not said.
  ///
  /// State 1 is Messages' own word, written before Apple's servers have it.
  package static func acceptance(of row: IMessageRow) -> Outcome? {
    if row.error != 0 { return .refused }
    guard isScheduled(row) else { return .accepted }
    if row.scheduleState == 1 { return nil }
    return row.scheduleState == refusedState ? .refused : .accepted
  }

  private static let refusedState = 4

  /// Whether the message was scheduled and has not been released, whatever became of it.
  package static func isScheduled(_ row: IMessageRow) -> Bool {
    row.scheduleType == MessageReads.sendLaterScheduleType
  }

  /// Whether it is still due to go out. State 4 is one Apple refused to schedule: it stays in
  /// the transcript as a failed message, and Messages carries out no change to it.
  package static func isPending(_ row: IMessageRow) -> Bool {
    isScheduled(row) && MessageReads.pendingScheduleStates.contains(row.scheduleState)
  }

  /// `message_summary_info`, whose keys are Apple's: `edfp` is
  /// `-[IMMessageItem failedEditPartIndexes]` and `ec` the edit history.
  private static func summary(of row: IMessageRow) -> [String: Any] {
    guard let data = row.schemaVariant.messageSummaryInfo.value else { return [:] }
    // An unreadable summary records no failure, and the row's own columns still decide.
    let object = try? PropertyListSerialization.propertyList(from: data, format: nil)
    return object as? [String: Any] ?? [:]
  }
}
