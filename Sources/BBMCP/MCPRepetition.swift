//  MCPRepetition
//  A scheduled message that repeats, as schedule_message takes it and both tools report it.
//
//  **Tighter than a person's own.** A person who made a series sees it in the app and knows it
//  is there. An assistant makes one in a sentence, so a series has to say when it ends, within
//  a year of its first send, and nothing repeats more often than daily: a mistake is then a
//  few messages somebody can cancel, and never an hourly text with no end. Yearly is left out
//  because no series this short holds two of them.

import BBCore
import BBInterfaces
import Foundation

enum MCPRepetition {

  static let intervals: [RecurrenceInterval] = [.daily, .weekly, .monthly]
  static let everyRange = 1...30
  /// How long after its first send a series may go on.
  static let longest: TimeInterval = 366 * 86_400

  static let input: [String: JSONValue] = [
    "repeat": .object([
      "type": .string("string"),
      "enum": .array(intervals.map { .string($0.rawValue) }),
      "description": .string(
        "Sends it again at the same time every day, week or month, by this Mac's clock. Needs "
          + "repeat_until. Leave out to send once."),
    ]),
    "repeat_every": MCPSchema.integer(
      "How many days, weeks or months between sends: 2 with weekly is every other week.",
      range: everyRange, default: 1),
    "repeat_until": .object([
      "type": .string("string"),
      "format": .string("date-time"),
      "description": .string(
        "When the repeating stops, as an ISO 8601 date and time with its UTC offset or Z. "
          + "No send is due after it. At most a year after send_at."),
    ]),
  ]

  static let output: [String: JSONValue] = [
    "repeat": .object([
      "type": .array([.string("string"), .string("null")]),
      "enum": .array(RecurrenceInterval.allCases.map { .string($0.rawValue) } + [.null]),
      "description": .string("How often it repeats. Null when it is sent once."),
    ]),
    "repeat_every": MCPSchema.nullableInteger("How many of those between sends."),
    "repeat_until": MCPSchema.nullableString(
      "When the repeating stops, as an ISO 8601 timestamp. Null when it has no end."),
  ]

  static func values(_ repeats: ScheduleInterface.Repeats?) -> [String: JSONValue] {
    [
      "repeat": (repeats?.interval.rawValue).map { .string($0) } ?? .null,
      "repeat_every": (repeats?.every).map { .int($0) } ?? .null,
      "repeat_until": (repeats?.endsAt).map { .string(ISO8601Timestamp.string(from: $0)) } ?? .null,
    ]
  }

  /// How the call asked for the message at `start` to repeat, or nil when it did not.
  static func read(
    _ arguments: MCPArguments, startingAt start: Date
  ) throws -> ScheduleInterface.Repeats? {
    guard let name = try arguments.string("repeat", length: 1...16) else {
      guard !arguments.has("repeat_until"), !arguments.has("repeat_every") else {
        throw refusal("`repeat_until` and `repeat_every` need `repeat`.")
      }
      return nil
    }
    guard let interval = intervals.first(where: { $0.rawValue == name }) else {
      throw refusal("`repeat` must be \(intervals.map(\.rawValue).joined(separator: ", ")).")
    }
    let every = try arguments.integer("repeat_every", default: 1, clampedTo: Int.min...Int.max)
    guard everyRange.contains(every) else {
      throw refusal(
        "`repeat_every` must be \(everyRange.lowerBound) to \(everyRange.upperBound).")
    }
    guard let raw = try arguments.string("repeat_until", length: 1...64) else {
      throw refusal(
        "A repeating message needs `repeat_until`, when it stops. Ask the person if they did "
          + "not say.")
    }
    guard let end = MCPSendTools.instant(raw) else {
      throw refusal("`repeat_until` must be an ISO 8601 date and time with its UTC offset, or Z.")
    }
    guard end.timeIntervalSince(start) <= longest else {
      throw refusal("`repeat_until` must be no more than a year after `send_at`.")
    }
    let repeats = ScheduleInterface.Repeats(interval, every: every, endsAt: end)
    guard repeats.next(after: start, from: start) != nil else {
      throw refusal(
        "`repeat_until` is before the message would be sent a second time. Move it later, or "
          + "leave `repeat` out to send once.")
    }
    return repeats
  }

  private static func refusal(_ sentence: String) -> MCPToolFailure {
    MCPToolFailure(sentence + " Nothing was scheduled.")
  }
}
