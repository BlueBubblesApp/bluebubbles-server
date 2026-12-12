//  HeaderDumpTests
//  Every release's header dump has every class `hosts.conf` names, and the selector matrix in
//  `docs/MACOS_COMPATIBILITY.md` is what the dumps render.
//
//  A class missing from one release's dump reads, in every comparison, exactly like a class
//  that release lacks, and the dumps go short the moment a class is added to `hosts.conf`:
//  the three VM releases are dumped by hand, in their VMs, and only the development Mac's
//  release can be re-dumped where the class was added. Comparing counts by hand let Sonoma sit
//  three classes short for months. So a short release FAILS here, naming how to re-dump it,
//  unless each missing name is listed in `docs/headers/pending-dumps.txt`: a gap is allowed,
//  but only as a reviewed line in a diff, and a line fails once its release has the header.
//
//  The matrix is the script's output pasted into the document, so it went stale whenever a
//  rung or a dump landed and nothing said so. `--matrix --check` renders it again and fails on
//  any difference.

import BBTestCore
import Foundation
import Testing

@Suite("Header dumps")
struct HeaderDumpTests {

  private static let script = "Tools/private-api/compare-releases.py"

  @Test("Every release dumps every class and protocol hosts.conf names")
  func everyReleaseIsComplete() throws {
    let run = try PythonTool.run(Self.script, "--check-dumps")
    #expect(
      run.status == 0,
      Comment(rawValue: "python3 \(Self.script) --check-dumps failed:\n" + run.output))
  }

  @Test("The dump check reports a short release and a stale pending line")
  func dumpCheckFires() throws {
    let run = try PythonTool.run(Self.script, "--self-test")
    #expect(
      run.status == 0,
      Comment(rawValue: "python3 \(Self.script) --self-test failed:\n" + run.output))
  }

  @Test("The selector matrix in docs/MACOS_COMPATIBILITY.md is current")
  func matrixIsCurrent() throws {
    let run = try PythonTool.run(Self.script, "--matrix", "--check")
    #expect(run.status == 0, Comment(rawValue: run.output))
  }
}
