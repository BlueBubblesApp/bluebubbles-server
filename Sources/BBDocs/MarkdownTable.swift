//  MarkdownTable
//  A table as the generated sections write one.
//
//  A cell is one line: a newline inside one would end the row, and a `|` would start a new
//  cell, so both are rewritten here rather than at each renderer.

import Foundation

package struct MarkdownTable: Sendable {
  package let header: [String]
  package private(set) var rows: [[String]] = []

  package init(_ header: String...) {
    self.header = header
  }

  package mutating func append(_ cells: String...) {
    rows.append(cells)
  }

  package mutating func append(cells: [String]) {
    rows.append(cells)
  }

  package var rendered: String {
    var lines = [Self.row(header), "|" + String(repeating: "---|", count: header.count)]
    lines += rows.map(Self.row)
    return lines.joined(separator: "\n")
  }

  private static func row(_ cells: [String]) -> String {
    "| " + cells.map(cell).joined(separator: " | ") + " |"
  }

  /// One cell's text: on one line, with a pipe that is text escaped.
  package static func cell(_ text: String) -> String {
    text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "|", with: "\\|")
  }
}

/// A name in code font.
package func code(_ text: String) -> String { "`\(text)`" }
