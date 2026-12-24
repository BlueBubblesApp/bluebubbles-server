//  MCPSections
//  `docs/MCP.md`'s tools table, from `MCPToolRegistry.standard`.
//
//  A tool the page does not list is one a person granted without knowing, and a grant written
//  wrong is a token given more than was meant. So each row is read off the registered tool:
//  its name, its grant's scope string, its input from the `inputSchema` a client is sent, and
//  what it returns from its `reference`. A tool with no `reference` is refused rather than
//  listed with an empty cell.

import BBCore
import BBMCP
import Foundation

enum MCPSections {

  static let sections = [
    GeneratedSection("mcp-tools") { _ in try tools() }
  ]

  static func tools() throws -> String {
    var table = MarkdownTable("Tool", "Grant", "Input", "Returns, and its limits")
    for tool in MCPToolRegistry.standard.tools {
      guard !tool.reference.isEmpty else {
        throw DocsError.source(
          "The MCP tool `\(tool.name)` has no `reference`; say what it returns, and its limits.")
      }
      table.append(
        code(tool.name), code(tool.grant.scopeName), input(tool.inputSchema), tool.reference)
    }
    return table.rendered
  }

  /// Each argument the schema declares: required ones in the schema's order, then the rest
  /// by name, each with its bounds, its default and its choices.
  static func input(_ schema: JSONValue) -> String {
    guard case .object(let properties)? = schema["properties"], !properties.isEmpty else {
      return "none"
    }
    var required: [String] = []
    if case .array(let names)? = schema["required"] {
      required = names.compactMap { if case .string(let name) = $0 { name } else { nil } }
    }
    let optional = properties.keys.filter { !required.contains($0) }.sorted()
    return (required + optional).compactMap { name -> String? in
      guard let property = properties[name] else { return nil }
      var notes: [String] = []
      if let minimum = property["minLength"]?.intValue,
        let maximum = property["maxLength"]?.intValue
      {
        notes.append("\(grouped(minimum)) to \(grouped(maximum)) characters")
      }
      if let minimum = property["minimum"]?.intValue, let maximum = property["maximum"]?.intValue {
        notes.append("\(grouped(minimum)) to \(grouped(maximum))")
      }
      if let fallback = property["default"]?.intValue {
        notes.append("default \(grouped(fallback))")
      }
      if let fallback = property["default"]?.boolValue {
        notes.append("default \(fallback)")
      }
      if case .array(let choices)? = property["enum"] {
        let words = choices.compactMap {
          if case .string(let word) = $0 { code(word) } else { nil }
        }
        notes.append(list(words, joiner: "or"))
      }
      if !required.contains(name), property["default"] == nil { notes.append("optional") }
      return notes.isEmpty ? code(name) : "\(code(name)) (\(notes.joined(separator: ", ")))"
    }.joined(separator: ", ")
  }

  /// `1,000`, as the page writes a number a person reads.
  static func grouped(_ number: Int) -> String {
    let digits = String(abs(number))
    var out = ""
    for (index, digit) in digits.enumerated() {
      if index > 0, (digits.count - index) % 3 == 0 { out.append(",") }
      out.append(digit)
    }
    return number < 0 ? "-" + out : out
  }
}

/// `a`, `a or b`, `a, b or c`.
func list(_ items: [String], joiner: String) -> String {
  guard items.count > 1 else { return items.first ?? "" }
  return items.dropLast().joined(separator: ", ") + " \(joiner) " + (items.last ?? "")
}
