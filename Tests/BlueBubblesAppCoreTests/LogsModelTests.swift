//  LogsModelTests
//  The log tail moves at most once per interval while lines keep arriving, and never later.
//
//  The page re-filters the tail each time it is published, and it used to wait for a pause
//  of 120 ms before doing so: a debounce. Lines arriving closer together than that, which is
//  any busy server, canceled the wait every time, so the page froze for as long as the
//  logging lasted. These drive the model's own publication rule on a `TestClock`, so a window
//  is moved by hand rather than slept out, and every gap between lines here is shorter than
//  the interval.

import BBDiagnostics
import BBTestCore
import BlueBubblesAppCore
import Foundation
import Logging
import Testing

@MainActor
@Suite("Log tail publication")
struct LogsModelTests {

  private let clock = TestClock()
  private let model: LogsModel
  private let interval = LogsModel.publishInterval

  init() {
    model = LogsModel(clock: clock)
  }

  private func line(_ text: String) -> LogLine { LogLine(text, level: .info) }

  /// Waits for the publication a window's end makes, which runs on the main actor after the
  /// clock wakes it.
  private func published(_ version: UInt64) async throws {
    try await waitUntil("publication \(version)") { model.version == version }
  }

  @Test("Lines arriving faster than the interval still reach the page during the burst")
  func advancesDuringABurst() async throws {
    let gap = interval / 3

    // The first line of a burst lands at once, and opens a window.
    model.receive(line("one"))
    #expect(model.version == 1)
    #expect(model.lines.map(\.text) == ["one"])
    try await clock.waitForSleepers(1)

    // Two more inside the window wait for its end, and land together.
    clock.advance(by: gap)
    model.receive(line("two"))
    clock.advance(by: gap)
    model.receive(line("three"))
    #expect(model.version == 1)
    clock.advance(by: gap)
    try await published(2)
    #expect(model.lines.map(\.text) == ["one", "two", "three"])

    // Still arriving, still landing: the next window has opened behind the last.
    try await clock.waitForSleepers(1)
    clock.advance(by: gap)
    model.receive(line("four"))
    clock.advance(by: gap * 2)
    try await published(3)
    #expect(model.lines.last?.text == "four")
  }

  @Test("The last lines of a burst land one interval after it, and no sooner")
  func finalLinesLandAfterTheBurst() async throws {
    model.receive(line("first"))
    try await clock.waitForSleepers(1)
    model.receive(line("second"))
    model.receive(line("last"))

    // At most once per interval: a moment short of the window's end, nothing has moved.
    clock.advance(by: interval - .milliseconds(1))
    #expect(clock.sleeperCount == 1)
    #expect(model.version == 1)
    #expect(model.lines.map(\.text) == ["first"])

    clock.advance(by: .milliseconds(1))
    try await published(2)
    #expect(model.lines.map(\.text) == ["first", "second", "last"])

    // A window that sees nothing closes, so the next line after the quiet lands at once.
    try await clock.waitForSleepers(1)
    clock.advance(by: interval)
    try await waitUntil("the window to close") { !model.isHoldingLines }
    #expect(model.version == 2)
    model.receive(line("after the quiet"))
    #expect(model.version == 3)
    #expect(model.lines.last?.text == "after the quiet")
  }

  /// The version is what the page keys its filtering on, because at the cap the count stops
  /// moving: every append also drops one from the front.
  @Test("At the cap the tail keeps its size and its newest lines, and the version still moves")
  func capKeepsTheNewest() async throws {
    let total = LogsModel.linesKept + 10
    for index in 0..<total { model.receive(line("line \(index)")) }
    try await clock.waitForSleepers(1)
    clock.advance(by: interval)
    try await published(2)
    #expect(model.lines.count == LogsModel.linesKept)
    #expect(model.lines.first?.text == "line 10")
    #expect(model.lines.last?.text == "line \(total - 1)")

    try await clock.waitForSleepers(1)
    model.receive(line("one more"))
    clock.advance(by: interval)
    try await published(3)
    #expect(model.lines.count == LogsModel.linesKept)
    #expect(model.lines.last?.text == "one more")
  }

  /// Through the real sink: the tail it holds is published when the page shows, and a line
  /// written afterwards reaches the model through the follow.
  @Test("A followed sink seeds the tail and then delivers what is written")
  func followsTheSink() async throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-logs-model-\(UUID().uuidString)")
    // `try?`: a temporary directory left behind is not the test's subject.
    defer { try? FileManager.default.removeItem(at: directory) }
    let sink = FileSink(url: directory.appendingPathComponent("server.log"))
    sink.write("one\n", level: .info)
    sink.write("two\n", level: .warning)

    model.attach(sink, isShowing: true)
    try await waitUntil("the tail to seed") { model.lines.count == 2 }
    #expect(model.lines.map(\.level) == [.info, .warning])
    let seeded = model.version

    sink.write("three\n", level: .error)
    try await published(seeded + 1)
    #expect(model.lines.map(\.text) == ["one", "two", "three"])

    await model.detach()
    #expect(model.lines.isEmpty)
    #expect(model.fileURL == nil)
  }
}
