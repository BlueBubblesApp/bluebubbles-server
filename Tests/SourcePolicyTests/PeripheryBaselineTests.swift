//  PeripheryBaselineTests
//  The unused-code baseline gives a reason for every entry, and its tool's self-test passes.
//
//  `Tools/periphery/scan.sh` is what compares the baseline with what Periphery finds, and it
//  needs a second build of the package, so it runs locally as one of the checks a change must
//  pass and not here. What does not need a scan is checked here, in every `swift test` and in
//  CI: each entry in `Tools/periphery/baseline.json` has its file, its declaration, its USR and
//  a reason, none is listed twice, and `baseline.py`'s own logic (new findings fail, stale
//  entries fail, recording never writes a reason) still holds. Without this, an entry with an
//  empty reason would pass every check that runs in CI.

import BBTestCore
import Foundation
import Testing

@Suite("The Periphery baseline")
struct PeripheryBaselineTests {

  @Test("Every entry has its fields and a reason")
  func everyEntryHasAReason() throws {
    let (status, output) = try runTool("--check")
    #expect(
      status == 0,
      Comment(rawValue: "python3 Tools/periphery/baseline.py --check failed:\n" + output))
  }

  @Test("Its tool's self-test passes")
  func selfTestPasses() throws {
    let (status, output) = try runTool("--self-test")
    #expect(
      status == 0,
      Comment(rawValue: "python3 Tools/periphery/baseline.py --self-test failed:\n" + output))
  }

  private func runTool(_ argument: String) throws -> (Int32, String) {
    let run = try PythonTool.run("Tools/periphery/baseline.py", argument)
    return (run.status, run.output)
  }
}
