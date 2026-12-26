//  ScheduleInterface+Recurrence
//  What a recurring schedule means: the intervals it may name, and when it next fires.
//
//  One vocabulary, in the module that validates what a client sends AND the one the sender reads it
//  back through. Two lists in two modules, one for accepting an interval and one for repeating on
//  it, drift: an `intervalType` the validator lets through and the sender does not know is stored,
//  read back as "no next occurrence" when it fires, and sent ONCE while every client goes on
//  showing it as recurring. With validation reading `RecurrenceInterval(rawValue:)` and the sender
//  computing `nextOccurrence` from the same enum, an interval that is accepted and cannot be
//  repeated on has no way to be written.

import BBAppStore
import BBCore
import Foundation

/// How a recurring schedule repeats. The raw values are the v1 `intervalType` vocabulary,
/// which shipped clients send and read back: frozen, and never derived from a case name.
package enum RecurrenceInterval: String, Sendable, CaseIterable {
  case hourly, daily, weekly, monthly, yearly

  /// The calendar unit one interval is. Calendar arithmetic rather than fixed seconds:
  /// "monthly on the 31st" lands on the 31st, "yearly" survives a leap year, and "daily at
  /// nine" is still at nine after the clocks change. Counting a month as 30 days and a year as
  /// 365 put "monthly" on a different day every month.
  var component: Calendar.Component {
    switch self {
    case .hourly: .hour
    case .daily: .day
    case .weekly: .weekOfYear
    case .monthly: .month
    case .yearly: .year
    }
  }

  /// The most seconds one interval can span, for estimating how many have elapsed.
  ///
  /// An upper bound on purpose: dividing elapsed time by it UNDERestimates the count, and
  /// an underestimate is corrected by walking forward, where an overestimate would skip an
  /// occurrence. A day can be 25 hours across a clock change, a month 31 days, a year 366.
  var longestSeconds: TimeInterval {
    switch self {
    case .hourly: 3600
    case .daily: 25 * 3600
    case .weekly: 7 * 24 * 3600 + 3600
    case .monthly: 31 * 24 * 3600 + 3600
    case .yearly: 366 * 24 * 3600 + 3600
    }
  }
}

/// A repeat schedule this build cannot read: damaged, or written by a newer server.
package struct UnreadableSchedule: BBError {
  package init() {}
  package var code: String { "scheduled_message.unreadable_schedule" }
  package var domain: Subsystem { .scheduledMessages }
  package var title: String { "A scheduled message's repeat schedule could not be read" }
  package var body: String {
    "Its repeat schedule could not be read, so it was not sent. Edit it to set the schedule "
      + "again."
  }
}

extension ScheduleInterface {

  /// Upper bound on a recurring schedule's interval multiplier, keeping calendar step math
  /// well inside `Int` range while covering any practical cadence.
  package static let maximumRecurrenceInterval = 10_000

  /// How a series repeats, read off what is stored.
  package struct Repeats: Sendable, Equatable {
    package let interval: RecurrenceInterval
    /// How many intervals between sends, at least 1.
    package let every: Int
    /// The last moment a send may fall on. Nil for a series with no end.
    package let endsAt: Date?

    package init(_ interval: RecurrenceInterval, every: Int = 1, endsAt: Date? = nil) {
      self.interval = interval
      self.every = max(1, every)
      self.endsAt = endsAt
    }

    /// The first occurrence after `floor` in the series that began at `anchor`, or nil when
    /// the series has ended by then.
    package func next(
      after floor: Date, from anchor: Date, calendar: Calendar = .current
    ) -> Date? {
      let elapsed = max(0, floor.timeIntervalSince(anchor))
      let span = interval.longestSeconds * Double(every)
      guard span.isFinite, span > 0 else { return nil }
      let estimated = (elapsed / span).rounded(.towardZero)
      guard estimated.isFinite, estimated < Double(Int.max) else { return nil }
      var steps = max(1, Int(estimated))
      while true {
        let (offset, overflow) = steps.multipliedReportingOverflow(by: every)
        guard !overflow,
          let candidate = calendar.date(
            byAdding: interval.component, value: offset, to: anchor)
        else { return nil }
        if candidate > floor { return candidate <= endsAt ?? .distantFuture ? candidate : nil }
        let (nextSteps, stepOverflow) = steps.addingReportingOverflow(1)
        guard !stepOverflow else { return nil }
        steps = nextSteps
      }
    }
  }

  /// How `record` repeats, or nil for a one-shot.
  ///
  /// THROWS `UnreadableSchedule` for a schedule it cannot read, which is not the same answer
  /// as "one-shot". Nil for both meant a repeating message whose schedule was damaged, or
  /// written by a newer server, was sent once and recorded as done, and the series stopped
  /// with nothing saying why. An end that cannot be read is the same case: read as no end, the
  /// series would never stop.
  package static func repeats(of record: ScheduledMessage) throws -> Repeats? {
    guard let blob = record.schedule else { return nil }
    guard let schedule = try? JSONValue.parse(blob), case .object = schedule else {
      throw UnreadableSchedule()
    }
    switch schedule["type"]?.stringValue {
    case nil, "once": return nil
    case "recurring": break
    default: throw UnreadableSchedule()
    }
    guard let raw = schedule["intervalType"]?.stringValue,
      let interval = RecurrenceInterval(rawValue: raw)
    else { throw UnreadableSchedule() }
    let end = schedule[endKey].flatMap { $0.isNull ? nil : $0 }
    let endsAt = Date(epochMilliseconds: end)
    guard (end == nil) == (endsAt == nil) else { throw UnreadableSchedule() }
    return Repeats(interval, every: schedule["interval"]?.intValue ?? 1, endsAt: endsAt)
  }

  /// When a recurring schedule next fires, or nil for a one-shot or a series that has ended.
  ///
  /// Counted from the series' FIRST date, not from the occurrence that just fired. The
  /// difference is the whole reason `firstScheduledFor` exists: a monthly message made for
  /// the 31st fires on February 29 because February has no 31st, and one that counted a
  /// month on from that would fire on March 29. Counted from January 31, March's occurrence
  /// is the 31st again. `Calendar` clamps a missing day to the month's last day, which is
  /// what a person means by "the 31st" in February.
  ///
  /// Advanced past `now` rather than by a single interval: a server that was off for a
  /// week must not wake up and fire seven days of a daily schedule one tick apart. The
  /// count starts from an estimate rather than one, so a series that has been running for
  /// years is not walked an hour at a time.
  ///
  /// `calendar` is the Mac's own by default, because that is the clock the person set the
  /// time by. A test passes a fixed one.
  ///
  /// Throws for a schedule it cannot read; see `repeats(of:)`.
  package static func nextOccurrence(
    after record: ScheduledMessage,
    from now: Date,
    calendar: Calendar = .current
  ) throws -> Date? {
    guard let repeats = try repeats(of: record) else { return nil }
    // After the occurrence that just fired as well as after now: with a clock that has
    // gone backwards, "the next one" is still the one after this one.
    return repeats.next(
      after: max(now, record.scheduledFor), from: record.firstScheduledFor ?? record.scheduledFor,
      calendar: calendar)
  }

  // MARK: - The end of a series

  /// The schedule's key for when it ends: epoch milliseconds, as `scheduledFor` is. This
  /// server's own, so a client that does not know it neither sends it nor shows it.
  static let endKey = "endsAt"

  /// Refuses an end this server could not keep to: one on a message that does not repeat, one
  /// that is not a time, and one before the first send.
  static func validateEnd(of schedule: JSONValue?, startingAt start: Date) throws {
    guard let end = schedule?[endKey], !end.isNull else { return }
    guard schedule?["type"]?.stringValue == "recurring" else {
      throw InterfaceError.invalidRequest("Schedule endsAt needs a recurring schedule")
    }
    guard let endsAt = Date(epochMilliseconds: end) else {
      throw InterfaceError.invalidRequest("Schedule endsAt must be epoch milliseconds")
    }
    guard endsAt >= start else {
      throw InterfaceError.invalidRequest("Schedule endsAt is before the message's first send")
    }
  }

  /// `schedule` with the end `stored` had, when it repeats and does not mention one.
  ///
  /// A client that does not know the key sends back a schedule without it whenever it edits
  /// anything, and taking that for "no end" would make a series with an end run forever. Null
  /// takes the end away.
  static func keepingEnd(of stored: Data?, in schedule: JSONValue) -> JSONValue {
    guard case .object(var fields) = schedule, fields[endKey] == nil,
      schedule["type"]?.stringValue == "recurring",
      // One that cannot be read has no end to keep, and is being replaced.
      let end = stored.flatMap({ try? JSONValue.parse($0) })?[endKey]
    else { return schedule }
    fields[endKey] = end
    return .object(fields)
  }
}
