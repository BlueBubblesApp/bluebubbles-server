//  ViewPlumbingPolicyTests
//  The shapes a view used to build by hand, refused now that each has one door.
//
//  Each scan reads the tree through `SourceScanner`, ignores comments, and prints every
//  offender with its file and line, in the shape of `ServerStoppedNoticeTests`: a SwiftUI view
//  cannot be inspected from a test process without trapping, so the source is what is checked.

import BBTestCore
import Foundation
import Testing

@Suite("View plumbing policy")
struct ViewPlumbingPolicyTests {

  static let presenceBindings = PolicyRule(
    rule: "A presentation over an optional goes through `Binding.isPresent`, never a hand-built "
      + "`get: { x != nil }` binding.",
    fix: "Use `.isPresent($optional)` or `.isPresent({ … }, dismiss: { … })`.",
    home: "Sources/BlueBubblesApp/AGENTS.md, "
      + #""A dialog presented over an optional is `.isPresent($optional)`""#)

  static let settingsDoor = PolicyRule(
    rule: "A view reaches settings through `model.settings`, never the raw `SettingsStore`.",
    fix: "Replace the store read or write with the `model.settings` call.",
    home: #"Sources/BlueBubblesApp/AGENTS.md, "Settings have one door, `model.settings`""#)

  static let noSubscriptions = PolicyRule(
    rule: "A view never subscribes to a stream of changes itself: the model follows the store.",
    fix: "Follow on the model and key a `.task(id:)` on `model.settings.version(of:)`.",
    home: #"Sources/BlueBubblesApp/AGENTS.md, "Live state is followed, never polled""#)

  static let builtOnce = PolicyRule(
    rule: "An object a view owns is built once, on its first read: never `State(initialValue:)` "
      + "or `State(wrappedValue:)`, which build a new one on every pass of the parent and keep "
      + "the first.",
    fix: "Declare it `@BuiltOnce` and assign `_x = BuiltOnce(wrappedValue: model.pages.x())`; "
      + "a page model is built by `PageModels`.",
    home: "Sources/BlueBubblesApp/AGENTS.md, "
      + #""A page that sequences server calls has a page model in `Models/`""#)

  static let oneWayIn = PolicyRule(
    rule: "A view is handed what it reads explicitly; the app model is never put in, or read "
      + "from, the SwiftUI environment beside being passed.",
    fix: "Pass the model, or the narrower value the view reads, as a parameter.",
    home: #"Sources/BlueBubblesApp/AGENTS.md, "Views take what they read""#)

  static let noWriteOnDisappear = PolicyRule(
    rule: "Nothing commits or writes a setting in `.onDisappear`, where a refusal cannot be "
      + "shown.",
    fix: "Keep the edit with `model.settings.keepDraft` and commit where the failure can be "
      + "shown.",
    home: #"Sources/BlueBubblesApp/AGENTS.md, "Nothing writes a setting on the way out""#)

  // MARK: - Presence bindings

  /// `Binding.isPresent` is the one way to present over an optional. Seven hand-written copies
  /// existed, in two shapes, and a copy that forgets to clear what it presented leaves a
  /// dialog that reopens on the next render.
  @Test("A presentation over an optional goes through Binding.isPresent")
  func noHandBuiltPresence() throws {
    let offenders = try Self.scan(
      Self.app, matching: #"get:\s*\{[^}]*!=\s*nil\s*\}"#,
      except: ["Binding+Presence.swift"])
    #expect(offenders.isEmpty, Self.presenceBindings.comment(offenders))
  }

  // MARK: - Settings

  /// `model.settings` (`SettingsModel`) is the one door from a view to a setting. A view
  /// holding the raw store did nothing when there was none: twenty-four
  /// `guard let store = model.settingsStore else { return }` across nine views, each a write
  /// that skipped itself and said nothing.
  /// `State(initialValue: Model(…))` in a view's `init` evaluates its argument on every
  /// re-initialization, which is every pass of the parent's body, and throws all but the first
  /// away: a `FieldEditor` and its `OwnedTask` per settings row per redraw.
  @Test("An object a view owns is built once, never by State(initialValue:)")
  func viewsBuildOwnedObjectsOnce() throws {
    // And the inline form for an owned object: `@State private var runner = ActionRunner()`
    // evaluates its initializer on every pass the same way.
    let offenders = try Self.scan(
      Self.views,
      matching: #"\bState\((initialValue|wrappedValue):"#
        + #"|@State\s+private\s+var\s+\w+\s*=\s*\w*(Model|Runner|Session|Editor|Query)\("#)
    #expect(offenders.isEmpty, Self.builtOnce.comment(offenders))
  }

  /// The model sat in the environment AND was passed explicitly, so a view could reach it
  /// either way and its parameters stopped saying what it used; one row read it from there.
  @Test("The app model is never in the SwiftUI environment")
  func appModelIsNotInTheEnvironment() throws {
    let offenders = try Self.scan(
      Self.app, matching: #"@Environment\(AppModel\.self\)|\.environment\(model\)"#)
    #expect(offenders.isEmpty, Self.oneWayIn.comment(offenders))
  }

  @Test("A view reaches settings through model.settings, never the raw store")
  func noRawSettingsStoreInViews() throws {
    let offenders = try Self.scan(Self.views, matching: #"\bSettingsStore\b|\bsettingsStore\b"#)
    #expect(offenders.isEmpty, Self.settingsDoor.comment(offenders))
  }

  /// A view never subscribes on its own. Five `for await … store.changes()` loops lived in
  /// views; the model follows the store and a view keys a `.task(id:)` on
  /// `model.settings.version(of:)` instead.
  @Test("A view never subscribes to a stream of changes itself")
  func noSubscriptionInViews() throws {
    let offenders = try Self.scan(Self.views, matching: #"\.changes\(\)"#)
    #expect(offenders.isEmpty, Self.noSubscriptions.comment(offenders))
  }

  /// A view being torn down cannot show what a write refused, so a write there is a refusal
  /// nobody sees: a rejected password sat in a field that no longer existed, saved as far as
  /// anyone could tell. Keep the edit (`model.settings.keepDraft`) and commit where the
  /// failure can be shown.
  ///
  /// Matched on what the closure CALLS: a commit or save of any name, or a settings write.
  /// A helper that writes under another name gets past this, which is why the helpers that
  /// exist are named for what they do (`keepUncommittedDraft`).
  @Test("Nothing commits or writes a setting in .onDisappear")
  func noWriteOnDisappear() throws {
    let write = try SourceScanner.regex(
      #"\b(commit|save)\w*\(|\.(set|write|reset|trySet|remove)\("#)
    var offenders: [String] = []
    var closures = 0
    try Self.forEachSource(in: Self.app) { file, lines in
      let source = lines.joined(separator: "\n")
      var searchFrom = source.startIndex
      while let opener = source[searchFrom...].range(of: ".onDisappear") {
        searchFrom = opener.upperBound
        let body = Self.braced(source, from: opener.upperBound)
        closures += 1
        guard body.contains(write) else { continue }
        let line = source[..<opener.lowerBound].filter { $0 == "\n" }.count + 1
        offenders.append(
          "\(file.path):\(line): .onDisappear "
            + body.replacingOccurrences(of: "\n", with: " ")
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " "))
      }
    }
    #expect(closures > 0, "found no .onDisappear at all; the scan is not reading the tree")
    #expect(offenders.isEmpty, Self.noWriteOnDisappear.comment(offenders))
  }

  // MARK: - Scanning

  /// The text between the first `{` at or after `start` and the brace that closes it.
  static func braced(_ source: String, from start: String.Index) -> Substring {
    guard let open = source[start...].firstIndex(of: "{") else { return "" }
    var depth = 0
    var position = open
    while position < source.endIndex {
      switch source[position] {
      case "{": depth += 1
      case "}":
        depth -= 1
        if depth == 0 { return source[open...position] }
      default: break
      }
      position = source.index(after: position)
    }
    return source[open...]
  }

  /// The app's two targets: the views and the shell, and the models and decisions they
  /// read, which build without SwiftUI. A rule about the app reads both.
  static var app: [String] { ["Sources/BlueBubblesApp", "Sources/BlueBubblesAppCore"] }
  static var views: String { "Sources/BlueBubblesApp/Views" }

  /// A path under either app target, written from that target's root (`Policy/X.swift`), so
  /// a rule that names a file by its role reads the same on both sides of the split.
  static func relative(_ path: String) -> String {
    for root in app where path.hasPrefix(root + "/") {
      return String(path.dropFirst(root.count + 1))
    }
    return path
  }
  /// The child models, on both sides of the split: a model that names `AppModel` or the
  /// composition root stays beside the views.
  static var models: [String] {
    ["Sources/BlueBubblesApp/Models", "Sources/BlueBubblesAppCore/Models"]
  }

  /// Every code line under `directory` matching `pattern`, outside the files whose paths end
  /// in one of `exempt`.
  ///
  /// With a FLOOR on what was read: a walk that finds no files passes, and the rule then
  /// stops being enforced while looking exactly like compliance.
  static func scan(
    _ directory: String, matching pattern: String, except exempt: Set<String> = [],
    minimumFiles: Int = 11
  ) throws -> [Offense] {
    try scan([directory], matching: pattern, except: exempt, minimumFiles: minimumFiles)
  }

  /// The same, over several directories read as one tree.
  static func scan(
    _ directories: [String], matching pattern: String, except exempt: Set<String> = [],
    minimumFiles: Int = 11
  ) throws -> [Offense] {
    let regex = try SourceScanner.regex(pattern)
    let files = try SourceScanner.files(under: directories, minimum: minimumFiles)
      .filter { file in !exempt.contains(where: file.path.hasSuffix) }
    return SourceScanner.offenses(in: files) { _, line in line.code.contains(regex) }
  }

  /// Calls `body` with each Swift file under `directory` and its lines with comments
  /// removed, so a sentence explaining a rule is not read as breaking it. Line numbers are
  /// preserved: `lines[n]` is line `n + 1`.
  static func forEachSource(
    in directory: String, _ body: (_ file: SourceFile, _ lines: [String]) throws -> Void
  ) throws {
    try forEachSource(in: [directory], body)
  }

  /// The same, over several directories read as one tree.
  static func forEachSource(
    in directories: [String], _ body: (_ file: SourceFile, _ lines: [String]) throws -> Void
  ) throws {
    for file in try SourceScanner.files(under: directories) {
      try body(file, file.lines.map(\.code))
    }
  }
}
