//  DocumentationDriftTests
//  What AGENTS.md and the agent-facing documents state about this repository is still true.
//
//  AGENTS.md is the file every agent and every new contributor reads first, so what it and
//  the documents it links name has to exist. This suite holds facts, never counts: a count of
//  what the tree holds goes stale with the next unrelated change, so the documents state none
//  (`docs/WRITING.md` rule 4) and nothing here pins one. Where a document carries a list by
//  hand (the skills, the modules), this suite holds the list to the tree in both directions; a
//  list generated from the tree (the scanners) is `GeneratedDocsTests`' to hold, and this holds
//  only the router's link to it.
//
//  The other checks are the same shape: each document is within its tier's length, every
//  relative link lands, and the decisions and rejected-approaches indexes keep their form.
//  Each is a rule a compiler cannot see, so a test reads the tree and fails the build.

import BBTestCore
import Foundation
import Testing

@Suite("AGENTS.md does not drift from the repository")
struct DocumentationDriftTests {

  private static func guide() throws -> String {
    try Repository.read("AGENTS.md")
  }

  /// The scanners are listed once, as a table in `docs/TESTING.md` that `bb-docs` generates
  /// from the suites (`GeneratedDocsTests` holds it to them), and `AGENTS.md` states the rule
  /// and links the table. What generation cannot hold is the link: that the router still points
  /// at the heading the table sits under, and that the table is still under it.
  @Test("AGENTS.md links the scanner table, and the table is under the heading it links")
  func routerLinksTheScannerTable() throws {
    let testing = try Repository.read("docs/TESTING.md")
    let heading = try #require(
      testing.range(of: "\n## Source-scanning policy tests read through one scanner\n"),
      "docs/TESTING.md no longer has the heading the router links")
    let section = testing[heading.upperBound...]
    let next = section.range(of: "\n## ")?.lowerBound ?? section.endIndex
    #expect(
      section[..<next].contains("<!-- BEGIN GENERATED: policy-scanners "),
      "the generated scanner table is no longer under its heading in docs/TESTING.md")

    let guide = try Self.guide()
    #expect(
      guide.contains("docs/TESTING.md#source-scanning-policy-tests-read-through-one-scanner"),
      "AGENTS.md no longer links the scanner table")
  }

  /// `docs/WRITING.md` gives each kind of document a length, because a router that has grown
  /// is skimmed and a skimmed rule is a missed one. The ceilings are a guard against growth,
  /// set with room above the longest page so that reaching one means trimming: a page is cut
  /// back to its decisions and the failures they prevent, and split only when it holds two
  /// subjects. Every page under `docs/agents` is held, the decisions files under
  /// `docs/agents/decisions/` included, and none is exempted.
  @Test("Each agent-facing document is within the length its tier allows")
  func documentLengths() throws {
    func lines(_ path: String) throws -> Int {
      try Repository.read(path).split(separator: "\n", omittingEmptySubsequences: false).count
    }
    var offenders: [String] = []
    func hold(_ path: String, to ceiling: Int) throws {
      let count = try lines(path)
      if count > ceiling { offenders.append("\(path): \(count) lines, ceiling \(ceiling)") }
    }
    try hold("AGENTS.md", to: 300)
    for guide in try SourceScanner.files(under: ["Sources", "Helper"], extensions: ["md"])
    where guide.name == "AGENTS.md" {
      try hold(guide.path, to: 600)
    }
    for skill in try SourceScanner.files(under: [".agents/skills"], extensions: ["md"])
    where skill.name == "SKILL.md" {
      try hold(skill.path, to: 300)
    }
    let pages = try SourceScanner.files(under: ["docs/agents"], extensions: ["md"], minimum: 15)
    #expect(
      pages.contains { $0.path.hasPrefix("docs/agents/decisions/") },
      "the decisions files were not read")
    for page in pages {
      try hold(page.path, to: 1200)
    }
    #expect(
      offenders.isEmpty,
      Comment(
        rawValue: "a document is over the length docs/WRITING.md gives its tier; trim it (what "
          + "the code or a nearer document already says, history, an explanation given twice) "
          + "and split it only if it has two subjects:\n" + offenders.joined(separator: "\n")))
  }

  /// The decisions are one file per subsystem behind an index, and a decision that later work
  /// replaced is marked rather than rewritten. Both halves are claims a reader acts on without
  /// checking: a file the index does not list is a file nobody finds, and a marker with no
  /// date or no link cannot say what replaced the decision or when. So every file under
  /// `docs/agents/decisions/` has a row in the index, and every superseded marker has the
  /// shape the index prescribes and a row in its table. That the links land is
  /// `markdownLinksResolve`'s job.
  @Test("Every decisions file is indexed, and every superseded marker is dated, linked and listed")
  func decisionsAreIndexed() throws {
    let index = try Repository.read("docs/agents/decisions.md")
    let files = try SourceScanner.files(
      under: ["docs/agents/decisions"], extensions: ["md"], minimum: 5)
    var offenders: [String] = []
    for file in files where !index.contains("](decisions/\(file.name))") {
      offenders.append("\(file.path): no row in the index")
    }

    let shape = try SourceScanner.regex(
      #"^\*\*Superseded( in part)? \((\d{4}-\d{2}-\d{2})\) by \[[^\]]+\]\([^)\s]+\)\.\*\*"#)
    let heading = try #require(
      index.range(of: "## Superseded decisions"),
      "the decisions index has no \"## Superseded decisions\" table")
    let table = index[heading.upperBound...].split(separator: "\n").filter { $0.hasPrefix("| ") }
    var markers = 0
    for file in files {
      for line in file.text.split(separator: "\n") where line.contains("**Superseded") {
        markers += 1
        guard let match = try shape.firstMatch(in: String(line)) else {
          offenders.append(
            "\(file.path): a superseded marker not in the shape "
              + "`**Superseded (YYYY-MM-DD) by [heading](file.md#anchor).**`: \(line.prefix(70))")
          continue
        }
        let date = String(match[2].substring ?? "")
        let listed = table.contains {
          $0.contains("](decisions/\(file.name)#") && $0.hasSuffix("| \(date) |")
        }
        if !listed {
          offenders.append(
            "\(file.path): a decision superseded on \(date) has no row in the index's table")
        }
      }
    }
    #expect(markers >= 1, "no superseded marker was found; the scan is not reading")
    #expect(
      offenders.isEmpty,
      Comment(
        rawValue: "the decisions index and its files disagree; see the index's own "
          + "\"Mark a superseded decision\":\n" + offenders.joined(separator: "\n")))
  }

  /// A router that stays short does so by linking, so a link that lands nowhere is a rule a
  /// reader never reaches. Every relative link in the agent-facing documents has to name a
  /// file that exists, and an anchor has to name a heading in it, slugged the way GitHub and
  /// most editors slug one: lower case, backticks and punctuation dropped, spaces to hyphens.
  @Test("Every relative link in the agent-facing documents resolves, anchor included")
  func markdownLinksResolve() throws {
    func slug(_ heading: String) -> String {
      var text = heading.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces).lowercased()
      text = text.replacingOccurrences(of: "`", with: "")
      text = String(
        text.filter { $0.isLetter || $0.isNumber || $0 == " " || $0 == "-" || $0 == "_" })
      return text.replacingOccurrences(of: " ", with: "-")
    }
    func headings(of file: SourceFile) -> Set<String> {
      var found: Set<String> = []
      var inFence = false
      for line in file.text.split(separator: "\n") {
        if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
          inFence.toggle()
          continue
        }
        if !inFence, line.hasPrefix("#") { found.insert(slug(String(line))) }
      }
      return found
    }
    let documents =
      try DocumentationStyleTests.documents().map { try SourceScanner.file($0.path) }
      + [try SourceScanner.file("docs/WRITING.md")]
    let link = try SourceScanner.regex(#"\]\(([^)\s#]*)(#[^)\s]+)?\)"#)
    var checked = 0
    var broken: [String] = []
    for document in documents {
      let directory = document.url.deletingLastPathComponent()
      for match in document.text.matches(of: link) {
        let target = String(match[1].substring ?? "")
        let anchor = match[2].substring.map { String($0.dropFirst()) }
        if target.hasPrefix("http") || target.hasPrefix("mailto:") { continue }
        checked += 1
        var file = document
        if !target.isEmpty {
          let url = directory.appendingPathComponent(target).standardizedFileURL
          guard FileManager.default.fileExists(atPath: url.path) else {
            broken.append("\(document.path): `\(target)` is not a file")
            continue
          }
          // Only a markdown file has headings an anchor can name.
          guard anchor != nil, url.pathExtension == "md" else { continue }
          let root = Repository.root.standardizedFileURL.path
          file = try SourceScanner.file(String(url.path.dropFirst(root.count + 1)))
        }
        if let anchor, !headings(of: file).contains(anchor) {
          broken.append("\(document.path): `\(target)#\(anchor)` names no heading")
        }
      }
    }
    #expect(
      checked >= 100, Comment(rawValue: "only \(checked) links were found; the scan is not reading")
    )
    #expect(
      broken.isEmpty,
      Comment(
        rawValue: "a link in an agent-facing document lands nowhere; fix the path or the anchor:\n"
          + broken.joined(separator: "\n")))
  }

  /// The rejected-approaches index is read before a redesign, so a row that has lost its
  /// reason, its link or its date is a row that cannot answer "was this tried?". Each row has
  /// the five cells the page's own "Add a row" section names, links to where the argument
  /// lives, and carries the date it was rejected.
  @Test("Every row of the rejected-approaches index has its reason, its link and its date")
  func rejectedApproachesAreIndexed() throws {
    let page = try Repository.read("docs/agents/rejected.md")
    guard let start = page.range(of: "## The index") else {
      Issue.record("rejected.md has no \"## The index\" section")
      return
    }
    let date = try SourceScanner.regex(#"^\d{4}-\d{2}-\d{2}$"#)
    let link = try SourceScanner.regex(#"\[[^\]]+\]\([^)]+\)"#)
    var rows = 0
    var offenders: [String] = []
    for line in page[start.upperBound...].split(separator: "\n") where line.hasPrefix("| ") {
      if line.hasPrefix("| Approach |") { continue }
      rows += 1
      let cells = line.split(separator: "|", omittingEmptySubsequences: false).dropFirst()
        .dropLast().map { $0.trimmingCharacters(in: .whitespaces) }
      let name = cells.first.map { String($0.prefix(60)) } ?? String(line.prefix(60))
      guard cells.count == 5 else {
        offenders.append("\(name): \(cells.count) cells, not 5")
        continue
      }
      if cells[0].isEmpty || cells[1].isEmpty || cells[2].isEmpty {
        offenders.append("\(name): an empty approach, reason or reopen cell (write — for none)")
      }
      if !cells[3].contains(link) { offenders.append("\(name): no link to where it is argued") }
      if (try? date.wholeMatch(in: cells[4])) == nil {
        offenders.append("\(name): `\(cells[4])` is not a YYYY-MM-DD date")
      }
    }
    #expect(rows >= 15, "only \(rows) rows were found; the index was not parsed")
    #expect(
      offenders.isEmpty,
      Comment(
        rawValue: "a row of docs/agents/rejected.md is missing what the page says it carries:\n"
          + offenders.joined(separator: "\n")))
  }

  /// The skills table is the same kind of claim as the policy-test paragraph, and it fails the
  /// same way: a skill nobody lists is a skill nobody invokes. Both directions matter, so both
  /// are checked.
  @Test("The skills AGENTS.md lists are the skills on disk")
  func listedSkillsExist() throws {
    let guide = try Self.guide()
    let sentence = try #require(
      guide.range(of: "skills cover the multi-step jobs that are easy to get wrong"),
      "AGENTS.md no longer carries the skills table")
    let after = guide[sentence.lowerBound...]
    let end = after.range(of: "\n---\n")?.lowerBound ?? after.endIndex
    let table = String(after[..<end])

    let listed = Set(
      try table.matches(of: SourceScanner.regex(#"\| `([a-z0-9-]+)` \|"#))
        .compactMap { $0[1].substring.map(String.init) })

    // A skill is a directory directly under `.agents/skills` holding a `SKILL.md`.
    let skills = try SourceScanner.files(under: [".agents/skills"], extensions: ["md"])
      .filter { file in
        let components = file.path.split(separator: "/")
        return components.count == 4 && file.name == "SKILL.md"
      }
    let onDisk = Set(skills.map { String($0.path.split(separator: "/")[2]) })

    #expect(!onDisk.isEmpty, "no skills were found under .agents/skills")
    let missing = listed.subtracting(onDisk).sorted().joined(separator: ", ")
    let unlisted = onDisk.subtracting(listed).sorted().joined(separator: ", ")
    #expect(missing.isEmpty, "AGENTS.md lists skills that do not exist: \(missing)")
    #expect(unlisted.isEmpty, "skills on disk that AGENTS.md does not list: \(unlisted)")

    // A skill whose front matter disagrees with its directory is one that may not resolve.
    for skill in onDisk.sorted() {
      let text = try Repository.read(".agents/skills/\(skill)/SKILL.md")
      #expect(
        text.contains("\nname: \(skill)\n"),
        Comment(rawValue: "\(skill)/SKILL.md does not declare `name: \(skill)`"))
    }
  }

  /// `AGENTS.md` and `.agents/skills` are the one copy of the instructions, and a tool that
  /// looks elsewhere reaches them through a pointer. A guide or a skill added without its
  /// pointer is invisible to that tool and to nobody else, so nothing would report it; and a
  /// pointer that carries text of its own is a second copy.
  @Test("Every AGENTS.md and every skill has the pointer Claude Code reads it through")
  func toolPointersMatchTheInstructions() throws {
    let nested = try SourceScanner.files(under: ["Sources", "Helper"], extensions: ["md"])
    let guides = nested.filter { $0.name == "AGENTS.md" }.map(\.path) + ["AGENTS.md"]
    let pointers = nested.filter { $0.name == "CLAUDE.md" }.map(\.path) + ["CLAUDE.md"]
    #expect(guides.count > 1, "no nested AGENTS.md was found")
    #expect(
      Set(pointers) == Set(guides.map { $0.dropLast("AGENTS.md".count) + "CLAUDE.md" }),
      "an AGENTS.md and a CLAUDE.md beside it come in pairs")
    for pointer in pointers {
      let text = try Repository.read(pointer)
      #expect(
        text == "@AGENTS.md\n",
        Comment(rawValue: "\(pointer) holds more than its import; the text goes in AGENTS.md"))
    }

    let skills = try SourceScanner.files(under: [".agents/skills"], extensions: ["md"])
      .filter { $0.name == "SKILL.md" }
      .compactMap { $0.path.split(separator: "/").dropLast().last.map(String.init) }
    #expect(!skills.isEmpty, "no skills were found under .agents/skills")
    for skill in skills {
      let target = try? FileManager.default.destinationOfSymbolicLink(
        atPath: Repository.url(".claude/skills/\(skill)").path)
      #expect(
        target == "../../.agents/skills/\(skill)",
        Comment(rawValue: ".claude/skills/\(skill) is not a link to the skill it is named for"))
    }
  }

  /// The module table in the architecture document is the one place a reader learns what a
  /// target is for, so a target with no row is one somebody choosing where a change belongs
  /// cannot find, and a target added later is the one most likely to be missed. Every
  /// directory under `Sources/` is a target (SwiftPM's
  /// default layout, which this manifest keeps), so every one needs a row; and a row has to
  /// name a target that exists, under `Sources/` or `Helper/`, so a rename cannot leave the
  /// old name behind.
  @Test("Every target under Sources/ has a row in the architecture module table")
  func moduleTableIsComplete() throws {
    let architecture = try Repository.read("docs/agents/architecture.md")
    let heading = try #require(
      architecture.range(of: "### Modules\n"),
      "docs/agents/architecture.md no longer has a Modules section")
    let after = architecture[heading.upperBound...]
    let header = try #require(
      after.range(of: "| Module | Responsibility |"), "the module table has no header row")
    let body = after[header.lowerBound...]
    let end = body.range(of: "\n\n")?.lowerBound ?? body.endIndex
    let rows = try String(body[..<end]).matches(
      of: SourceScanner.regex(#"(?m)^\| `([A-Za-z]+)` \|"#)
    )
    .compactMap { $0[1].substring.map(String.init) }
    let listed = Set(rows)
    #expect(listed.count == rows.count, "a module has two rows")

    // A target is the directory directly under its root that holds its sources, so the second
    // path component of every source file names them all. C and Objective-C count: the
    // typedstream shim and the helper's bootstrap have no Swift in them.
    func targets(under root: String, minimum: Int) throws -> Set<String> {
      Set(
        try SourceScanner.files(
          under: [root], extensions: ["swift", "m", "h", "c"], minimum: minimum
        ).compactMap { file in
          let components = file.path.split(separator: "/")
          return components.count > 2 ? String(components[1]) : nil
        })
    }
    let sources = try targets(under: "Sources", minimum: 500)
    let helper = try targets(under: "Helper", minimum: 10)
    #expect(sources.count >= 40, "only \(sources.count) directories under Sources/ were read")

    let missing = sources.subtracting(listed).sorted()
    #expect(
      missing.isEmpty,
      Comment(
        rawValue: "targets with no row in the module table of docs/agents/architecture.md: "
          + missing.joined(separator: ", ")))
    let unknown = listed.subtracting(sources).subtracting(helper).sorted()
    #expect(
      unknown.isEmpty,
      Comment(
        rawValue: "the module table of docs/agents/architecture.md names targets that do not "
          + "exist: " + unknown.joined(separator: ", ")))
  }

}
