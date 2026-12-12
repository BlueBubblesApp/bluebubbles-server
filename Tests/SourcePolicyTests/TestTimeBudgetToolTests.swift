//  TestTimeBudgetToolTests
//  `Tools/test-time/budget.py --self-test` passes, inside `swift test`.
//
//  The budget decides whether a run passes, so its own logic is tested like code: the JUnit
//  parser, the limits and the margin, a test over its limit in the full run that is under it
//  run alone (a warning, not a failure), and an allowlist entry far under the general limit
//  (a warning naming the command that drops it). The self-test holds those cases; this runs it
//  in the normal loop as well as in the gate, so a change to the script that breaks one fails
//  where the change was made.

import BBTestCore
import Foundation
import Testing

@Suite("The test-time budget tool")
struct TestTimeBudgetToolTests {

  @Test("Its self-test passes")
  func selfTestPasses() throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = [
      "python3", Repository.url("Tools/test-time/budget.py").path, "--self-test",
    ]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    #expect(
      process.terminationStatus == 0,
      Comment(rawValue: "python3 Tools/test-time/budget.py --self-test failed:\n" + text))
  }
}
