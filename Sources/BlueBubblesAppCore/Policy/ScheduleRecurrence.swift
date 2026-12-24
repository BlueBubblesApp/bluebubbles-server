//  ScheduleRecurrence
//  How often a scheduled message repeats.
//
//  Shared by the composer, which offers it, and the list, which shows it. Private to the
//  composer, it would leave the list nothing to render a stored schedule with but the WIRE
//  word, "every 2 × daily", where the composer's own picker says "Daily": two spellings of
//  one vocabulary, and the one people see afterwards is the one nobody wrote.
//
//  Not a View, so the wire mapping can be asserted from a test; see `ScheduleRecurrenceTests`.

import BBInterfaces

/// No raw value: the case is the identity, the title is a label that can be reworded, and
/// the wire spelling is its own property.
package enum ScheduleRecurrence: CaseIterable, Identifiable, Hashable {
  case never, hourly, daily, weekly, monthly, yearly

  package var id: Self { self }

  /// The sentence under the picker for a repeating schedule: when it stops, and what it does
  /// on a date a month or a year does not have.
  package func note(ends: Bool) -> String {
    let stop = ends ? "until the end date" : "until you cancel it"
    switch self {
    case .monthly:
      return "Repeats on this day each month \(stop). A month without this day "
        + "sends on its last day instead."
    case .yearly:
      return "Repeats on this date each year \(stop). February 29 sends on "
        + "February 28 in other years."
    default: return "Repeats \(stop)."
    }
  }

  /// What the picker shows. Free to reword.
  package var title: String {
    switch self {
    case .never: "Never"
    case .hourly: "Hourly"
    case .daily: "Daily"
    case .weekly: "Weekly"
    case .monthly: "Monthly"
    case .yearly: "Yearly"
    }
  }

  /// The period one interval covers, as a noun: "how many DAYS between sends".
  package var period: String? {
    switch self {
    case .never: nil
    case .hourly: "hour"
    case .daily: "day"
    case .weekly: "week"
    case .monthly: "month"
    case .yearly: "year"
    }
  }

  /// The interval this repeats on, as the server's vocabulary: the `intervalType` of
  /// `POST /api/v1/message/schedule`, which shipped clients match on. A
  /// `RecurrenceInterval`, so the composer cannot build a spelling the sender would not
  /// repeat on; its raw value is the frozen wire word, never derived from a case name here.
  package var interval: RecurrenceInterval? {
    switch self {
    case .never: nil
    case .hourly: .hourly
    case .daily: .daily
    case .weekly: .weekly
    case .monthly: .monthly
    case .yearly: .yearly
    }
  }

  /// The wire spelling of `interval`, for the list and the tests that pin it.
  package var intervalType: String? { interval?.rawValue }

  /// Reads a stored schedule back. Nil for a spelling this build does not know, which the
  /// list renders as nothing rather than as a wrong guess.
  package init?(intervalType: String) {
    guard
      let match = Self.allCases.first(where: { $0.intervalType == intervalType })
    else { return nil }
    self = match
  }

  /// How a row in the list reads: "daily", or "every 3 days".
  ///
  /// The singular interval keeps the adverb, because "every 1 day" is not how anyone says
  /// it and the picker that set it said "Daily".
  package func summary(every interval: Int) -> String? {
    guard let period else { return nil }
    return interval <= 1 ? title.lowercased() : "every \(interval.counted(period))"
  }
}
