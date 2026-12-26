//  ProcessConstructionPolicyTests
//  Shipping code runs a child process through `Subprocess`, or supervises one through
//  `DaemonProcess`, and builds a `Process` nowhere else.
//
//  A hand-built `Process` re-decides four things `Subprocess` decides once: whether the pipe
//  is drained before the wait (getting it wrong deadlocks past 64 KB of output), whether stdin
//  is detached, whether there is a timeout at all, and which thread blocks on the exit. One
//  built beside it takes all four back for itself. `DaemonProcess` is the
//  one other construction because a supervised tunnel needs streaming output, readiness
//  signals and its own process group, none of which a run-to-completion helper has.
//
//  The scan reads `Sources/` and `Helper/`, the code that ships. `Tests/` is out of scope on
//  purpose: a test spawning the CLI it is testing, or a helper binary it built, is exercising
//  a process rather than running one on a person's Mac, and routing it through the shipping
//  door would only make the test depend on the code it is checking.
//
//  It reads each line with comments and the contents of string literals removed, so a
//  sentence about `Process` in a comment or a log message is not a finding.

import BBTestCore
import Testing

@Suite("A process is built in one of two places")
struct ProcessConstructionPolicyTests {

  static let oneDoor = PolicyRule(
    rule: "Shipping code runs a child process through `Subprocess.run` or `Subprocess.launch`, "
      + "or supervises one through `DaemonProcess`; nothing else constructs a `Process`.",
    fix: "Call `Subprocess.run` with a timeout, or `Subprocess.launch` for something that is "
      + "not waited on; a long-running supervised daemon goes through `DaemonProcess`.",
    home: #"AGENTS.md, "Never construct `Process`.""#)

  /// The two constructions, each with the reason it is one.
  private static let allowed: [String: String] = [
    "Sources/BBCore/Subprocess.swift": "the one door for a process run to completion",
    "Sources/BBProxy/DaemonProcess.swift": "the supervisor for a long-running tunnel daemon",
  ]

  /// A `Process` built by its initializer, named through Foundation, or started by one of
  /// the class methods that build and launch in one call. The character before it is not part
  /// of an identifier, so `DaemonProcess(` and `isAgentProcess(` do not match.
  nonisolated(unsafe) private static let construction = try! SourceScanner.regex(
    #"(?:^|[^A-Za-z0-9_])(?:Foundation\.)?Process(?:\(|\.init\b|\.run\(|\.launchedProcess\()"#)

  @Test("Nothing in Sources or Helper constructs a Process outside the two doors")
  func oneDoorForAProcess() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", "Helper", minimum: 500)
    var found: Set<String> = []
    var offenses: [Offense] = []
    let construction = Self.construction
    for file in files {
      // The plain substring first: a regex over every line of the tree is the slowest scan in
      // the suite, and almost no line names `Process` at all.
      for line in file.codeLines
      where line.unquoted.contains("Process") && line.unquoted.contains(construction) {
        if Self.allowed[file.path] != nil {
          found.insert(file.path)
        } else {
          offenses.append(Offense(file, line))
        }
      }
    }
    #expect(offenses.isEmpty, Self.oneDoor.comment(offenses))
    // An allowed file that no longer constructs one is an exemption nobody needs, and a scan
    // that finds neither is blind.
    let stale = Set(Self.allowed.keys).subtracting(found).sorted()
    #expect(
      stale.isEmpty,
      Comment(
        rawValue: "allowed but no longer constructing a Process: " + stale.joined(separator: ", ")))
  }

  @Test("The pattern catches each spelling and nothing that only resembles one")
  func patternCoverage() {
    for spelling in [
      "let p = Process()", "let p = Foundation.Process()", "[1].map { _ in Process.init() }",
      "try Process.run(url, arguments: [])",
      "Process.launchedProcess(launchPath: p, arguments: [])",
    ] {
      #expect(spelling.contains(Self.construction), Comment(rawValue: spelling))
    }
    for lookalike in [
      "DaemonProcess(", "isAgentProcess()", "replaceProcess()", "let p: Process", "ProcessInfo()",
    ] {
      #expect(!lookalike.contains(Self.construction), Comment(rawValue: lookalike))
    }
  }
}
