//  FailureTranslationCoverageTests
//  The exhaustive walks are exhaustive because this says so, not because they happen to be.
//
//  `ChatFailureTests` opens by claiming it walks ALL chat operations rather than sampling,
//  and that the value is in the coverage being total. It was a literal array, complete by
//  coincidence, and its own comment admitted as much: "a new chat operation added without a
//  line here is the gap this cannot close." That is precisely the shape CLAUDE.md says ships
//  with a source scanner — a rule the compiler cannot check.
//
//  It mattered. The companion `SendFailureTests` made no exhaustiveness claim at all and
//  spot-checked four of thirteen message operations, so nine could have been missed with
//  nothing failing. Writing this scan is what found them, and they are covered now.
//
//  **The predicate is `withMessages` or `throughMessages`**, and it is the right one because
//  those ARE the translation: `MessagesDoor` holds the helper privately and hands it out only
//  inside `withMessages`, and the AppleScript backend goes through `throughMessages`. A call
//  that reaches Messages without one of them does not compile, so "reaches Messages" and
//  "calls one of the two" are the same set by construction rather than by a heuristic. What
//  this scan adds is the other half: that each such operation has a test.
//
//  Operations are keyed by TYPE and name, never name alone. The first version of this file
//  keyed on the bare name and so reported `FaceTimeInterface.leave` as covered, because
//  `ChatInterface.leave` is — one collision out of fifty-nine, silently granting a pass to
//  the exact kind of operation this exists to find. Each walk declares the type it exercises
//  and its table is read within that scope.
//
//  The assertion is EXACT, in both directions. A new operation with no test fails here. So
//  does covering an exempt one without deleting its line, which is what stops the exemption
//  list below from quietly becoming permanent.

import BBTestCore
import Foundation
import Testing

@Suite("Failure translation coverage")
struct FailureTranslationCoverageTests {

  static let home =
    #"Sources/BBInterfaces/CLAUDE.md, "Anything that reaches Messages goes through the door""#

  static let everyOperationWalked = PolicyRule(
    rule: "Every interface operation that reaches Messages has a failure-translation test, or "
      + "is declared as not walked.",
    fix: "Add the operation to the suite that walks its type, or to `knownUncovered` with the "
      + "reason.",
    home: home)

  static let exemptionsRetired = PolicyRule(
    rule: "An operation that IS walked is not also listed as uncovered.",
    fix: "Remove the operation from `knownUncovered`.",
    home: home)

  static let walksRegistered = PolicyRule(
    rule: "Every failure-translation suite on disk is registered in `walks`, or every assertion "
      + "here is blind to it.",
    fix: "Add the suite and the type it exercises to `walks`.",
    home: home)

  static let exemptionsReal = PolicyRule(
    rule: "Every `knownUncovered` entry names an operation that reaches Messages.",
    fix: "Remove the entry, or rename it to the operation's current name.",
    home: home)

  /// The suites that carry an operations table, and the interface each one exercises.
  ///
  /// The type matters: a table entry says `"leave"`, and which `leave` that is depends
  /// entirely on which suite the line is in.
  ///
  /// A suite may exercise several types (the send walk drives the message family's sender,
  /// editor and Send Later interface through one `MessageInterfaces`). Each entry is then
  /// credited to the ONE listed type that declares an operation of that name, and a name two
  /// of them declare is reported rather than credited to both: crediting by name alone is
  /// the collision described in the file header.
  private static let walks: [(file: String, types: [String])] = [
    (file: "ChatFailureTests.swift", types: ["ChatInterface"]),
    (
      file: "SendFailureTests.swift",
      types: ["MessageSender", "MessageEditor", "SendLaterInterface"]
    ),
    (file: "FaceTimeFailureTests.swift", types: ["FaceTimeInterface"]),
    (file: "HandleFailureTests.swift", types: ["HandleInterface"]),
    (file: "AttachmentFailureTests.swift", types: ["AttachmentInterface"]),
    (file: "FindMyFailureTests.swift", types: ["FindMyInterface"]),
    (file: "AccountFailureTests.swift", types: ["AccountInterface"]),
    (file: "StickerFailureTests.swift", types: ["StickerInterface"]),
    (file: "PollFailureTests.swift", types: ["PollInterface"]),
    (file: "AppMessageFailureTests.swift", types: ["AppBalloonInterface"]),
  ]

  /// Operations that reach Messages and have no failure-translation test yet.
  ///
  /// Any entry is a promise that the gap is known, not that it is acceptable — and its
  /// reason must name a specific obstacle, because a vague one is how a list like this
  /// becomes permanent.
  ///
  /// Empty, and that is the point.
  ///
  /// It started at twenty-three, and every entry came off for a different reason than the
  /// one written beside it: two harnesses that already existed, a file the scan had never
  /// been pointed at, a gate whose first attempt is always allowed, a version that only
  /// needed injecting, and a fixture row nobody had written. Not one entry was retired by
  /// the effort its note estimated.
  ///
  /// Kept rather than deleted because the shape is still needed: the three assertions below
  /// are what make an addition here cost a sentence and a reason rather than nothing, and
  /// what make it fail the moment the gap is actually closed.
  private static let knownUncovered: Set<String> = []

  @Test("Every operation that reaches Messages is walked, or declared as not walked")
  func coverageIsExact() throws {
    let reaching = try Self.operationsReachingMessages()
    let walked = try Self.operationsUnderTest()

    // The floor. Without it a scan that stopped matching — a rename, a moved directory, a
    // regex typo — is indistinguishable from a tree with nothing to find, and passes.
    #expect(reaching.count > 40, "the scan found too few operations to mean anything")
    #expect(walked.count > 30, "the scan found too few tested operations to mean anything")

    let missing = reaching.subtracting(walked).subtracting(Self.knownUncovered)
    #expect(missing.isEmpty, Self.everyOperationWalked.comment(missing.sorted()))
  }

  @Test("An operation that IS walked is not also listed as uncovered")
  func exemptionsAreRetired() throws {
    // The direction that keeps the list above shrinking. Without it, covering an exempt
    // operation leaves its line behind, and the next reader takes a stale list as the
    // current state of the world.
    let stale = Self.knownUncovered.intersection(try Self.operationsUnderTest())
    #expect(stale.isEmpty, Self.exemptionsRetired.comment(stale.sorted()))
  }

  @Test("Every failure-translation suite is registered as a walk")
  func everyWalkIsRegistered() throws {
    // The hole this closes cost three false entries in `knownUncovered`. `HandleInterface`
    // and `AttachmentInterface` were fully tested in a file this scan had simply never been
    // pointed at, so their operations were reported as uncovered while passing — the reading
    // that is wrong in both directions at once.
    //
    // A walk that exists and is not listed is invisible to every assertion in this file, so
    // the listing itself has to be checked against the directory rather than against memory.
    let onDisk = try SourceScanner.files(under: [Self.suites], recursive: false)
      .map(\.name)
      .filter { $0.hasSuffix("FailureTests.swift") }

    let unregistered = Set(onDisk).subtracting(Self.walks.map(\.file))
    #expect(unregistered.isEmpty, Self.walksRegistered.comment(unregistered.sorted()))
  }

  @Test("Every exemption names a real operation")
  func exemptionsAreReal() throws {
    // And the direction that keeps it from collecting names that no longer exist: a deleted
    // or renamed operation must not leave a permanent excuse behind.
    let phantom = Self.knownUncovered.subtracting(try Self.operationsReachingMessages())
    #expect(phantom.isEmpty, Self.exemptionsReal.comment(phantom.sorted()))
  }

  // MARK: - The scans

  /// Where the walks live: beside the handlers, because what each one asserts is the
  /// envelope `ErrorRenderer` builds from the interface's refusal.
  private static let suites = "Tests/BBHandlersTests"

  /// Public functions in `BBInterfaces` whose body calls `withMessages` or
  /// `throughMessages`, as `Type.name`.
  ///
  /// The owning type is tracked by the nearest preceding `extension` / `actor` / `struct`
  /// declaration at column zero, because the file name does not give it: `ChatInterface`'s
  /// operations live in `ChatInterface+Administration.swift`.
  ///
  /// Function bodies are bounded by the NEXT declaration rather than by counting braces: a
  /// brace counter has to understand string literals, comments and closures to be right, and
  /// the first draft of this scan reported `markSpam` as not reaching Messages because of one.
  /// Comments are removed first, so a sentence naming either wrapper reaches nothing.
  private static func operationsReachingMessages() throws -> Set<String> {
    try reachingMessages.get()
  }

  /// Built once: two tests ask, and the scan reads every line of the interface layer.
  private static let reachingMessages = Result { try scanOperationsReachingMessages() }

  private static func scanOperationsReachingMessages() throws -> Set<String> {
    var found: Set<String> = []
    for file in try SourceScanner.files(under: ["Sources/BBInterfaces"], recursive: false) {
      let lines = file.lines.map(\.code)
      var owner: String?
      for (index, line) in lines.enumerated() {
        if let declared = Self.declaredType(in: line) { owner = declared }
        guard let owner, let name = Self.declaredOperation(in: line) else { continue }

        let rest = lines[(index + 1)...]
        let body = rest.prefix { Self.declaredOperation(in: $0) == nil }
        let text = body.joined(separator: "\n")
        if text.contains("withMessages(") || text.contains("throughMessages") {
          found.insert("\(owner).\(name)")
        }
      }
    }
    return found
  }

  /// `extension X`, `package actor X`, `struct X` — at column zero, so a nested type inside a
  /// function body is not mistaken for the file's own.
  ///
  /// A line that does not start with a letter is rejected before the pattern runs: a `Regex`
  /// on every line of the layer was most of what this scan cost.
  private static func declaredType(in line: String) -> String? {
    guard line.first?.isLetter == true else { return nil }
    let pattern =
      /^(?:package |internal |private )?(?:extension|actor|struct|final class|class|enum) ([A-Za-z_][A-Za-z0-9_]*)/
    return (try? pattern.firstMatch(in: line)).flatMap { $0.map { String($0.1) } }
  }

  /// `  package func name` at one level of indentation: a member, not a nested local function.
  private static func declaredOperation(in line: String) -> String? {
    guard line.hasPrefix("  package func ") else { return nil }
    let pattern = /^  package func ([A-Za-z_][A-Za-z0-9_]*)/
    return (try? pattern.firstMatch(in: line)).flatMap { $0.map { String($0.1) } }
  }

  /// The names in the suites' operations tables, qualified by the type each suite exercises:
  /// `("name", { … })`, in either the inline or the wrapped form the formatter produces.
  private static func operationsUnderTest() throws -> Set<String> {
    var found: Set<String> = []
    let reaching = try operationsReachingMessages()
    for walk in walks {
      let source = try SourceScanner.file("\(suites)/\(walk.file)").code
      // A quoted identifier, optionally with an argument suffix that distinguishes two
      // entries for one function (`setTyping(true)`), then a comma and a closure.
      let pattern = /"([A-Za-z_][A-Za-z0-9_]*)(?:\([^)"]*\))?"\s*,\s*\{/
      for match in source.matches(of: pattern) {
        let name = String(match.1)
        if walk.types.count == 1 {
          found.insert("\(walk.types[0]).\(name)")
          continue
        }
        let owners = walk.types.filter { reaching.contains("\($0).\(name)") }
        found.insert(
          owners.count == 1 ? "\(owners[0]).\(name)" : "ambiguous:\(walk.file):\(name)")
      }
    }
    return found
  }

  @Test("A walk over several types names each operation on exactly one of them")
  func multiTypeWalksAreUnambiguous() throws {
    let ambiguous = try Self.operationsUnderTest().filter { $0.hasPrefix("ambiguous:") }
    #expect(ambiguous.isEmpty, Self.walksUnambiguous.comment(ambiguous.sorted()))
  }

  static let walksUnambiguous = PolicyRule(
    rule: "An entry in a walk over several interfaces names an operation exactly one of them "
      + "declares.",
    fix: "Split the walk by type, or rename the entry to the operation it exercises.",
    home: home)

  @Test("Nothing hands the helper back out of the door")
  func theHelperDoesNotEscape() throws {
    // `withMessages(for:) { $0 }` compiles, and returns the helper the door exists to keep:
    // every call made on it afterwards is the unwrapped call. The door is the type system's
    // half of the rule; this is the scan's.
    let escape = /withMessages\([^)]*\)\s*\{\s*(?:\$0|(\w+)\s+in\s+\1)\s*\}/
    var found: [String] = []
    for file in try SourceScanner.files(under: ["Sources/BBInterfaces"], recursive: false) {
      for (index, line) in file.lines.enumerated() where line.code.contains(escape) {
        found.append("\(file.name):\(index + 1): \(line.code)")
      }
    }
    #expect(found.isEmpty, Self.helperStaysInside.comment(found))
  }

  static let helperStaysInside = PolicyRule(
    rule: "The helper is used inside `withMessages`, never returned from it.",
    fix: "Make the call inside the closure, so its failure is translated.",
    home: home)
}
