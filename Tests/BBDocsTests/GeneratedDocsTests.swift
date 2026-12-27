//  GeneratedDocsTests
//  The generated sections of the documentation are what their declarations render.
//
//  This is `swift run bb-docs check` inside `swift test`, so a declaration changed without
//  `bb-docs emit` fails the normal loop and the gate with no workflow step of its own. The
//  failure is two lines on purpose: the stale sections, and the command that fixes them.
//  The rest pins the markers: a section is spliced without touching a byte outside it, a
//  malformed or unknown marker is refused, and a section placed nowhere is an error.

import BBDocs
import BBTestCore
import Foundation
import Testing

@Suite("Generated documentation")
struct GeneratedDocsTests {

  @Test("Every generated section is what its declarations render")
  func sectionsAreCurrent() throws {
    let stale = try DocsGenerator.stale(root: Repository.url(""))
    #expect(stale.isEmpty, Comment(rawValue: DocsGenerator.failureMessage(stale)))
  }

  @Test("Rendering twice gives the same bytes")
  func renderingIsStable() throws {
    let first = try DocsGenerator.render(root: Repository.url("")).map(\.rendered)
    let second = try DocsGenerator.render(root: Repository.url("")).map(\.rendered)
    #expect(first == second)
  }

  @Test("A splice rewrites the section and nothing outside it")
  func spliceTouchesOnlyTheSection() throws {
    let text = """
      # Title

      Prose above, with trailing spaces.\u{20}\u{20}
      \(SectionMarkers.begin("demo"))
      stale
      \(SectionMarkers.end("demo"))
      Prose below.
      """
    let spliced = try SectionMarkers.splice(text, file: "demo.md") { _ in "| a |\n| --- |" }
    #expect(
      spliced == """
        # Title

        Prose above, with trailing spaces.\u{20}\u{20}
        \(SectionMarkers.begin("demo"))

        | a |
        | --- |

        \(SectionMarkers.end("demo"))
        Prose below.
        """)
    #expect(
      try SectionMarkers.splice(spliced, file: "demo.md") { _ in "| a |\n| --- |" } == spliced)
  }

  @Test("A marker inside a fenced code block is an example, and is left alone")
  func fencedMarkersAreExamples() throws {
    let text = "```\n\(SectionMarkers.begin("demo"))\n\(SectionMarkers.end("demo"))\n```"
    #expect(SectionMarkers.ids(in: text).isEmpty)
    #expect(try SectionMarkers.splice(text, file: "demo.md") { _ in "changed" } == text)
  }

  @Test("A section with no END marker is refused")
  func unterminatedIsRefused() {
    #expect(throws: DocsError.unterminated(file: "demo.md", id: "demo")) {
      try SectionMarkers.splice(SectionMarkers.begin("demo") + "\nbody\n", file: "demo.md") { _ in
        ""
      }
    }
  }

  @Test("A section the catalog has and no document places is an error")
  func unplacedSectionIsAnError() {
    let orphan = GeneratedSection("not-placed-anywhere") { _ in "" }
    #expect(throws: DocsError.notPlaced(id: "not-placed-anywhere")) {
      try DocsGenerator.render(root: Repository.url(""), sections: DocsCatalog.sections + [orphan])
    }
  }

  @Test("A table cell stays one cell")
  func tableCellsAreEscaped() {
    var table = MarkdownTable("Key", "Value")
    table.append("a|b", "two\nlines")
    #expect(table.rendered == "| Key | Value |\n|---|---|\n| a\\|b | two lines |")
  }
}
