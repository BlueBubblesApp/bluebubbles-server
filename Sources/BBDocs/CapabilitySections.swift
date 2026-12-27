//  CapabilitySections
//  The reasons table in `docs/api/README.md`, from `CapabilityAssessment.Reason`.
//
//  The raw values are wire values a client branches on, and their declared order is the order
//  a client resolves them in, so the table is the cases in that order with what each means.

import BBPrivateAPICatalog
import Foundation

enum CapabilitySections {

  static let sections = [
    GeneratedSection("capability-reasons") { _ in reasons() }
  ]

  static func reasons() -> String {
    var table = MarkdownTable("Reason", "Meaning")
    for reason in CapabilityAssessment.Reason.allCases {
      table.append(code(reason.rawValue), reason.meaning)
    }
    return table.rendered
  }
}
