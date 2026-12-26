//  LintConfiguration
//  `.swiftlint.yml`, read in the shape it is written in, for the two readers that are not
//  SwiftLint: `bb-docs`, which renders the banned-pattern table in `docs/TESTING.md`, and
//  `SwiftLintConfigPolicyTests`, which holds every exception to its reason.
//
//  One reader, because two would disagree about the same file: a rule one could read and the
//  other could not would be missing from the documentation and still held by the test, or the
//  reverse. A leaf with no dependencies, because the policy tests may not link `BBDocs`
//  (`docs-generator-ships-nowhere`) and nothing that ships should link a lint reader
//  (`lint-configuration-ships-nowhere`, both in `Tools/package-graph/check.py`).
//
//  Line by line, not a YAML parser: nothing here links one, and a shape this cannot read
//  shows up as a custom rule with no regex, which the policy test fails, never as a pass.

import Foundation

package struct LintConfiguration: Sendable {
  /// An `excluded` path on a custom rule, with the `# reason` written on its line.
  package struct Exclusion: Sendable {
    package let pattern: String
    package let reason: String
  }

  /// A rule the configuration enables. A built-in rule carries its id and, as its message,
  /// the comment above its configuration block; a custom rule carries its fields.
  package struct Rule: Sendable {
    package let id: String
    package var name: String?
    /// Nil unless the regex is a single-quoted scalar, the one shape this reads.
    package var regex: String?
    package var message = ""
    package var severity = ""
    package var included: [String] = []
    package var excluded: [Exclusion] = []
  }

  /// The top-level `included` paths, which a rule without its own reads.
  package private(set) var included: [String] = []
  /// `only_rules` without `custom_rules`, in the order written.
  package private(set) var builtInRules: [Rule] = []
  package private(set) var customRules: [Rule] = []
  /// Each top-level key's severity: `key: error`, or `severity: error` under the key.
  package private(set) var severity: [String: String] = [:]

  package var enabledRules: Set<String> { Set((builtInRules + customRules).map(\.id)) }

  package init(text: String) {
    var enabled: [String] = []
    var comments: [String: [String]] = [:]
    var pending: [String] = []
    var section = ""
    var key = ""
    for line in text.components(separatedBy: "\n") {
      let indent = line.prefix { $0 == " " }.count
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("#") {
        if indent == 0 {
          pending.append(trimmed.dropFirst().trimmingCharacters(in: .whitespaces))
        }
        continue
      }
      if trimmed.isEmpty {
        if indent == 0 { pending = [] }
        continue
      }
      if indent == 0 {
        section = String(trimmed.prefix { $0 != ":" })
        comments[section] = pending
        pending = []
        let value = Self.value(of: section, in: trimmed)
        if !value.isEmpty { severity[section] = value }
        continue
      }
      switch section {
      case "included":
        if let item = Self.item(trimmed) { included.append(item) }
      case "only_rules":
        if let item = Self.item(trimmed) { enabled.append(item) }
      case "custom_rules":
        readCustomRule(trimmed, indent: indent, key: &key)
      default:
        if indent == 2, trimmed.hasPrefix("severity:") {
          severity[section] = Self.value(of: "severity", in: trimmed)
        }
      }
    }
    builtInRules = enabled.filter { $0 != "custom_rules" }.map { id in
      var rule = Rule(id: id)
      rule.message = (comments[id] ?? []).joined(separator: " ")
      return rule
    }
  }

  /// One line under `custom_rules`: a rule's id at indent 2, a field at indent 4, and the
  /// list entries and message lines that follow a field.
  private mutating func readCustomRule(_ trimmed: String, indent: Int, key: inout String) {
    if indent == 2, trimmed.hasSuffix(":") {
      customRules.append(Rule(id: String(trimmed.dropLast())))
      key = ""
      return
    }
    guard !customRules.isEmpty else { return }
    let last = customRules.count - 1
    if indent == 4 {
      key = String(trimmed.prefix { $0 != ":" })
      let value = Self.value(of: key, in: trimmed)
      switch key {
      case "name": customRules[last].name = value
      case "regex": customRules[last].regex = Self.singleQuoted(value)
      case "severity": customRules[last].severity = value
      case "included" where !value.isEmpty:
        customRules[last].included.append(Self.unquote(value))
      default: break
      }
    } else if key == "included" || key == "excluded", let item = Self.item(trimmed) {
      let parts = item.components(separatedBy: "  # ")
      let pattern = Self.unquote(parts[0].trimmingCharacters(in: .whitespaces))
      if key == "included" {
        customRules[last].included.append(pattern)
      } else {
        let reason = parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""
        customRules[last].excluded.append(Exclusion(pattern: pattern, reason: reason))
      }
    } else if key == "message" {
      let joined = customRules[last].message
      customRules[last].message = joined.isEmpty ? trimmed : joined + " " + trimmed
    }
  }

  /// What follows `key:` on its line.
  private static func value(of key: String, in line: String) -> String {
    line.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
  }

  /// A list entry's text, or nil for a line that is not one.
  private static func item(_ line: String) -> String? {
    line.hasPrefix("- ") ? String(line.dropFirst(2)) : nil
  }

  /// A single-quoted YAML scalar's value, where `''` is one quote; nil for any other shape.
  private static func singleQuoted(_ value: String) -> String? {
    guard value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") else { return nil }
    return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
  }

  /// `value` without its single quotes, or as written when it has none.
  private static func unquote(_ value: String) -> String { singleQuoted(value) ?? value }
}
