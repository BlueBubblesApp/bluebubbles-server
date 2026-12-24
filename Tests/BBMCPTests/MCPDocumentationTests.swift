//  MCPDocumentationTests
//  What `docs/MCP.md` writes by hand agrees with the server.
//
//  The page is what a person reads before handing an assistant a token. Its tools table is
//  generated from `MCPToolRegistry.standard` (`GeneratedDocsTests` holds it); the prose around
//  it is not, so this holds the prose: it names no tool the registry lacks, it names the MCP
//  service's identifier and each value of its reach field with the label the form shows, it
//  names every sending rule by the reason a refusal is recorded under, and it names every
//  protocol revision the endpoint speaks.

import BBBuiltIns
import BBCore
import BBMCP
import BBServiceKit
import BBTestCore
import Testing

@Suite("MCP documentation")
struct MCPDocumentationTests {

  @Test("The page names no tool the registry does not hold")
  func noStrayToolNames() throws {
    let text = try Repository.read("docs/MCP.md")
    let tools = MCPToolRegistry.standard.tools
    // An argument a tool declares is named in code font too, and `send_at` reads as a verb.
    let known = Set(tools.map(\.name))
      .union(tools.flatMap { $0.inputSchema["properties"]?.objectKeys ?? [] })
      // So is a field a message carries, and `read_at` reads as one too.
      .union(["read_at"])
    // A tool name is snake_case with a verb first; these are the verbs the tools use.
    let pattern =
      /`((?:get|list|search|find|send|schedule|react|read|create|delete|mark)_[a-z_]+)`/
    let named = Set(text.matches(of: pattern).map { String($0.output.1) })
    #expect(
      named.subtracting(known).isEmpty,
      "docs/MCP.md names tools that are not registered: \(named.subtracting(known).sorted())")
  }

  @Test("The sending section names every rule a send can be refused by, and its limits")
  func sendingRulesAreDocumented() throws {
    let text = try Repository.read("docs/MCP.md")
    let start = try #require(
      text.range(of: "\n### Sending\n"), "docs/MCP.md has no Sending section")
    let rest = text[start.upperBound...]
    let section = rest[..<(rest.range(of: "\n## ")?.lowerBound ?? rest.endIndex)]
    // Every reason but the two read budgets' is a sending rule's.
    for reason in MCPToolFailure.Denial.allCases
    where reason != .readBudget && reason != .imageBudget {
      #expect(
        section.contains("`\(reason.rawValue)`"),
        "the Sending section of docs/MCP.md does not name the `\(reason.rawValue)` refusal")
    }
    #expect(MCPSendTools.textLimit == 2_000)
    #expect(section.contains("2,000 characters"))
    #expect(MCPSendLimiter.standardLimit == 20)
    #expect(MCPSendLimiter.limitRange == 1...120)
    #expect(section.contains("(1 to 120, 20 unless set)"))
    #expect(MCPSendLimiter.minimumGap == 3)
    #expect(section.contains("three seconds"))
    for reaction in MCPReaction.allCases {
      #expect(text.contains("`\(reaction.rawValue)`"), "docs/MCP.md does not name \(reaction)")
    }
  }

  @Test("The page names the registered service and every value of its reach field")
  func serviceAndReachAreDocumented() throws {
    let text = try Repository.read("docs/MCP.md")
    let manifest = BuiltInManifests.mcp
    #expect(text.contains("`\(manifest.id.rawValue)`"))
    let field = try #require(manifest.fields.first { $0.key == MCPFields.handle(\.exposure).key })
    guard case .select(let options) = field.kind else {
      Issue.record("the reach field is not a select")
      return
    }
    for option in options {
      #expect(
        text.contains("| \(option.label) | `\(option.value)` |"),
        "docs/MCP.md has no reach row for \(option.label) stored as \(option.value)")
    }
    for label in manifest.fields.map(\.label) {
      #expect(text.contains("**\(label)**"), "docs/MCP.md does not name the \(label) field")
    }
  }

  @Test("Every protocol revision the endpoint speaks is on the page")
  func revisionsAreDocumented() throws {
    let text = try Repository.read("docs/MCP.md")
    for version in MCPProtocolVersion.supported {
      #expect(text.contains("`\(version)`"), "docs/MCP.md does not name revision \(version)")
    }
  }
}
