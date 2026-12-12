//  SwiftLintConfigPolicyTests
//  Every exception to a SwiftLint ban says why, and still names something it excuses.
//
//  The single-shape bans run in `swift build`, through SwiftLint and `.swiftlint.yml`. SwiftLint
//  holds the lines; what it does not hold is the exceptions. A disable comment SwiftLint accepts
//  with no reason at all, and a path in a rule's `excluded` list stays there after the file it
//  excused has moved or stopped needing it. So this suite holds the two shapes an exception may
//  take, the way an allowlist entry in `CodePatternPolicyTests` is held:
//
//  - At a site, `// swiftlint:disable:next <rule> - <reason>` (or `disable:this`): nothing that
//    spreads past one line, a rule the configuration enables, and a reason. A disable that
//    suppresses nothing is SwiftLint's own `superfluous_disable_command`, an error there.
//  - In `.swiftlint.yml`, an `excluded` path with `# <reason>` on its line, matching at least
//    one file that still holds what the rule bans. The match reads the file's raw text, so a
//    hit left only in a comment keeps an entry alive; the rule's own match kinds are
//    SwiftLint's to apply, and copying them here would be a second linter.
//
//  It also holds the frame each message carries, and that the lint is attached to the build at
//  all: a configuration nothing runs is a list of rules nothing enforces.
//
//  The configuration is read line by line in the shape it is written in, not by a YAML parser:
//  nothing in the test targets links one, and a shape this cannot read fails loudly as a rule
//  with no regex, never as a pass.

import BBTestCore
import Foundation
import Testing

@Suite("SwiftLint exceptions say why")
struct SwiftLintConfigPolicyTests {

  static let home = #"docs/TESTING.md, "Banned patterns""#

  static let reasonedDisable = PolicyRule(
    rule: "A SwiftLint exception at a site is `// swiftlint:disable:next <rule> - <reason>` (or "
      + "`disable:this`), naming a rule `.swiftlint.yml` enables, with its reason after ` - `.",
    fix: "Write the reason after ` - `, name the rule exactly, or remove the disable and fix "
      + "the line. A file-wide `disable` or an `enable` is never the answer: say it per line.",
    home: home)

  static let reasonedExclusion = PolicyRule(
    rule: "An `excluded` path in `.swiftlint.yml` names a file or directory that still holds "
      + "what its rule bans, with the reason in a `#` comment on the same line.",
    fix: "Add `# <reason>` to the entry, or remove an entry that no longer matches anything.",
    home: home)

  static let framedMessage = PolicyRule(
    rule: "Every banned-pattern rule is an error, and a custom rule's message says the rule, "
      + "then `Fix:`, then `Rule:` naming where it is written.",
    fix: "Set `severity: error` and write the message as the rule, `Fix: …` and `Rule: …`.",
    home: home)

  static let attached = PolicyRule(
    rule: "The banned-pattern lint runs in the build: `BBCore` carries the `BannedPatterns` "
      + "plugin, which reads `.swiftlint.yml`.",
    fix: "Attach the plugin to `BBCore` in `Package.swift` again.",
    home: home)

  // MARK: - Site exceptions

  @Test("Every disable comment names an enabled rule and its reason")
  func disablesCarryReasons() throws {
    let configuration = try LintConfiguration.load()
    let files = try SourceScanner.swiftFiles(under: "Sources", "Helper", "Plugins", minimum: 800)
    var offenses: [Offense] = []
    var seen = 0
    for file in files where file.text.contains("swiftlint:") {
      for line in file.lines {
        guard let command = DisableCommand(comment: line.comment) else { continue }
        seen += 1
        let unknown = command.rules.filter { !configuration.enabledRules.contains($0) }
        if !command.isOneLine || command.reason.isEmpty || command.rules.isEmpty
          || !unknown.isEmpty
        {
          offenses.append(Offense(file, line))
        }
      }
    }
    #expect(offenses.isEmpty, Self.reasonedDisable.comment(offenses))
    // A floor, so a parse that stopped recognizing the comments cannot pass as a clean tree.
    #expect(seen >= 10, "found \(seen) SwiftLint commands; the tree holds more than that")
  }

  // MARK: - Path exceptions

  @Test("Every excluded path has a reason and still excuses a match")
  func exclusionsCarryReasonsAndMatch() throws {
    let configuration = try LintConfiguration.load()
    let files = try SourceScanner.swiftFiles(under: "Sources", "Helper", minimum: 800)
    var offenders: [String] = []
    for rule in configuration.customRules {
      guard let pattern = rule.regex else {
        offenders.append("\(rule.id): no regex could be read")
        continue
      }
      let banned = try NSRegularExpression(
        pattern: pattern, options: [.anchorsMatchLines, .dotMatchesLineSeparators])
      for exclusion in rule.excluded {
        if exclusion.reason.isEmpty {
          offenders.append("\(rule.id): \(exclusion.pattern) has no reason")
        }
        let path = try NSRegularExpression(pattern: exclusion.pattern)
        let excused = files.filter { file in
          path.firstMatch(in: file.path, range: NSRange(file.path.startIndex..., in: file.path))
            != nil
        }
        let stillBanned = excused.contains { file in
          banned.firstMatch(in: file.text, range: NSRange(file.text.startIndex..., in: file.text))
            != nil
        }
        if excused.isEmpty {
          offenders.append("\(rule.id): \(exclusion.pattern) matches no file")
        } else if !stillBanned {
          offenders.append("\(rule.id): \(exclusion.pattern) excuses nothing the rule bans")
        }
      }
    }
    #expect(offenders.isEmpty, Self.reasonedExclusion.comment(offenders))
    #expect(configuration.customRules.contains { !$0.excluded.isEmpty })
  }

  // MARK: - The rules themselves

  @Test("Every rule is an error and every message is framed")
  func rulesAreFramed() throws {
    let configuration = try LintConfiguration.load()
    var offenders: [String] = []
    for rule in configuration.customRules {
      if rule.severity != "error" { offenders.append("\(rule.id): severity is not error") }
      let message = rule.message
      guard let fix = message.range(of: " Fix: "), let home = message.range(of: " Rule: "),
        fix.lowerBound > message.startIndex, fix.upperBound < home.lowerBound
      else {
        offenders.append("\(rule.id): the message is not the rule, Fix: and Rule:")
        continue
      }
    }
    for id in configuration.builtInRules where configuration.severity[id] != "error" {
      offenders.append("\(id): severity is not error")
    }
    #expect(offenders.isEmpty, Self.framedMessage.comment(offenders))
    // The bans this suite's neighbors stopped checking: a configuration read as empty would
    // otherwise pass every test above.
    #expect(configuration.customRules.count >= 25, "read \(configuration.customRules.count)")
    #expect(configuration.builtInRules.contains("superfluous_disable_command"))
  }

  @Test("The lint is attached to the build")
  func attachedToTheBuild() throws {
    let manifest = try SourceScanner.file("Package.swift").code
    let plugin = try SourceScanner.file("Plugins/BannedPatterns/BannedPatterns.swift").code
    var missing: [String] = []
    if !manifest.contains(#"plugins: ["BannedPatterns"]"#) {
      missing.append("Package.swift: no target uses the BannedPatterns plugin")
    }
    if !manifest.contains(#".product(name: "SwiftLintBinary", package: "SwiftLintPlugins")"#) {
      missing.append("Package.swift: the plugin does not run SwiftLint's release binary")
    }
    if !plugin.contains(".swiftlint.yml") || !plugin.contains(".prebuildCommand(") {
      missing.append("Plugins/BannedPatterns: does not lint against .swiftlint.yml before a build")
    }
    #expect(missing.isEmpty, Self.attached.comment(missing))
  }
}

// MARK: - Reading the comments

/// One `swiftlint:` command, read from a comment.
private struct DisableCommand {
  /// `disable:next` or `disable:this`, the two that reach one line.
  let isOneLine: Bool
  let rules: [String]
  let reason: String

  init?(comment: String) {
    let text = comment.trimmingCharacters(in: .whitespaces)
    guard text.hasPrefix("swiftlint:") else { return nil }
    let body = text.dropFirst("swiftlint:".count)
    let parts = body.split(separator: " ", maxSplits: 1).map(String.init)
    let action = parts.first ?? ""
    isOneLine = action == "disable:next" || action == "disable:this"
    let rest = parts.count > 1 ? parts[1] : ""
    if let dash = rest.range(of: " - ") {
      rules = rest[..<dash.lowerBound].split(separator: " ").map(String.init)
      reason = rest[dash.upperBound...].trimmingCharacters(in: .whitespaces)
    } else {
      rules = rest.split(separator: " ").map(String.init)
      reason = ""
    }
  }
}

// MARK: - Reading the configuration

/// `.swiftlint.yml`, in the shape it is written in.
private struct LintConfiguration {
  struct Exclusion {
    let pattern: String
    let reason: String
  }

  struct CustomRule {
    let id: String
    var regex: String?
    var excluded: [Exclusion] = []
    var message = ""
    var severity = ""
  }

  var builtInRules: [String] = []
  var severity: [String: String] = [:]
  var customRules: [CustomRule] = []

  var enabledRules: Set<String> { Set(builtInRules + customRules.map(\.id)) }

  static func load() throws -> LintConfiguration {
    try LintConfiguration(text: Repository.read(".swiftlint.yml"))
  }

  init(text: String) {
    let lines = text.components(separatedBy: "\n")
    var section = ""
    var key = ""
    for line in lines {
      if line.trimmingCharacters(in: .whitespaces).hasPrefix("#") || line.isEmpty { continue }
      let indent = line.prefix { $0 == " " }.count
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if indent == 0 {
        section = String(trimmed.prefix { $0 != ":" })
        let value = trimmed.dropFirst(section.count + 1).trimmingCharacters(in: .whitespaces)
        if !value.isEmpty { severity[section] = value }
        continue
      }
      switch section {
      case "only_rules":
        if trimmed.hasPrefix("- ") {
          let id = String(trimmed.dropFirst(2))
          if id != "custom_rules" { builtInRules.append(id) }
        }
      case "custom_rules":
        if indent == 2, trimmed.hasSuffix(":") {
          customRules.append(CustomRule(id: String(trimmed.dropLast())))
          continue
        }
        guard !customRules.isEmpty else { continue }
        if indent == 4 {
          key = String(trimmed.prefix { $0 != ":" })
          let value = trimmed.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
          switch key {
          case "regex": customRules[customRules.count - 1].regex = Self.unquote(value)
          case "severity": customRules[customRules.count - 1].severity = value
          default: break
          }
        } else if key == "excluded", trimmed.hasPrefix("- ") {
          let entry = trimmed.dropFirst(2)
          let parts = entry.components(separatedBy: "  # ")
          customRules[customRules.count - 1].excluded.append(
            Exclusion(
              pattern: Self.unquote(parts[0].trimmingCharacters(in: .whitespaces)) ?? "",
              reason: parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : ""))
        } else if key == "message" {
          let joined = customRules[customRules.count - 1].message
          customRules[customRules.count - 1].message =
            joined.isEmpty ? trimmed : joined + " " + trimmed
        }
      default:
        if indent == 2, trimmed.hasPrefix("severity:") {
          severity[section] = trimmed.dropFirst("severity:".count)
            .trimmingCharacters(in: .whitespaces)
        }
      }
    }
  }

  /// A single-quoted YAML scalar's value, where `''` is one quote.
  private static func unquote(_ value: String) -> String? {
    guard value.count >= 2, value.hasPrefix("'"), value.hasSuffix("'") else { return nil }
    return String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
  }
}
