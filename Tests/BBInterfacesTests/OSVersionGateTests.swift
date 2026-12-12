//  OSVersionGateTests
//  Every macOS gate in the interfaces layer reads the version it was given, never the host's.
//
//  A gate that reads `ProcessInfo` can be tested for one answer only, the one this Mac gives,
//  and a gate that has only ever run on the release it permits is not a gate anybody has
//  checked. `MessageInterfaces` and `ChatInterface` each hold an injected `osMajorVersion` for
//  this, and three of the gates beside it (Send Later, emoji reactions, text formatting) read
//  the host anyway. The scan below keeps `operatingSystemVersion` to the one place a version is
//  injected from.

import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@testable import BBInterfaces

@Suite("macOS version gates")
struct OSVersionGateTests {

  static let injectedVersion = PolicyRule(
    rule: "A macOS gate in the interfaces layer reads the version it was injected with, never "
      + "the host's, so a test can hold it to more than the answer this Mac gives.",
    fix: "Take a `majorVersion` parameter and pass the interface's `osMajorVersion`; the one "
      + "`operatingSystemVersion` read is the initializer default that injects it.",
    home: #"docs/TESTING.md, "Source-scanning policy tests read through one scanner""#)

  @Test("Text formatting is refused on Sonoma and passes on Sequoia, whatever this Mac runs")
  func textFormatting() throws {
    let bold = [FormattedRange(start: 0, length: 4, styles: [.bold])]
    #expect(throws: InterfaceError.self) {
      try MessageSender.checkFormatting(bold, text: "BB test", majorVersion: 14)
    }
    try MessageSender.checkFormatting(bold, text: "BB test", majorVersion: 15)
    // No ranges, no gate: a plain send is not a formatted one.
    try MessageSender.checkFormatting([], text: "BB test", majorVersion: 14)
  }

  @Test("Send Later is refused on Sonoma and passes on Sequoia, whatever this Mac runs")
  func sendLater() throws {
    #expect(throws: InterfaceError.self) {
      try SendLaterInterface.checkSendLaterSupported(majorVersion: 14, schemaRecordsSchedules: true)
    }
    try SendLaterInterface.checkSendLaterSupported(majorVersion: 15, schemaRecordsSchedules: true)
    // The other half: a database without the schedule columns cannot be read for them,
    // whatever the system could schedule.
    #expect(throws: InterfaceError.self) {
      try SendLaterInterface.checkSendLaterSupported(
        majorVersion: 15, schemaRecordsSchedules: false)
    }
  }

  /// The helper's report is a measurement of the Messages the request will reach, so it
  /// decides each gate when there is one, in either direction; the version table is the
  /// answer only when there is not.
  @Test("A helper's report decides each gate, and the version only when there is none")
  func reportedFactsDecide() throws {
    let bold = [FormattedRange(start: 0, length: 4, styles: [.bold])]
    // Reported absent on a release the table says has it: refused.
    #expect(throws: InterfaceError.self) {
      try PollInterface.checkPollsSupported(majorVersion: 26, reported: false)
    }
    #expect(throws: InterfaceError.self) {
      try MessageSender.checkEmojiReactionSupported(majorVersion: 26, reported: false)
    }
    #expect(throws: InterfaceError.self) {
      try MessageSender.checkFormatting(bold, text: "BB test", majorVersion: 26, reported: false)
    }
    #expect(throws: InterfaceError.self) {
      try SendLaterInterface.checkSendLaterSupported(
        majorVersion: 26, schemaRecordsSchedules: true, reported: false)
    }
    // Reported present: let through whatever the number says.
    try PollInterface.checkPollsSupported(majorVersion: 14, reported: true)
    try MessageSender.checkEmojiReactionSupported(majorVersion: 14, reported: true)
    try MessageSender.checkFormatting(bold, text: "BB test", majorVersion: 14, reported: true)
    // The schema half still applies: a report says what Messages can do, not what chat.db
    // can record.
    #expect(throws: InterfaceError.self) {
      try SendLaterInterface.checkSendLaterSupported(
        majorVersion: 26, schemaRecordsSchedules: false, reported: true)
    }
    // No report: the table.
    #expect(throws: InterfaceError.self) {
      try PollInterface.checkPollsSupported(majorVersion: 15, reported: nil)
    }
    try PollInterface.checkPollsSupported(majorVersion: 26, reported: nil)
  }

  @Test("A Send Later date in the past is refused, with a minute of slack for clock skew")
  func scheduledDate() throws {
    let now = Date(timeIntervalSince1970: 1_000_000)
    try SendLaterInterface.checkScheduledDate(now.addingTimeInterval(3600), now: now)
    try SendLaterInterface.checkScheduledDate(now.addingTimeInterval(-30), now: now)
    #expect(throws: InterfaceError.self) {
      try SendLaterInterface.checkScheduledDate(now.addingTimeInterval(-3600), now: now)
    }
  }

  @Test("No interface reads the host's macOS version outside an injection default")
  func noGateReadsTheHost() throws {
    // Not a gate: Game Pigeon's payload carries the sending OS as a version STRING, so this
    // is a wire value describing the host, which is exactly what it should read.
    let allowed: Set<String> = ["Sources/BBInterfaces/AppBalloonInterface.swift"]

    let files = try SourceScanner.swiftFiles(under: "Sources/BBInterfaces", minimum: 11)
      .filter { !allowed.contains($0.path) }
    let offenses = SourceScanner.offenses(in: files) { _, line in
      let code = line.code.trimmingCharacters(in: .whitespaces)
      // The injection point: an initializer's default for the stored `osMajorVersion`.
      return code.contains("operatingSystemVersion") && !code.hasPrefix("osMajorVersion: Int = ")
    }
    #expect(offenses.isEmpty, Self.injectedVersion.comment(offenses))
  }
}
