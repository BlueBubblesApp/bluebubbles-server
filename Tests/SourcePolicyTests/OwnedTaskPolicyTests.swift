//  OwnedTaskPolicyTests
//  A long-running task with an owner is an `OwnedTask`, everywhere, and a service's stop and
//  an app model's detach wait for the ones they hold.
//
//  The first rule is scanned over the whole of `Sources/` and `Helper/`: the bare tasks it
//  exists to stop were all over the tree (a settings pump whose `isRunning` stayed true after
//  its stream ended, a reconnect loop whose `defer` cleared the handle of the loop started
//  after it, a monitor that kept ticking against a released owner).
//
//  What is matched is a STORED `Task<Void, …>`: a `var` or `let` declared directly inside a
//  type, at any depth of nesting, whose declaration names the task anywhere, so a task held in
//  a nested struct, a dictionary (`[Key: Task<…>]`), an array or a lock's state is caught as
//  well as a plain member. A task that produces a value (`Task<AccessToken, …>`) is a
//  computation callers join, not a loop somebody owns; a local `let task = Task {…}` inside a
//  function or a closure is not held at all.
//
//  The three on-demand shapes have doors of their own: `OwnedTask` for a loop with an owner,
//  `SingleFlightTask` for one started on demand whose handle must clear on its owner as it
//  returns, and `DrainLane` for work marked as owed and written by one drainer. What is left
//  in `bareTaskAllowed` is genuinely none of those, and each entry names the declaration and
//  says why.

import BBTestCore
import Foundation
import Testing

@Suite("Owned tasks")
struct OwnedTaskPolicyTests {

  static let ownedTasks = PolicyRule(
    rule: "A long-running task something owns is an `OwnedTask`, never a stored bare `Task`.",
    fix: "Hold an `OwnedTask` (BBCore/OwnedTask.swift) instead, or list the file in "
      + "`bareTaskAllowed` with the reason it cannot.",
    home: #"AGENTS.md, "Never hand-roll a timeout""#)

  static let serviceStops = PolicyRule(
    rule: "A service's `stop()` awaits the `stop()` of each `OwnedTask` it holds, so a stop that "
      + "returns has nothing of the service still running.",
    fix: "Replace the `cancel()` with `await task.stop()`.",
    home: #"AGENTS.md, "Never hand-roll a timeout""#)

  static let detachStops = PolicyRule(
    rule: "An app model's `detach()` awaits the `stop()` of each `OwnedTask` it holds, so nothing "
      + "it followed writes after it has cleared.",
    fix: "Make `detach` `async` and replace the `cancel()` with `await task.stop()`.",
    home: #"AGENTS.md, "Never hand-roll a timeout""#)

  /// Stored bare tasks that are none of the three doors, by file and declaration, and why.
  /// Paths are relative to the repository.
  private static let bareTaskAllowed: [String: [String: String]] = [
    // The doors themselves.
    "Sources/BBCore/OwnedTask.swift": ["task": "the door every owned loop goes through"],
    "Sources/BBCore/SingleFlightTask.swift": ["task": "the door for an on-demand task"],
    "Sources/BBCore/DrainLane.swift": [
      "drainer": "the door for work marked as owed",
      "timer": "the debounce or backoff wait in front of the drainer's next pass",
    ],
    "Sources/BBSystem/Permissions.swift": [
      "state":
        "the deadline of one bounded probe, handed between the two racers so whichever "
        + "answers first cancels it; it lives for one call and has no owner to stop it"
    ],
    "Helper/BlueBubblesFaceTimeHelper/FaceTimeBridge.swift": [
      "clientSetup":
        "a one-off registration that concurrent callers join and wait on; it is the result "
        + "they wait for, not a loop anybody stops"
    ],
  ]

  @Test("No stored bare Task outside the declarations that say why")
  func storedTasksAreOwned() throws {
    let files = try SourceScanner.swiftFiles(under: "Sources", "Helper", minimum: 100)
    var offenses: [Offense] = []
    for file in files {
      for (line, name) in Self.storedTasks(in: file)
      where Self.bareTaskAllowed[file.path]?[name] == nil {
        offenses.append(Offense(file, line))
      }
    }
    #expect(offenses.isEmpty, Self.ownedTasks.comment(offenses))
  }

  @Test("Every exemption still names a declaration that holds a bare Task")
  func exemptionsAreCurrent() throws {
    for (path, names) in Self.bareTaskAllowed {
      let held = Set(Self.storedTasks(in: try SourceScanner.file(path)).map(\.name))
      for name in names.keys {
        #expect(
          held.contains(name),
          "\(path) no longer stores a bare Task in `\(name)`; remove its exemption")
      }
    }
  }

  /// The scan catches what the old member-depth pattern let through, each shape once.
  @Test("Tasks held in nested types, collections and locks are found; locals are not")
  func scannerFindsEveryStoredShape() {
    let source = """
      actor Owner {
        private var plain: Task<Void, Never>?
        private struct Entry {
          let task: Task<Void, Never>
        }
        var byKey: [String: Task<Void, Never>] = [:]
        var queued: [Task<Void, Never>] = []
        static var shared: Task<Void, any Error>?
        private let state = Locked<(task: Task<Void, Never>?, done: Bool)>((nil, false))
        private var answer: Task<Int, Never>?
        func work() {
          var local: Task<Void, Never>?
          let job = Task<Void, Never> { }
          pump.run {
            var settle: Task<Void, Never>?
          }
        }
        var computed: Int {
          let inner: Task<Void, Never>? = nil
          return 0
        }
      }
      """
    let file = SourceFile(path: "Example.swift", url: URL(fileURLWithPath: "/"), text: source)
    #expect(
      Self.storedTasks(in: file).map(\.name)
        == ["plain", "task", "byKey", "queued", "shared", "state"])
  }

  /// Every `var` or `let` declared directly in a type body whose declaration names a
  /// `Task<Void, …>`, with its name.
  ///
  /// Scopes are tracked by brace: one opened by a `struct`, `class`, `actor`, `enum` or
  /// `extension` header is a type body, any other (a function, a closure, an accessor) is not,
  /// and a declaration counts only when the innermost scope is a type body.
  static func storedTasks(in file: SourceFile) -> [(line: SourceLine, name: String)] {
    let declaration =
      /^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:private|fileprivate|internal|package|public|open|nonisolated|static|final|lazy|weak|unowned)(?:\(set\))?\s+)*(?:var|let)\s+(\w+)/
    let typeHeader = /(?:^|\s)(?:struct|class|actor|enum|extension)\s+\w/
    let literal = /"(?:[^"\\]|\\.)*"/
    var found: [(line: SourceLine, name: String)] = []
    var scopes: [Bool] = []
    var header = ""
    var inMultilineString = false
    for line in file.lines {
      if line.code.components(separatedBy: "\"\"\"").count.isMultiple(of: 2) {
        inMultilineString.toggle()
        continue
      }
      if inMultilineString { continue }
      let code = line.code.replacing(literal, with: "\"\"")
      if scopes.last ?? true, code.contains("Task<Void,"),
        let match = code.firstMatch(of: declaration)
      {
        found.append((line, String(match.1)))
      }
      for character in code {
        switch character {
        case "{":
          scopes.append(header.contains(typeHeader) && !header.contains("func "))
          header = ""
        case "}":
          _ = scopes.popLast()
          header = ""
        default:
          header.append(character)
        }
      }
      header.append(" ")
    }
    return found
  }

  /// A service's `stop()` that only CANCELS returns while the old body still runs, so a
  /// restart puts the next instance beside it: a scheduled message read by the old sweep was
  /// sent after it had been canceled. `OwnedTask.stop()` cancels and waits.
  @Test("A service stops its owned tasks rather than canceling them")
  func serviceStopsWait() throws {
    let offenses = try Self.cancellations(
      under: ["Sources/BlueBubblesServerCore/Composition/Services"], minimum: 10,
      inside: "func stop() async {")
    #expect(offenses.isEmpty, Self.serviceStops.comment(offenses))
  }

  /// The app's half of the same rule. A child model follows the server on an `OwnedTask` and
  /// clears what it held in `detach`; a follow canceled while suspended in its seed resumes
  /// and writes, so a `detach` that only cancels lets a stopped server's state land after
  /// the clear. `AppModel`'s one follow of its own, the Dock settings, is stopped the same
  /// way, by its entry on the attachment list.
  @Test("A child model's detach stops its owned tasks rather than canceling them")
  func childModelDetachWaits() throws {
    let offenses = try Self.cancellations(
      under: ["Sources/BlueBubblesApp/Models", "Sources/BlueBubblesAppCore/Models"], minimum: 10,
      inside: "func detach(")
    #expect(offenses.isEmpty, Self.detachStops.comment(offenses))
  }

  /// Every `<name>.cancel()` on an `OwnedTask` the same file declares, inside the body of a
  /// function whose declaration line contains `declaration`.
  private static func cancellations(
    under directories: [String], minimum: Int, inside declaration: String
  ) throws -> [Offense] {
    let files = try SourceScanner.files(under: directories, minimum: minimum)
    let owned = try SourceScanner.regex(
      #"let (\w+) = OwnedTask\(\)"#, as: (Substring, Substring).self)
    var offenses: [Offense] = []
    for file in files {
      let lines = file.lines
      let names = Set(
        lines.compactMap { line in line.code.firstMatch(of: owned).map { String($0.1) } })
      guard !names.isEmpty else { continue }
      for (index, line) in lines.enumerated() where line.code.contains(declaration) {
        var depth = 0
        for body in lines[index...] {
          depth += body.code.filter { $0 == "{" }.count - body.code.filter { $0 == "}" }.count
          if names.contains(where: { body.code.contains("\($0).cancel()") }) {
            offenses.append(Offense(file, body))
          }
          if depth == 0 { break }
        }
      }
    }
    return offenses
  }
}
