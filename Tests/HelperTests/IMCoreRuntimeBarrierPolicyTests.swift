//  IMCoreRuntimeBarrierPolicyTests
//  Every call the helper makes into Objective-C runs inside the exception barrier.
//
//  Swift cannot catch an Objective-C `@throw`, and an uncaught one is `abort()` inside the
//  user's Messages. The failure this prevents is a door that LOOKS guarded: `send` and
//  `callBool` are used for writes (`addHandler:`, `setLocalUserIsTyping:`), and a raise from
//  one of those outside the barrier unwinds through Swift frames, abandons the dispatch task
//  after the write applied, and leaves the caller waiting out its timeout.
//
//  Two halves. The scan holds the shape: inside `IMCoreRuntime.swift`, a `perform` (or a call
//  through a typed IMP, should one ever be added, bound as `imp`) sits inside a `guarding`
//  closure, and nothing outside that file takes an IMP for itself. The behavioral tests prove the barrier is
//  really there: each one raises from the callee, and without the barrier the test process
//  aborts rather than failing.

import BBTestCore
import Foundation
import HelperShared
import Testing

@Suite("IMCoreRuntime barrier policy")
struct IMCoreRuntimeBarrierPolicyTests {

  static let home = #"Helper/AGENTS.md, "Always go through `IMCoreRuntime`""#

  static let guardedDispatches = PolicyRule(
    rule: "Inside `IMCoreRuntime`, every dispatch into Objective-C runs inside `guarding`, so a "
      + "raise is an error rather than an abort inside Messages.",
    fix: "Wrap the call in `try guarding(selectorName) { … }`.",
    home: home)

  static let namedIMPs = PolicyRule(
    rule: "A typed IMP is bound as `let imp = …`, the one spelling the dispatch scan recognizes.",
    fix: "Rename the binding to `imp`.",
    home: home)

  static let noRawDispatch = PolicyRule(
    rule: "Nothing outside `IMCoreRuntime` calls an IMP or performs a selector itself.",
    fix: "Go through `IMCoreRuntime`.",
    home: home)

  static let guardedCSymbols = PolicyRule(
    rule: "A C symbol called through a `@convention(c)` cast runs inside "
      + "`IMCoreRuntime.guarding`, because no door can reach it.",
    fix: "Call the symbol inside `IMCoreRuntime.guarding`.",
    home: home)

  static let mainActorAsyncHelpers = PolicyRule(
    rule: "Every `async` function inside the Messages and FaceTime helpers runs on `@MainActor`, "
      + "so Swift 6.1 does not hop onto the cooperative pool before calling IMCore or "
      + "TelephonyUtilities.",
    fix: "Annotate the enclosing type or the function with `@MainActor`.",
    home: home)

  private static let door = "Helper/HelperShared/IMCoreRuntime.swift"

  /// Whether a code line DISPATCHES: a `perform` or a call through a typed IMP.
  private static func dispatches(_ code: String) -> Bool {
    code.contains(".perform(selector") || code.contains("imp(target")
  }

  @Test("Inside IMCoreRuntime, every dispatch is inside `guarding`")
  func doorDispatchesAreGuarded() throws {
    let file = try SourceScanner.file(Self.door)
    let lines = file.codeLines
    var dispatches = 0
    var offenses: [Offense] = []
    for (index, line) in lines.enumerated() where Self.dispatches(line.code) {
      dispatches += 1
      // Walk back to whichever comes first: the `guarding(` that opens the closure this
      // dispatch is in, or the declaration of the function it is in. Neither closure nor
      // function nests the other here, so the first one found decides.
      let opener = lines[...index].reversed().first {
        $0.code.contains("guarding(") || $0.code.contains(" func ")
      }
      if opener?.code.contains("guarding(") != true {
        offenses.append(Offense(file, line))
      }
    }
    // Non-vacuity: `send` performs three ways. Every other door goes through `invoke`,
    // whose barrier is the shim's.
    #expect(dispatches >= 3, "expected the door's dispatches; found \(dispatches)")
    #expect(offenses.isEmpty, Self.guardedDispatches.comment(offenses))

    // A typed IMP bound under any other name would be invisible to the scan above.
    let unnamed = SourceScanner.offenses(in: [file]) { _, line in
      line.code.contains("unsafeBitCast(") && !line.code.contains("let imp = ")
    }
    #expect(unnamed.isEmpty, Self.namedIMPs.comment(unnamed))
  }

  @Test("Nothing outside IMCoreRuntime calls an IMP or a C symbol unguarded")
  func nothingDispatchesAroundTheDoor() throws {
    let sources = try SourceScanner.swiftFiles(under: "Helper", minimum: 11)
      .filter { $0.path != Self.door }
    let rawIMPs = SourceScanner.offenses(in: sources) { _, line in
      line.code.contains("method_getImplementation(")
        || (line.code.contains(".perform(") && line.code.contains("Selector"))
    }
    #expect(rawIMPs.isEmpty, Self.noRawDispatch.comment(rawIMPs))

    // A C function looked up by name is called through a `@convention(c)` cast, which no
    // door can reach; such a file must call it inside `IMCoreRuntime.guarding`.
    let unguarded = sources.filter {
      $0.code.contains("@convention(c)") && !$0.code.contains("IMCoreRuntime.guarding(")
    }
    #expect(unguarded.isEmpty, Self.guardedCSymbols.comment(unguarded.map(\.path)))
  }

  /// Under Swift 6.1, calling a `nonisolated async` helper from `@MainActor` immediately hops
  /// onto the cooperative thread pool before calling IMCore or TelephonyUtilities, where
  /// Apple's frameworks trap with `dispatch_assert_queue`.
  @Test("Every async function in the Messages and FaceTime helpers is @MainActor-isolated")
  func everyAsyncHelperRunsOnMainActor() throws {
    let helperFiles =
      try SourceScanner.swiftFiles(under: "Helper/BlueBubblesHelper", minimum: 10)
      + SourceScanner.swiftFiles(under: "Helper/BlueBubblesFaceTimeHelper", minimum: 5)

    let typeDecl = try SourceScanner.regex(
      #"^(?:(?:package|internal|private|fileprivate|final)\s+)*(?:enum|class|struct)\s+(\w+)\b"#)
    let extDecl = try SourceScanner.regex(
      #"^(?:(?:package|internal|private|fileprivate)\s+)*extension\s+(\w+)\b"#)
    let funcDecl = try SourceScanner.regex(#"\bfunc\s+\w+\b"#)

    // Pass 1: discover every top-level type declared `@MainActor`.
    var mainActorTypes: Set<String> = []
    for file in helperFiles {
      let lines = file.codeLines
      for (index, line) in lines.enumerated() {
        let trimmed = line.code.trimmingCharacters(in: .whitespaces)
        if let match = trimmed.firstMatch(of: typeDecl),
          Self.hasMainActorAttribute(in: lines, at: index)
        {
          mainActorTypes.insert(String(trimmed[match.output[1].range!]))
        }
      }
    }
    #expect(mainActorTypes.contains("IMCoreBridge"))
    #expect(mainActorTypes.contains("IMChatHistory"))
    #expect(mainActorTypes.contains("IMCoreQueries"))
    #expect(mainActorTypes.contains("IMStickerRemoval"))
    #expect(mainActorTypes.contains("FaceTimeBridge"))

    // Pass 2: verify every `func ... async` sits inside a `@MainActor` type/extension or
    // carries `@MainActor` itself.
    var checked = 0
    var offenses: [Offense] = []
    for file in helperFiles {
      let lines = file.codeLines
      var enclosingMainActor = false
      for (index, line) in lines.enumerated() {
        let trimmed = line.code.trimmingCharacters(in: .whitespaces)
        let indent = line.code.prefix { $0 == " " }.count
        if indent == 0 {
          if trimmed.firstMatch(of: typeDecl) != nil {
            enclosingMainActor = Self.hasMainActorAttribute(in: lines, at: index)
          } else if let match = trimmed.firstMatch(of: extDecl) {
            let target = String(trimmed[match.output[1].range!])
            enclosingMainActor =
              mainActorTypes.contains(target) || Self.hasMainActorAttribute(in: lines, at: index)
          }
        }

        guard trimmed.firstMatch(of: funcDecl) != nil else { continue }
        let signature = Self.signatureWindow(in: lines, from: index)
        guard signature.contains(" async") else { continue }
        checked += 1

        let funcMainActor = Self.hasMainActorAttribute(in: lines, at: index)
        if !enclosingMainActor && !funcMainActor {
          offenses.append(Offense(file, line))
        }
      }
    }

    // Non-vacuity: the two helpers together have >60 async entry points.
    #expect(checked >= 50, "expected >= 50 async helper functions; found \(checked)")
    #expect(offenses.isEmpty, Self.mainActorAsyncHelpers.comment(offenses))
  }

  private static func hasMainActorAttribute(in lines: [SourceLine], at index: Int) -> Bool {
    let start = max(0, index - 3)
    for cursor in stride(from: index, through: start, by: -1) {
      let trimmed = lines[cursor].code.trimmingCharacters(in: .whitespaces)
      if trimmed.contains("@MainActor") { return true }
      if cursor < index && !trimmed.hasPrefix("@") { break }
    }
    return false
  }

  private static func signatureWindow(in lines: [SourceLine], from index: Int) -> String {
    var parts: [String] = []
    let end = min(lines.count - 1, index + 4)
    for cursor in index...end {
      let code = lines[cursor].code
      if let brace = code.firstIndex(of: "{") {
        parts.append(String(code[..<brace]))
        break
      }
      parts.append(code)
    }
    return parts.joined(separator: " ")
  }
}

/// A target whose every method raises, one per dispatch shape the runtime has.
@objc final class RaisingTarget: NSObject {
  private func raise(_ name: String) -> Never {
    NSException(name: .invalidArgumentException, reason: name, userInfo: nil).raise()
    fatalError("unreachable")
  }
  @objc func noArguments() -> AnyObject? { raise("noArguments") }
  @objc func setValue(_ value: AnyObject?) { raise("setValue") }
  @objc func setFlag(_ flag: Bool) { raise("setFlag") }
  @objc func a(_ a: AnyObject?, b: AnyObject?, c: AnyObject?) { raise("a:b:c:") }
  @objc func a(_ a: AnyObject?, b: AnyObject?, c: AnyObject?, d: AnyObject?) {
    raise("a:b:c:d:")
  }
  @objc var flag: Bool { raise("flag") }
  @objc var count: Int { raise("count") }
  @objc var ratio: Double { raise("ratio") }
  @objc func matches(_ other: AnyObject?) -> Bool { raise("matches") }
}

@Suite("Every IMCoreRuntime door is behind the barrier")
struct IMCoreRuntimeDoorBarrierTests {

  /// Each of these would `abort()` the test process without the barrier, which is what a
  /// raise inside Messages does to the user's Messages.
  @Test("A raise through any door is an error, not an abort")
  func everyDoorCatches() {
    let target = RaisingTarget()
    #expect(throws: IMCoreLookupError.self) { try IMCoreRuntime.send(target, "noArguments") }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.send(target, "setValue:", "x")
    }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.callBool(target, "setFlag:", true)
    }
    #expect(throws: IMCoreLookupError.self) { try IMCoreRuntime.bool(target, "flag") }
    #expect(throws: IMCoreLookupError.self) { try IMCoreRuntime.integer(target, "count") }
    #expect(throws: IMCoreLookupError.self) { try IMCoreRuntime.double(target, "ratio") }
    #expect(throws: IMCoreLookupError.self) {
      try IMCoreRuntime.bool(target, "matches:", with: nil)
    }
  }

  @Test("The error names the selector and the exception's reason")
  func errorNamesTheCall() {
    do {
      try IMCoreRuntime.callBool(RaisingTarget(), "setFlag:", false)
      Issue.record("expected a raise")
    } catch let error as IMCoreLookupError {
      guard case .raised(let selector, let reason) = error else {
        Issue.record("expected .raised, got \(error)")
        return
      }
      #expect(selector == "setFlag:")
      #expect(reason.contains("setFlag"))
    } catch {
      Issue.record("unexpected error type: \(error)")
    }
  }
}
