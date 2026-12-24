//  PythonFloorTests
//  Every Python script in the repository compiles on the stock interpreter.
//
//  The scripts under `Tools/` and `Packaging/` run as `python3`, and on a Mac with only the
//  developer tools that is `/usr/bin/python3`, 3.9. A developer with a newer Python on the PATH
//  never sees a script use something 3.9 lacks; `zip(..., strict=True)` in the workflow policy
//  passed here and failed on every other Mac. `PythonTool` runs the scripts a test drives on
//  `/usr/bin/python3`, which catches a missing library feature; this catches the syntax of the
//  ones no test drives (`match`), by parsing every one of them against the 3.9 grammar. The
//  grammar is named rather than taken from the interpreter, so the check still holds the floor
//  on a Mac whose developer tools ship a newer Python.

import BBTestCore
import Foundation
import Testing

@Suite("Python scripts run on the stock interpreter")
struct PythonFloorTests {

  static let floor = PolicyRule(
    rule: "Every Python script runs on `/usr/bin/python3`, the 3.9 a Mac's developer tools "
      + "install, whatever Python the developer has first on the PATH.",
    fix: "Write it in what 3.9 has: no `match` statement, and no 3.10 library features "
      + "such as `zip(strict=True)`.",
    home: #"docs/TESTING.md, "No check depends on the machine that runs it""#)

  /// Walks `Tools` and `Packaging` (never a `.build`), parses each `.py` file and each file whose
  /// first line names python against the 3.9 grammar, and prints the ones that fail, one per
  /// line, then a count. Parsing writes no `.pyc`.
  private static let compileAll = #"""
    import os, sys
    from ast import parse
    root = sys.argv[1]
    checked, failed = 0, []
    for top in ("Tools", "Packaging"):
        for directory, children, names in os.walk(os.path.join(root, top)):
            children[:] = [c for c in children if c not in (".build", "node_modules")]
            for name in names:
                path = os.path.join(directory, name)
                with open(path, "rb") as handle:
                    head = handle.readline()
                if not (name.endswith(".py") or (head.startswith(b"#!") and b"python" in head)):
                    continue
                checked += 1
                with open(path, encoding="utf-8") as handle:
                    source = handle.read()
                try:
                    parse(source, path, feature_version=(3, 9))
                except SyntaxError as error:
                    failed.append(f"FAIL {os.path.relpath(path, root)}:{error.lineno}: {error.msg}")
    print("\n".join(failed))
    print(f"checked {checked}")
    """#

  @Test("Every script parses as Python 3.9")
  func everyScriptCompiles() throws {
    let process = Process()
    process.executableURL = PythonTool.interpreter
    process.arguments = ["-c", Self.compileAll, Repository.root.path]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()

    let checked = text.split(separator: "\n").last.flatMap { Int($0.dropFirst("checked ".count)) }
    #expect((checked ?? 0) >= 10, "parsed only \(checked ?? 0) scripts:\n\(text)")
    let failures = text.split(separator: "\n").map(String.init).filter { $0.hasPrefix("FAIL ") }
    #expect(failures.isEmpty, Self.floor.comment(failures))
  }
}
