//  ReferenceCitationPolicyTests
//  No comment and no document points into another repository's source.
//
//  This repository is the source of truth for what it ships. A comment that names a file in
//  the Electron reference, the Flutter client or the Objective-C helper, with or without a line
//  number, is a pointer a reader cannot act on from here and one that rots the moment that tree
//  moves; it also invites the next writer to argue from "the reference does it this way" about
//  things a client cannot observe. What another codebase does is stated as a fact: what the
//  reference puts on the WIRE is held by a recorded fixture or a parity test, what the client
//  reads is held by the wire-shape tests, and what the helper did is a method name.
//
//  THE RULE. In a whole-line Swift comment, and anywhere in a governed document (fenced blocks
//  included, since a transcript of another codebase is the thing being banned), no token
//  names a TypeScript or Dart file, no token names an Objective-C file with a `:line` suffix
//  or the shipping helper's main file, and no token names a path into one of those
//  repositories, the reference's own directories (`services/`, `routers/`, `validators/`)
//  included. A header dump committed under `docs/headers/` is a file in this tree and may be
//  named, line and all.
//
//  NOR DOES A NAME IN CODE FONT POINT AT THE REFERENCE'S INTERNALS. A span whose leading name
//  the reference's TypeScript spells and this tree's code never does, and which is shaped like
//  one of the reference's own modules (a `…Router`, `…Validator`, `…Interface`, `…Service`,
//  `…Manager`, `…Middleware`, `…Transformer` or `…Utils`, or one of `internalRoots`), is a
//  pointer at code no client can observe. A wire key or an event name is spelled in this
//  tree's code, as a coding key or a literal, so a wire citation is never one of these.
//
//  WHAT IS NOT CHECKED. Code and string literals: the parity tooling that reads the reference's
//  tree spells its paths in code, and that is its job. The words "reference", "Electron",
//  "the client" and "the Objective-C helper" are vocabulary, not pointers, and stay.

import BBTestCore
import Foundation
import Testing

@Suite("Comments and documents never point into the reference server's source")
struct ReferenceCitationPolicyTests {

  static let noPointers = PolicyRule(
    rule: "A Swift comment or a document never names a file in another repository: no TypeScript "
      + "or Dart file, no Objective-C file with a line number, and no path into the reference, "
      + "the client or the helper.",
    fix: "State what that codebase does as a fact and name the fixture, test or method that "
      + "holds it; drop the file and the line.",
    home: #"docs/WRITING.md, "State the wire as a fact""#)

  /// A TypeScript or Dart file name, optionally with a `:line` or `:from-to` suffix; an
  /// Objective-C file with one, or the shipping helper's main file by name; or a path into
  /// one of the three repositories. Not a domain label: a Tailscale hostname ends in
  /// `.ts.net`, so a `.ts` followed by a dot and a letter is left alone. Compiled once;
  /// matching never mutates it.
  nonisolated(unsafe) static let pointer = try! SourceScanner.regex(
    #"[A-Za-z0-9_./*-]+\.(?:tsx?|dart)(?::[0-9]+(?:-[0-9]+)?)?(?![A-Za-z0-9])(?!\.[A-Za-z])"#
      + #"|[A-Za-z0-9_./-]+\.mm?:[0-9]+"#
      + #"|BlueBubblesHelper\.m|NetworkController\.m"#
      + #"|electron/packages|bluebubbles-(?:app|helper|composer)/|Messages/MacOS-11\+/"#
      + #"|(?:^|[^A-Za-z0-9_./-])(?:services|routers|validators|managers|middleware)/[A-Za-z*]"#)

  /// The literals `pointer` cannot match without: each alternative spells one of them. Every
  /// comment line and document line is tested with these first, because the pattern's leading
  /// run of path characters makes a regex pass over a line slow, and with it the scan was the
  /// second-longest test in the suite. `prefilterIsSound` holds the two together.
  static let pointerLiterals = [
    ".ts", ".dart", ".m", "electron/packages", "bluebubbles-", "Messages/MacOS-11+/",
    "services/", "routers/", "validators/", "managers/", "middleware/",
  ]

  /// Whether `text` could match `pointer` at all.
  static func mayPoint(_ text: String) -> Bool {
    pointerLiterals.contains { text.contains($0) }
  }

  /// The suffixes the reference's own modules are named with. A leading name with one of
  /// these, spelled only in the reference, is one of its classes or instances.
  static let internalSuffixes = [
    "Router", "Validator", "Interface", "Service", "Manager", "Middleware", "Transformer",
    "Utils", "Util",
  ]

  /// The reference's internals that carry no such suffix: its file-system helper, the
  /// updater instance, the Koa request context and the route-prefix table.
  static let internalRoots: Set<String> = ["FileSystem", "autoUpdater", "ctx", "HttpRoutes"]

  /// Identifiers the reference's TypeScript spells and this tree's code does not.
  ///
  /// This tree's code is every line of Swift under the source roots, the ObjC under
  /// `Helper/` and the header dumps. This file and `CommentReferencePolicyTests.swift` are
  /// left out, because each spells foreign names in literals as examples or exemptions.
  static func referenceOnlyNames() throws -> Set<String> { try builtReferenceOnly.get() }

  private static let builtReferenceOnly = Result<Set<String>, any Error> {
    var ours: Set<String> = []
    let skipped: Set<String> = [
      "ReferenceCitationPolicyTests.swift", "CommentReferencePolicyTests.swift",
    ]
    for file in try DocumentationStyleTests.sources() where !skipped.contains(file.name) {
      for line in file.codeLines {
        CommentReferencePolicyTests.identifiers(in: line.code, into: &ours)
      }
    }
    CommentReferencePolicyTests.identifiers(
      in: try SourceScanner.file("Package.swift").code, into: &ours)
    let foreign =
      try SourceScanner.files(under: ["Helper"], extensions: ["m", "h", "c"], minimum: 1)
      + SourceScanner.files(under: ["docs/headers"], extensions: ["h"], minimum: 400)
    for file in foreign { CommentReferencePolicyTests.identifiers(in: file.text, into: &ours) }

    var reference: Set<String> = []
    for file in try SourceScanner.files(
      under: ["electron/packages/server/src"], extensions: ["ts"], minimum: 100)
    {
      CommentReferencePolicyTests.identifiers(in: file.text, into: &reference)
    }
    return reference.subtracting(ours)
  }

  /// The spans on `line` that name one of the reference's internals.
  static func internalNames(in line: String, referenceOnly: Set<String>) -> [String] {
    CommentReferencePolicyTests.spans(in: line).filter { span in
      let root = String(span.prefix { $0.isLetter || $0.isNumber || $0 == "_" })
      guard !root.isEmpty, referenceOnly.contains(root) else { return false }
      if internalRoots.contains(root) { return true }
      // The bare suffix is a word, not a module: `Service.swift` is a file of ours.
      return internalSuffixes.contains { root.hasSuffix($0) && root.count > $0.count }
    }
  }

  /// Documents the rule does not read, each with the reason.
  static let exemptDocuments: [String: String] = [
    "COMMERCIAL.md":
      "a license statement, which names the directory the Apache-licensed code lives in; that "
      + "is a fact about licensing, not a pointer into the code"
  ]

  /// Every governed document, plus the Markdown at the repository root: the router and the
  /// contributor guide are read by every agent and are where a pointer is most likely to be
  /// copied from.
  static func documents() throws -> [(path: String, text: String)] {
    var seen: Set<String> = []
    var found: [(path: String, text: String)] = []
    let root = try SourceScanner.files(under: [""], extensions: ["md"], recursive: false)
      .map { ($0.path, $0.text) }
    for document in try CommentReferencePolicyTests.documents() + root
    where exemptDocuments[document.path] == nil && seen.insert(document.path).inserted {
      found.append(document)
    }
    return found
  }

  /// Every offending line, as `path:line: text`.
  static func offenses() throws -> [String] {
    let referenceOnly = try referenceOnlyNames()
    func offends(_ text: String) -> Bool {
      (mayPoint(text) && text.contains(pointer))
        || !internalNames(in: text, referenceOnly: referenceOnly).isEmpty
    }
    var found: [String] = []
    for file in try DocumentationStyleTests.sources() {
      for line in file.lines where line.isComment && offends(line.comment) {
        let text = line.text.trimmingCharacters(in: .whitespaces)
        found.append("\(file.path):\(line.number): \(text)")
      }
    }
    for document in try documents() {
      let lines = document.text.split(separator: "\n", omittingEmptySubsequences: false)
      for (offset, line) in lines.enumerated() where offends(String(line)) {
        found.append("\(document.path):\(offset + 1): \(line)")
      }
    }
    return found
  }

  @Test("No comment or document names a file in the reference's tree")
  func nothingPointsIntoTheReference() throws {
    let offenses = try Self.offenses()
    #expect(offenses.isEmpty, Self.noPointers.comment(offenses))
  }

  @Test("The scan reads the router and the writing guide, and the pattern is the one described")
  func corpusAndPattern() throws {
    let paths = Set(try Self.documents().map(\.path))
    #expect(paths.contains("AGENTS.md"))
    #expect(paths.contains("docs/WRITING.md"))
    #expect(paths.contains("CONTRIBUTING.md"))
    for path in Self.exemptDocuments.keys {
      #expect(try Repository.read(path).isEmpty == false, "an exempt document must still exist")
    }

    #expect("see `messageRouter.ts:144` for the shape".contains(Self.pointer))
    #expect("see `messageRouter.ts:141-142`".contains(Self.pointer))
    #expect("a component in `Navigation.tsx`".contains(Self.pointer))
    #expect("under electron/packages/server/src".contains(Self.pointer))
    #expect("the client's `full_sync_manager.dart` reads".contains(Self.pointer))
    #expect("ObjC: `editMessageInChat:` (BlueBubblesHelper.m:1142).".contains(Self.pointer))
    #expect("the queue (NetworkController.m:49)".contains(Self.pointer))
    #expect("under bluebubbles-app/lib/services".contains(Self.pointer))
    // A header dump committed here is a file in this tree, line and all.
    #expect(!"at `docs/headers/macos-14.6.1/IMTapback.h:21`".contains(Self.pointer))
    #expect(!"the lexer in `SourceScanner.swift`".contains(Self.pointer))
    // The bare extension is a word about TypeScript, not a file; a `.tsv` is not TypeScript;
    // a Tailscale hostname is a domain.
    #expect(!"a file with the `.ts` extension".contains(Self.pointer))
    #expect(!"the export is `rows.tsv`".contains(Self.pointer))
    #expect(!"reachable at `mac.tail1234.ts.net` once joined".contains(Self.pointer))
    #expect(!"https://mac.tail1234.ts.net:1234/api/v1".contains(Self.pointer))
    // The reference's own directories, and a glob over them.
    #expect("a port of `services/oauthService`".contains(Self.pointer))
    #expect("what `validators/*.ts` refuses".contains(Self.pointer))
    #expect(!"the services in `Composition/Services/`".contains(Self.pointer))
    #expect(!"`Sources/BBInterfaces/ChatInterface.swift`".contains(Self.pointer))
  }

  /// The prefilter may only ever let a line through that the pattern would refuse anyway, so
  /// every line the pattern refuses has to pass it. Each spelling the pattern covers is here.
  @Test("Every line the pointer pattern refuses passes the literal prefilter first")
  func prefilterIsSound() {
    let pointers = [
      "see `messageRouter.ts:144` for the shape", "a component in `Navigation.tsx`",
      "the client's `full_sync_manager.dart` reads", "(BlueBubblesHelper.m:1142)",
      "the queue (NetworkController.m:49)", "a file `IMCore+Swizzle.mm:12`",
      "BlueBubblesHelper.m", "NetworkController.m", "under electron/packages/server/src",
      "under bluebubbles-app/lib/services", "bluebubbles-helper/", "bluebubbles-composer/x",
      "Messages/MacOS-11+/", "a port of `services/oauthService`", "what `validators/*.ts` refuses",
      " routers/chat", " managers/x", " middleware/y",
    ]
    for line in pointers {
      #expect(line.contains(Self.pointer), "the pattern no longer refuses: \(line)")
      #expect(Self.mayPoint(line), "the prefilter would skip a pointer: \(line)")
    }
  }

  @Test("A name only the reference's code spells, shaped like one of its modules, is a pointer")
  func internalNamesArePointers() throws {
    let referenceOnly = try Self.referenceOnlyNames()
    // A scan that reads nothing finds nothing, so the vocabulary is asserted first.
    #expect(referenceOnly.count > 500, "the reference's TypeScript was not read")
    #expect(referenceOnly.contains("chatRouter"))
    #expect(!referenceOnly.contains("ChatInterface"), "a type of ours is not the reference's")

    func flagged(_ line: String) -> [String] {
      Self.internalNames(in: line, referenceOnly: referenceOnly)
    }
    #expect(flagged("transcribed from `chatRouter.find` in the reference") == ["chatRouter.find"])
    #expect(flagged("the reference's `FileSystem.getLogs` tails it") == ["FileSystem.getLogs"])
    #expect(flagged("`AttachmentValidator.downloadRules` refuses it") != [])
    // Ours, a wire key, a file name, and a JavaScript built-in are not.
    #expect(flagged("`ChatInterface.find(guid:)` answers it").isEmpty)
    #expect(flagged("the reference sends `isArchived` as a boolean").isEmpty)
    #expect(flagged("see `Service.swift:247`").isEmpty)
    #expect(flagged("the reference coerces it with `Number.parseInt(x, 10)`").isEmpty)
  }
}
