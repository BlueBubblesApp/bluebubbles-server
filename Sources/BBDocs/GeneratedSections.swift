//  GeneratedSections
//  The reference tables in the documentation, rendered from the declarations they describe.
//
//  A table that lists what the code declares (every audit kind, every setting, every policy
//  suite) drifts the day someone adds a declaration and forgets the row, and a test that
//  only checks the row is PRESENT still makes every change hand-write one. So such a table
//  is not written by hand at all. It sits between two markers in the Markdown:
//
//      <!-- BEGIN GENERATED: audit-kinds (swift run bb-docs emit) -->
//      …
//      <!-- END GENERATED: audit-kinds -->
//
//  and `swift run bb-docs emit` rewrites what is between them from the section's renderer in
//  `DocsCatalog.sections`. Everything outside the markers is prose and is never touched.
//  `swift run bb-docs check`, and `GeneratedDocsTests` inside `swift test`, render the same
//  sections and fail on any difference, naming the file and the section. A failure is fixed
//  by running `emit`, never by editing the section: the next `emit` would undo the edit.
//
//  The output is byte-stable: every renderer reads declarations in declaration order or
//  sorts, and nothing renders a date, a path on this machine or a count of a run.
//
//  A marker may sit in any Markdown file under `docs/` or `.claude/docs/`, or at the root,
//  but never in a `CLAUDE.md`, which every session loads whole. A section is placed exactly
//  once; one the catalog has and no document places, or one a document names and the
//  catalog does not have, is an error rather than a quiet skip.

import Foundation

/// One table or list the generator owns: an identifier, and how to render it.
package struct GeneratedSection: Sendable {
  /// The name between the markers: lowercase words joined by hyphens.
  package let id: String
  /// The Markdown between the markers, without the blank lines around it.
  package let render: @Sendable (DocsSource) throws -> String

  package init(_ id: String, render: @escaping @Sendable (DocsSource) throws -> String) {
    self.id = id
    self.render = render
  }
}

/// Read access to the checkout, for the sections drawn from files rather than from types.
package struct DocsSource: Sendable {
  package let root: URL

  package init(root: URL) {
    self.root = root
  }

  /// The text of a file, by its path relative to the root.
  package func read(_ relative: String) throws -> String {
    do {
      return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    } catch {
      throw DocsError.unreadable(relative)
    }
  }

  /// Every file under `directory` whose name ends with `suffix`, as paths relative to the
  /// root, sorted. Hidden directories and `.build` are not entered.
  package func files(under directory: String, suffix: String) throws -> [String] {
    let base = root.appendingPathComponent(directory)
    guard
      let walker = FileManager.default.enumerator(
        at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else { throw DocsError.unreadable(directory) }
    var found: [String] = []
    for case let url as URL in walker {
      let name = url.lastPathComponent
      if name == "node_modules" || name == "worktrees" {
        walker.skipDescendants()
        continue
      }
      guard name.hasSuffix(suffix) else { continue }
      found.append(String(url.standardizedFileURL.path.dropFirst(rootPathLength)))
    }
    return found.sorted()
  }

  private var rootPathLength: Int { root.standardizedFileURL.path.count + 1 }
}

/// What the generator refuses to do, said so that the fix is obvious.
package enum DocsError: Error, Equatable, CustomStringConvertible {
  case unreadable(String)
  case unknownSection(file: String, id: String)
  case unterminated(file: String, id: String)
  case placedTwice(id: String, files: [String])
  case notPlaced(id: String)
  case inRouter(file: String)
  /// A renderer could not read what it renders from; the text says what and where.
  case source(String)

  package var description: String {
    switch self {
    case .unreadable(let path): "Cannot read \(path)."
    case .unknownSection(let file, let id):
      "\(file) has a generated section `\(id)` that DocsCatalog.sections does not declare."
    case .unterminated(let file, let id):
      "\(file): the generated section `\(id)` has no matching END marker."
    case .placedTwice(let id, let files):
      "The generated section `\(id)` is placed more than once: \(files.joined(separator: ", "))."
    case .notPlaced(let id):
      "The generated section `\(id)` is placed in no document; add its markers where it belongs."
    case .inRouter(let file):
      "\(file) is loaded into every session and may not carry a generated section."
    case .source(let message): message
    }
  }
}

/// The markers, and putting rendered text between them.
package enum SectionMarkers {

  package static let command = "swift run bb-docs emit"

  package static func begin(_ id: String) -> String {
    "<!-- BEGIN GENERATED: \(id) (\(command)) -->"
  }

  package static func end(_ id: String) -> String {
    "<!-- END GENERATED: \(id) -->"
  }

  private static let beginPrefix = "<!-- BEGIN GENERATED: "

  /// The identifiers of the sections `text` places, in order.
  /// A marker inside a fenced code block is an example of one, and is neither read nor
  /// rewritten.
  package static func ids(in text: String) -> [String] {
    var inFence = false
    return text.split(separator: "\n", omittingEmptySubsequences: false).compactMap { line in
      if isFence(line) { inFence.toggle() }
      guard !inFence, line.hasPrefix(beginPrefix) else { return nil }
      let rest = line.dropFirst(beginPrefix.count)
      return rest.split(separator: " ").first.map(String.init)
    }
  }

  private static func isFence(_ line: Substring) -> Bool {
    line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
  }

  /// `text` with every section it places replaced by `render(id)`, framed by one blank line
  /// on each side. Lines outside the markers come back exactly as they went in.
  package static func splice(
    _ text: String, file: String, render: (String) throws -> String
  ) throws -> String {
    let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    var output: [String] = []
    var index = 0
    var inFence = false
    while index < lines.count {
      let line = lines[index]
      if isFence(Substring(line)) { inFence.toggle() }
      guard !inFence, line.hasPrefix(beginPrefix),
        let id = line.dropFirst(beginPrefix.count).split(separator: " ").first.map(String.init)
      else {
        output.append(line)
        index += 1
        continue
      }
      guard let close = lines[(index + 1)...].firstIndex(of: end(id)) else {
        throw DocsError.unterminated(file: file, id: id)
      }
      let body = try render(id).trimmingCharacters(in: .newlines)
      output.append(begin(id))
      output.append("")
      output.append(
        contentsOf: body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init))
      output.append("")
      output.append(end(id))
      index = close + 1
    }
    return output.joined(separator: "\n")
  }
}

/// A section whose committed text differs from what its declarations render.
package struct StaleSection: Sendable, Equatable, CustomStringConvertible {
  package let file: String
  package let id: String

  package var description: String { "\(file) (\(id))" }
}

/// Emit and check, over every document that places a section.
package enum DocsGenerator {

  /// The directories whose Markdown may place a section, and the root itself.
  static let documentRoots = ["docs", ".claude/docs"]

  /// Every Markdown file that may carry markers, as paths relative to the root.
  static func documents(in source: DocsSource) throws -> [String] {
    var paths: [String] = []
    for directory in documentRoots {
      paths += try source.files(under: directory, suffix: ".md")
    }
    let top = try FileManager.default.contentsOfDirectory(atPath: source.root.path)
      .filter { $0.hasSuffix(".md") }
    return (paths + top).sorted()
  }

  /// Each document that places a section, with its committed text and its rendered text.
  ///
  /// Every section is rendered once, however many documents are read. Throws when a marker
  /// is malformed, a section is unknown, misplaced or placed twice, or a renderer fails.
  package static func render(
    root: URL, sections: [GeneratedSection] = DocsCatalog.sections
  ) throws -> [(file: String, committed: String, rendered: String)] {
    let source = DocsSource(root: root)
    let byID = Dictionary(sections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var placements: [String: [String]] = [:]
    var placed: [(String, String)] = []
    for path in try documents(in: source) {
      let text = try source.read(path)
      let ids = SectionMarkers.ids(in: text)
      guard !ids.isEmpty else { continue }
      if path.hasSuffix("CLAUDE.md") { throw DocsError.inRouter(file: path) }
      for id in ids {
        guard byID[id] != nil else { throw DocsError.unknownSection(file: path, id: id) }
        placements[id, default: []].append(path)
      }
      placed.append((path, text))
    }
    for section in sections {
      let files = placements[section.id] ?? []
      if files.isEmpty { throw DocsError.notPlaced(id: section.id) }
      if files.count > 1 { throw DocsError.placedTwice(id: section.id, files: files) }
    }
    var cache: [String: String] = [:]
    return try placed.map { path, text in
      let rendered = try SectionMarkers.splice(text, file: path) { id in
        if let done = cache[id] { return done }
        // Checked above: every placed id is declared.
        guard let section = byID[id] else { throw DocsError.unknownSection(file: path, id: id) }
        let body = try section.render(source)
        cache[id] = body
        return body
      }
      return (path, text, rendered)
    }
  }

  /// The sections whose committed text is not what their declarations render.
  package static func stale(
    root: URL, sections: [GeneratedSection] = DocsCatalog.sections
  ) throws -> [StaleSection] {
    var stale: [StaleSection] = []
    for document in try render(root: root, sections: sections)
    where document.committed != document.rendered {
      // Which sections differ: compare each one's committed body with its rendered body.
      let committed = bodies(document.committed)
      let rendered = bodies(document.rendered)
      for id in SectionMarkers.ids(in: document.committed) where committed[id] != rendered[id] {
        stale.append(StaleSection(file: document.file, id: id))
      }
    }
    return stale
  }

  /// Writes every document whose rendered text differs, and answers what it rewrote.
  package static func emit(
    root: URL, sections: [GeneratedSection] = DocsCatalog.sections
  ) throws -> [StaleSection] {
    let stale = try stale(root: root, sections: sections)
    for document in try render(root: root, sections: sections)
    where document.committed != document.rendered {
      try document.rendered.write(
        to: root.appendingPathComponent(document.file), atomically: true, encoding: .utf8)
    }
    return stale
  }

  /// The one or two lines a failed check prints: which sections, and the command.
  package static func failureMessage(_ stale: [StaleSection]) -> String {
    "Generated documentation is out of date: \(stale.map(\.description).joined(separator: ", ")).\n"
      + "Run `\(SectionMarkers.command)` and commit the result; do not edit a generated section."
  }

  /// Each section's text between its markers, by identifier.
  private static func bodies(_ text: String) -> [String: String] {
    var found: [String: String] = [:]
    for id in SectionMarkers.ids(in: text) {
      guard let start = text.range(of: SectionMarkers.begin(id)),
        let end = text.range(of: SectionMarkers.end(id), range: start.upperBound..<text.endIndex)
      else { continue }
      found[id] = String(text[start.upperBound..<end.lowerBound])
    }
    return found
  }
}
