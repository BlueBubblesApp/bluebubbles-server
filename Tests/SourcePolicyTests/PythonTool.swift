//  PythonTool
//  Runs one of the repository's Python checks inside `swift test`, and keeps what it printed.
//
//  Several rules are held by a script under `Tools/` because the gate's Linux job and the
//  pre-commit hook run them without a Swift build. Running the same script here makes a
//  change that breaks one fail in the loop where it was made, with the script's own lines as
//  the failure, instead of a second implementation of the rule that can drift from the first.
//
//  It runs `/usr/bin/python3`, the interpreter a Mac's developer tools install (3.9), never the
//  first `python3` on the PATH. A developer's pyenv or Homebrew Python is newer, and a script
//  using a feature 3.9 lacks passed here and failed on every Mac without one: 3.9 is the floor
//  the scripts are written for, so it is the one they are tested on.

import BBTestCore
import Foundation

/// What a script printed, and how it exited.
struct PythonToolRun {
  let status: Int32
  let output: String

  /// The printed lines that start with `prefix`: a check's findings, without its summary.
  func lines(startingWith prefix: String) -> [String] {
    output.split(separator: "\n").map(String.init).filter { $0.hasPrefix(prefix) }
  }
}

enum PythonTool {

  /// The stock interpreter; see the header.
  static let interpreter = URL(fileURLWithPath: "/usr/bin/python3")

  /// Runs `/usr/bin/python3 <script> <arguments>` from the repository root, with stdout and
  /// stderr together.
  static func run(_ script: String, _ arguments: String...) throws -> PythonToolRun {
    let process = Process()
    process.executableURL = interpreter
    process.arguments = [Repository.url(script).path] + arguments
    process.currentDirectoryURL = Repository.root
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    try process.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    return PythonToolRun(status: process.terminationStatus, output: text)
  }
}
