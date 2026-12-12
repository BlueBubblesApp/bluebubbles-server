//  PageModelPolicyTests
//  A view does not sequence server calls, and does not hand-write a busy flag.
//
//  Two shapes the app's guide names as the ones a page model and an `ActionRunner` replace, and
//  that nothing held: the rule was followed on some pages and not others, so the Message Search
//  section read five things in a `private func` and kept an `isRebuilding` beside its status,
//  while the page beside it had a model a test could drive.
//
//  - **A `private func … async` on a view that calls the app model twice or more** (`await
//    model.` two or more times in its body) is a sequence no test can reach: touching a SwiftUI
//    `View` from a test process traps. It goes in a page model in `Models/`, over doors a test
//    fakes. `await model.report(` is not counted: it is the failure path handing an error to the
//    alert center, not a step. A count of calls is a proxy, so the exceptions are named: a
//    dispatch whose branches each make one call, or one write spelled two ways by branch.
//  - **A hand-written busy flag**: an `@State private var is…ing` set to `true` and then set
//    back to `false` after an `await` (or in a `defer`) in the same block. It is "a flag beside
//    an outcome" with the clearing written by hand; an `ActionRunner` is the flag, the outcome
//    and the attribution once, and `ScreenModel.isReading` is the flag for a read. Matched on
//    the flag around an `await`, not on a status variable beside it, because what the flag sits
//    beside is named differently on every page (`status`, `handoff`, a `String?`).

import BBTestCore
import Testing

@Suite("Page model policy")
struct PageModelPolicyTests {

  static let sequenceRule = PolicyRule(
    rule: "A page that sequences server calls has a page model in `Models/`: a view's "
      + "`private func … async` calls the app model at most once.",
    fix: "Move the sequence into an `@Observable` page model over the doors it needs, held as "
      + "`@State` and built in `init`; a read that is the page's content is a `ScreenModel`.",
    home:
      #"Sources/BlueBubblesApp/CLAUDE.md, "A page that sequences server calls has a page model in `Models/`""#
  )

  static let busyFlagRule = PolicyRule(
    rule: "A view does not hand-write a busy flag: no `@State` `is…ing` set around an `await`.",
    fix: "Use an `ActionRunner` (`runner.isRunning`) for an action, or `ScreenModel.isReading` "
      + "for a read.",
    home:
      #"Sources/BlueBubblesApp/CLAUDE.md, "A one-off action's busy flag and outcome are an `ActionRunner`""#
  )

  /// Functions that call the model twice and are not a sequence, by `path#function`.
  static let allowedSequences: [String: String] = [
    "Sources/BlueBubblesApp/Views/NotificationsView.swift#perform":
      "a dispatch over `AlertAction`: marks the alert read, then each branch makes one call, "
      + "and where a branch goes is `AlertActionRouting`'s",
    "Sources/BlueBubblesApp/Views/WebhookEditor.swift#save":
      "one write, `update` or `register` by branch, inside the runner",
  ]

  /// Busy flags that are not beside an outcome, by `path#flag`.
  static let allowedFlags: [String: String] = [
    "Sources/BlueBubblesApp/Views/Components/SecretField.swift#isRevealing":
      "a component's spinner over a closure its caller hands it; the caller owns the outcome "
      + "and reports a refused read in its own footnote"
  ]

  @Test("A view's private async function calls the app model at most once")
  func viewsDoNotSequence() throws {
    let files = try Self.viewFiles()
    var found: Set<String> = []
    var offenses: [Offense] = []
    for file in files {
      for function in Self.asyncFunctions(in: file) where function.modelCalls >= 2 {
        let key = "\(file.path)#\(function.name)"
        found.insert(key)
        guard Self.allowedSequences[key] == nil else { continue }
        offenses.append(
          Offense(
            path: file.path, line: function.line,
            text: "\(function.name) calls the model \(function.modelCalls) times"))
      }
    }
    #expect(offenses.isEmpty, Self.sequenceRule.comment(offenses))
    let stale = Set(Self.allowedSequences.keys).subtracting(found).sorted()
    #expect(stale.isEmpty, "Allowed sequences that no longer exist; remove them: \(stale)")
  }

  @Test("A view does not hand-write a busy flag around an await")
  func viewsDoNotHandWriteBusyFlags() throws {
    let files = try Self.viewFiles()
    var found: Set<String> = []
    var offenses: [Offense] = []
    for file in files {
      for flag in Self.busyFlags(in: file) {
        let key = "\(file.path)#\(flag.name)"
        found.insert(key)
        guard Self.allowedFlags[key] == nil else { continue }
        offenses.append(
          Offense(path: file.path, line: flag.line, text: "\(flag.name) is set around an await"))
      }
    }
    #expect(offenses.isEmpty, Self.busyFlagRule.comment(offenses))
    let stale = Set(Self.allowedFlags.keys).subtracting(found).sorted()
    #expect(stale.isEmpty, "Allowed busy flags that no longer exist; remove them: \(stale)")
  }

  /// The detectors, against the shapes they replace. A scan whose detector matches nothing
  /// passes over a tree full of offenders, so each is shown to fire.
  @Test("Both detectors fire on the shapes they replace, and not on the ones that replaced them")
  func detectorsFire() {
    let sequenced = SourceFile(
      path: "Views/Example.swift", url: Repository.url("Views/Example.swift"),
      text: """
        struct Example: View {
          @State private var isRebuilding = false
          private func refresh() async {
            let enabled = try? await model.settings.get(Settings.searchIndexEnabled)
            guard enabled == true, let index = model.messaging.searchIndex else { return }
            _ = await model.serviceState.health()
          }
          private func rebuild() async {
            isRebuilding = true
            defer { isRebuilding = false }
            await model.report(error, while: "rebuild")
          }
          private func check() {
            Task {
              isRebuilding = true
              _ = await page.look()
              isRebuilding = false
            }
          }
          var body: some View {
            Button("Configure") { isRebuilding = true }
              .task { await page.refresh() }
              .sheet(isPresented: $isRebuilding) { Done { isRebuilding = false } }
          }
        }
        """)
    let functions = Self.asyncFunctions(in: sequenced)
    #expect(functions.map(\.name) == ["refresh", "rebuild"])
    #expect(functions.map(\.modelCalls) == [2, 0], "a report on the failure path is not a step")
    #expect(Self.busyFlags(in: sequenced).map(\.line) == [9, 15])

    let narrowed = SourceFile(
      path: "Views/Narrowed.swift", url: Repository.url("Views/Narrowed.swift"),
      text: """
        struct Narrowed: View {
          let permissions: PermissionsModel
          private func ask() async {
            await permissions.request(id)
            await permissions.refresh()
          }
        }
        """)
    #expect(
      Self.asyncFunctions(in: narrowed).map(\.modelCalls) == [2],
      "a child model handed in place of the app model is counted like the app model")
  }

  // MARK: - Reading the tree

  private static func viewFiles() throws -> [SourceFile] {
    try SourceScanner.swiftFiles(under: "Sources/BlueBubblesApp/Views", minimum: 40)
      .filter { $0.code.contains(": View") }
  }

  struct AsyncFunction: Equatable {
    let name: String
    let line: Int
    let modelCalls: Int
  }

  struct BusyFlag: Equatable {
    let name: String
    let line: Int
  }

  /// Every `private func … async` (static or not) and how many times its body awaits the model.
  static func asyncFunctions(in file: SourceFile) -> [AsyncFunction] {
    let code = unquotedCode(file)
    // The app model, and any child of it a narrowed view is handed instead (`let permissions:
    // PermissionsModel`): a view that stopped taking `AppModel` must not stop being scanned.
    let receivers = ["model"] + injectedModels(in: code)
    guard let declaration = try? Regex(#"private\s+(?:static\s+)?func\s+(\w+)[^{]*?\basync\b"#),
      let call = try? Regex(
        #"await\s+(?:"# + receivers.joined(separator: "|") + #")\.(?!report\()"#)
    else { return [] }
    return code.matches(of: declaration).compactMap { match in
      guard let name = match.output[1].substring.map(String.init),
        let body = block(in: code, from: match.range.upperBound)
      else { return nil }
      return AsyncFunction(
        name: name, line: line(of: match.range.lowerBound, in: code),
        modelCalls: code[body].matches(of: call).count)
    }
  }

  /// Every `@State private var is…ing` set to `true` and back to `false` after an `await`, or in
  /// a `defer`, before the block that set it closes.
  /// The names a view holds a child of the app model under: a `let` whose type is one of the
  /// models in `Models/`, which is what a view handed less than `AppModel` holds instead.
  static func injectedModels(in code: String) -> [String] {
    guard let stored = try? Regex(#"\blet\s+(\w+)\s*:\s*\w+Model\b"#) else { return [] }
    return code.matches(of: stored).compactMap { $0.output[1].substring.map(String.init) }
  }

  static func busyFlags(in file: SourceFile) -> [BusyFlag] {
    let code = unquotedCode(file)
    guard let state = try? Regex(#"@State\s+private\s+var\s+(is\w+ing)\b"#) else { return [] }
    var flags: [BusyFlag] = []
    for match in code.matches(of: state) {
      guard let name = match.output[1].substring.map(String.init),
        let raised = try? Regex(#"\b\#(name)\s*=\s*true\b"#),
        let deferred = try? Regex(#"defer\s*\{\s*\#(name)\s*=\s*false"#),
        let lowered = try? Regex(#"\b\#(name)\s*=\s*false\b"#),
        let suspends = try? Regex(#"\bawait\b"#)
      else { continue }
      for raise in code.matches(of: raised) {
        let rest = code[
          raise.range.upperBound..<enclosingEnd(in: code, from: raise.range.upperBound)]
        let isBusyFlag: Bool
        if rest.firstMatch(of: deferred) != nil {
          isBusyFlag = true
        } else if let lower = rest.firstMatch(of: lowered) {
          isBusyFlag =
            rest[rest.startIndex..<lower.range.lowerBound].firstMatch(of: suspends) != nil
        } else {
          isBusyFlag = false
        }
        if isBusyFlag {
          flags.append(BusyFlag(name: name, line: line(of: raise.range.lowerBound, in: code)))
        }
      }
    }
    return flags
  }

  // MARK: - Text

  /// The file with comments and the contents of string literals removed, line for line, so a
  /// brace or a word in a message cannot move a match.
  private static func unquotedCode(_ file: SourceFile) -> String {
    file.lines.map(\.unquoted).joined(separator: "\n")
  }

  /// The body of the block whose opening brace is the first one at or after `start`.
  private static func block(in code: String, from start: String.Index) -> Range<String.Index>? {
    guard let open = code[start...].firstIndex(of: "{") else { return nil }
    let bodyStart = code.index(after: open)
    return bodyStart..<enclosingEnd(in: code, from: bodyStart)
  }

  /// Where the block that `start` sits in closes: its closing brace, or the end of the text.
  private static func enclosingEnd(in code: String, from start: String.Index) -> String.Index {
    var depth = 0
    var index = start
    while index < code.endIndex {
      switch code[index] {
      case "{": depth += 1
      case "}":
        if depth == 0 { return index }
        depth -= 1
      default: break
      }
      index = code.index(after: index)
    }
    return code.endIndex
  }

  private static func line(of index: String.Index, in code: String) -> Int {
    code[code.startIndex..<index].reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
  }
}
