//  AuditSections
//  `docs/AUDIT_LOG.md`'s catalog, categories and severities, from `BBAudit`'s declarations.
//
//  The page is what a SIEM rule or a Postgres query is written against, so a kind the server
//  writes and the page does not list is a record somebody receives and cannot look up. Every
//  word here comes from the declarations: `AuditEventKind.documentation` and
//  `metadataFields`, `AuditCategory.summary` and `catalogNote`, `AuditSeverity.meaning` and
//  `syslogCode`.

import BBAudit
import Foundation

enum AuditSections {

  static let sections = [
    GeneratedSection("audit-categories") { _ in categories() },
    GeneratedSection("audit-severities") { _ in severities() },
    GeneratedSection("audit-kinds") { _ in catalog() },
  ]

  static func categories() -> String {
    var table = MarkdownTable(code("category"), "What it covers")
    for category in AuditCategory.allCases {
      table.append(code(category.rawValue), category.summary)
    }
    return table.rendered
  }

  static func severities() -> String {
    var table = MarkdownTable(code("severity"), "Syslog code", "Meaning")
    for severity in AuditSeverity.allCases {
      table.append(code(severity.rawValue), String(severity.syslogCode), severity.meaning)
    }
    return table.rendered
  }

  /// Every kind under its category's heading, in declaration order. Adjacent kinds that say
  /// the same thing and carry the same fields are one entry, as they are one `case`.
  static func catalog() -> String {
    var blocks: [String] = []
    for category in AuditCategory.allCases {
      blocks.append("### \(code(category.rawValue))")
      if let note = category.catalogNote { blocks.append(note) }
      var group: [AuditEventKind] = []
      func flush() {
        guard let first = group.first else { return }
        let names = group.map { "**\(code($0.rawValue))**" }.joined(separator: " and ")
        let fields = first.metadataFields
        let entry = "\(names): \(first.documentation)"
        if fields.isEmpty {
          blocks.append(entry + " No metadata.")
        } else {
          var table = MarkdownTable("Field", "Type", "Meaning")
          for field in fields {
            table.append(code(field.name), field.documentedType, field.description)
          }
          blocks.append(entry)
          blocks.append(table.rendered)
        }
        group = []
      }
      for kind in AuditEventKind.allCases where kind.category == category {
        if let last = group.last,
          last.documentation != kind.documentation || last.metadataFields != kind.metadataFields
        {
          flush()
        }
        group.append(kind)
      }
      flush()
    }
    return blocks.joined(separator: "\n\n")
  }
}
