//  TestingSections
//  `docs/TESTING.md`'s three tables of rules: the source-scanning suites, the counted
//  patterns and the banned patterns, read from the suites and the lint configuration.
//
//  Each is a list somebody had to remember to extend: a scanner added without its row was a
//  rule nobody could find, and the drift test that caught the omission still made every new
//  suite hand-write one. These read what the suites declare instead.
//
//  - The scanners: every test file outside `Tests/BBTestCore` whose code names
//    `SourceScanner.`, and each `PolicyRule` it declares, in order: the rule, the fix and
//    where the rule is written. A suite that frames no failure (a wiring check that reads one
//    file) gets one row from its header's opening sentence.
//  - The counted patterns: each `PatternRow` in `CodePatternPolicyTests`, with what it reads,
//    its ceiling, its rule and its allowlist.
//  - The banned patterns: each rule `.swiftlint.yml` enables, with the paths it reads, its
//    message split into the rule, the fix and the home, and the paths it exempts.

import Foundation

enum TestingSections {

  static let sections = [
    GeneratedSection("policy-scanners") { try scanners($0) },
    GeneratedSection("counted-patterns") { try countedPatterns($0) },
    GeneratedSection("banned-patterns") { try bannedPatterns($0) },
  ]

  static let countedPatternSuite = "Tests/SourcePolicyTests/CodePatternPolicyTests.swift"

  // MARK: The scanners

  static func scanners(_ source: DocsSource) throws -> String {
    var table = MarkdownTable("Suite", "Rule", "Fix", "Written in")
    // By suite name, which is how a reader looks one up.
    let paths = try source.files(under: "Tests", suffix: "Tests.swift")
      .filter { !$0.hasPrefix("Tests/BBTestCore/") }
      .sorted {
        ($0.split(separator: "/").last ?? "", $0) < ($1.split(separator: "/").last ?? "", $1)
      }
    for path in paths {
      let text = try source.read(path)
      guard text.contains("SourceScanner.") else { continue }
      let file = try SwiftSource(path: path, text: text)
      guard file.spellsMember(of: "SourceScanner") else { continue }
      let suite = code(String(path.split(separator: "/").last?.dropLast(".swift".count) ?? ""))
      let rules = try file.calls(of: "PolicyRule").map { try policyRule(in: file, at: $0) }
      if rules.isEmpty {
        table.append(suite, summary(of: file), "", "")
      }
      for rule in rules {
        table.append(suite, rule.rule, rule.fix, rule.home)
      }
    }
    return table.rendered
  }

  struct Rule {
    let rule: String
    let fix: String
    let home: String
  }

  static func policyRule(in file: SwiftSource, at index: Int) throws -> Rule {
    var values: [String: String] = [:]
    for argument in try file.arguments(ofCallAt: index) {
      guard let label = argument.label else { continue }
      values[label] = try file.string(argument.range)
    }
    guard let rule = values["rule"], let fix = values["fix"], let home = values["home"] else {
      throw file.failure(at: index, "a `PolicyRule` without `rule:`, `fix:` and `home:`")
    }
    return Rule(rule: rule, fix: fix, home: home)
  }

  /// The header's first paragraph after the file's name: what the suite holds.
  static func summary(of file: SwiftSource) -> String {
    file.header.dropFirst().prefix { !$0.isEmpty }.joined(separator: " ")
  }

  // MARK: The counted patterns

  static func countedPatterns(_ source: DocsSource) throws -> String {
    let file = try SwiftSource(
      path: countedPatternSuite, text: try source.read(countedPatternSuite))
    guard let scopeStart = file.declaration(of: "scope") else {
      throw DocsError.source("\(countedPatternSuite): `PatternRow.scope` has no default.")
    }
    let defaultScope = try strings(in: file, arrayAt: scopeStart)
    var table = MarkdownTable("Row", "Reads", "Ceiling", "Rule", "Fix", "Allowed")
    for call in file.calls(of: "PatternRow") {
      var name = ""
      var scope = defaultScope
      var ceiling: Int?
      var allowed: [(String, String)] = []
      var rule: Rule?
      for argument in try file.arguments(ofCallAt: call) {
        switch argument.label {
        case "name": name = try file.string(argument.range)
        case "scope": scope = try strings(in: file, arrayAt: argument.range.lowerBound)
        case "limit": ceiling = file.integer(in: argument.range)
        case "allowed":
          allowed = try file.elements(from: argument.range.lowerBound, open: "[", close: "]")
            .compactMap { entry in
              guard let colon = entry.first(where: { file.tokens[$0].text == ":" }) else {
                return nil
              }
              return (
                try file.string(entry.lowerBound..<colon),
                try file.string((colon + 1)..<entry.upperBound)
              )
            }
        case "rule":
          guard let first = argument.range.first, file.tokens[first].text == "PolicyRule" else {
            throw file.failure(at: call, "a `PatternRow` whose `rule:` is not a `PolicyRule(…)`")
          }
          rule = try policyRule(in: file, at: first)
        default: continue
        }
      }
      guard let rule, let ceiling, !name.isEmpty else {
        throw file.failure(at: call, "a `PatternRow` without a name, a ceiling or a rule")
      }
      let exemptions = allowed.sorted { $0.0 < $1.0 }.map { "\(code($0.0)): \($0.1)" }
      table.append(
        name, scope.map(code).joined(separator: ", "), String(ceiling), rule.rule, rule.fix,
        exemptions.joined(separator: "; "))
    }
    return table.rendered
  }

  static func strings(in file: SwiftSource, arrayAt start: Int) throws -> [String] {
    try file.elements(from: start, open: "[", close: "]").map { try file.string($0) }
  }

  // MARK: The banned patterns

  static func bannedPatterns(_ source: DocsSource) throws -> String {
    let configuration = LintConfiguration(text: try source.read(".swiftlint.yml"))
    var table = MarkdownTable("Rule", "Reads", "Bans", "Fix", "Written in", "Exempt")
    for rule in configuration.rules {
      let message = rule.message
      let fix = message.range(of: "Fix: ")
      let home = message.range(of: "Rule: ")
      let bans = String(message[..<(fix?.lowerBound ?? home?.lowerBound ?? message.endIndex)])
      let fixText =
        fix.map { String(message[$0.upperBound..<(home?.lowerBound ?? message.endIndex)]) } ?? ""
      let homeText = home.map { String(message[$0.upperBound...]) } ?? ""
      let reads =
        rule.included.isEmpty
        ? configuration.included.map(code).joined(separator: ", ")
        : rule.included.map { code(LintConfiguration.path($0)) }.joined(separator: ", ")
      table.append(
        "\(code(rule.id))" + (rule.name.map { " (\($0))" } ?? ""), reads,
        sentence(bans), sentence(fixText), homeText.trimmingCharacters(in: .whitespaces),
        rule.excluded.map { code(LintConfiguration.path($0)) }.joined(separator: ", "))
    }
    return table.rendered
  }
}

/// `text` trimmed, with its first letter capitalized, as a cell starts a sentence.
private func sentence(_ text: String) -> String {
  let trimmed = text.trimmingCharacters(in: .whitespaces)
  return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
}

/// `.swiftlint.yml`, in the shape it is written in: the enabled built-in rules with the
/// comment above each, and the custom rules with their fields.
struct LintConfiguration {
  struct Rule {
    let id: String
    var name: String?
    var message = ""
    var included: [String] = []
    var excluded: [String] = []
  }

  var included: [String] = []
  var rules: [Rule] = []

  init(text: String) {
    var enabled: [String] = []
    var comments: [String: [String]] = [:]
    var pending: [String] = []
    var section = ""
    var key = ""
    var custom: [Rule] = []
    for line in text.components(separatedBy: "\n") {
      let indent = line.prefix { $0 == " " }.count
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if trimmed.hasPrefix("#") {
        if indent == 0 {
          pending.append(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces))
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
        continue
      }
      switch section {
      case "included":
        if trimmed.hasPrefix("- ") { included.append(String(trimmed.dropFirst(2))) }
      case "only_rules":
        if trimmed.hasPrefix("- ") { enabled.append(String(trimmed.dropFirst(2))) }
      case "custom_rules":
        if indent == 2, trimmed.hasSuffix(":") {
          custom.append(Rule(id: String(trimmed.dropLast())))
          key = ""
          continue
        }
        guard !custom.isEmpty else { continue }
        if indent == 4 {
          key = String(trimmed.prefix { $0 != ":" })
          let value = trimmed.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
          switch key {
          case "name": custom[custom.count - 1].name = value
          case "included" where !value.isEmpty:
            custom[custom.count - 1].included.append(Self.unquote(value))
          default: break
          }
        } else if key == "included" || key == "excluded", trimmed.hasPrefix("- ") {
          let entry = trimmed.dropFirst(2).components(separatedBy: "  # ")[0]
          let path = Self.unquote(entry.trimmingCharacters(in: .whitespaces))
          if key == "included" {
            custom[custom.count - 1].included.append(path)
          } else {
            custom[custom.count - 1].excluded.append(path)
          }
        } else if key == "message" {
          let joined = custom[custom.count - 1].message
          custom[custom.count - 1].message = joined.isEmpty ? trimmed : joined + " " + trimmed
        }
      default:
        continue
      }
    }
    // A built-in rule's message is the comment above it: the ban, then `Fix:` and `Rule:`.
    for id in enabled where id != "custom_rules" && id != "superfluous_disable_command" {
      var rule = Rule(id: id)
      rule.message = (comments[id] ?? []).joined(separator: " ")
      rules.append(rule)
    }
    rules += custom
  }

  /// A single-quoted YAML scalar's value, where `''` is one quote.
  static func unquote(_ value: String) -> String {
    guard value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") else { return value }
    return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
  }

  /// A path pattern as a reader names the path: `(^|/)Helper/` is `Helper/`.
  static func path(_ pattern: String) -> String {
    var text = pattern
    if text.hasPrefix("(^|/)") { text.removeFirst("(^|/)".count) }
    if text.hasSuffix("$") { text.removeLast() }
    return text.replacingOccurrences(of: "\\.", with: ".")
  }
}
