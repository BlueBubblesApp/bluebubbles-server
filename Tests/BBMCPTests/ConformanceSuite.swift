//  ConformanceSuite
//  Which conformance suite `ConformanceHarnessTests` runs, and what it is known to fail.
//
//  **The version is pinned, and it is a prerelease on purpose.** `0.2.0-alpha.12` is the
//  newest release that carries scenarios for the 2026-07-28 revision and the requirement
//  sets (`--requirements <revision>`: the scenarios a revision demands, run on that
//  revision's wire). The newest stable release, 0.1.16, covers 2025-06-18 and 2025-11-25
//  only, and every server scenario it has is in the prerelease's 2025-11-25 set. A floating
//  tag would let a new scenario fail a run nobody changed, so a newer release is adopted by
//  editing `version` and re-running.
//
//  **The suite cannot send a credential.** It has no option for an `Authorization` header,
//  which is why it is pointed at the harness's stub authenticator and never at a server.
//
//  **Every expected failure has a reason, and the list is enforced in both directions.** The
//  suite takes the list as a baseline: a failure that is not on it fails the run, and so
//  does an entry that passes, so the list cannot outlive what it excuses. An entry is one
//  check (`scenario:check-id`) wherever the rest of its scenario passes, so the checks
//  beside it stay enforced. Three kinds of entry, and no other kind belongs here:
//
//  - `notOffered`: the scenario exercises a part of the protocol this server does not
//    have (resources, prompts, completion, logging, server-to-client requests, progress,
//    binary content). Its absence is the design; the scenario cannot pass.
//  - `fixtureOnly`: the check needs a diagnostic tool whose behavior the endpoint has no
//    way to express, and reports itself "not testable" without it.
//  - `byDesign`: the server answers differently from what the scenario wants, deliberately.
//
//  A warning counts as a failure against a baseline, so a scenario that only warns is
//  listed too. What is NOT listed is what a requirement set runs without scoring: the tasks
//  extension and the scenarios the suite marks pending. Those are reported, cannot fail the
//  run, and are not this server's to excuse: it implements no tasks, and mirrors no tool
//  parameter into a header (the parameters are chat identifiers and message text).
//
//  A scenario this server could pass with a tool to call is given that tool instead
//  (`ConformanceFixtureTools`), so the call path is judged by the suite and not only by us.

import BBCore
import Foundation

@testable import BBMCP

enum ConformanceSuite {
  static let package = "@modelcontextprotocol/conformance"
  static let version = "0.2.0-alpha.12"

  /// The requirement sets run, one per era's newest revision. 2025-06-18 has no set of its
  /// own; its scenarios are all in the 2025-11-25 one.
  static let revisions = ["2025-11-25", "2026-07-28"]

  enum Reason: String {
    case notOffered = "not offered"
    case fixtureOnly = "needs a diagnostic tool this endpoint cannot express"
    case byDesign = "by design"
  }

  struct ExpectedFailure {
    /// A scenario, or `scenario:check-id` for one check of it.
    let entry: String
    let revisions: [String]
    let reason: Reason
    let detail: String
  }

  private static let legacy = ["2025-11-25"]
  private static let modern = ["2026-07-28"]
  private static let both = revisions

  private static func failures(
    _ entries: [String], _ revisions: [String], _ reason: Reason, _ detail: String
  ) -> [ExpectedFailure] {
    entries.map { ExpectedFailure(entry: $0, revisions: revisions, reason: reason, detail: detail) }
  }

  static let expectedFailures: [ExpectedFailure] =
    failures(
      ["dns-rebinding-protection:localhost-host-valid-accepted"], both, .byDesign,
      "any Origin header is refused with 403, a loopback one included: no MCP client is a web "
        + "page. The other half of the scenario, refusing a foreign Host and Origin, passes")
    + failures(
      [
        "resources-list", "resources-read-text", "resources-read-binary",
        "resources-templates-read",
      ], both, .notOffered, "no resources capability")
    + failures(
      ["resources-subscribe", "resources-unsubscribe"], legacy, .notOffered,
      "no resources capability")
    + failures(
      [
        "prompts-list", "prompts-get-simple", "prompts-get-with-args",
        "prompts-get-embedded-resource", "prompts-get-with-image",
      ], both, .notOffered, "no prompts capability")
    + failures(["completion-complete"], both, .notOffered, "no completions capability")
    + failures(
      ["logging-set-level", "tools-call-with-logging"], legacy, .notOffered,
      "no logging capability")
    + failures(
      [
        "tools-call-image", "tools-call-audio", "tools-call-embedded-resource",
        "tools-call-mixed-content",
      ], both, .notOffered,
      "a tool result here is one text block and its structured value; no tool returns media")
    + failures(
      ["tools-call-with-progress"], both, .notOffered,
      "answers are single JSON bodies, so there is no stream to carry a progress notification")
    + failures(
      [
        "tools-call-sampling", "tools-call-elicitation", "elicitation-sep1034-defaults",
        "elicitation-sep1330-enums",
      ], legacy, .notOffered, "the server sends a client no requests")
    + failures(
      [
        "input-required-result-basic-elicitation", "input-required-result-basic-sampling",
        "input-required-result-basic-list-roots", "input-required-result-request-state",
        "input-required-result-multiple-input-requests", "input-required-result-multi-round",
        "input-required-result-non-tool-request", "input-required-result-result-type",
        "input-required-result-tampered-state", "input-required-result-capability-check",
      ], modern, .notOffered, "no tool asks the client for input, so no result is incomplete")
    + failures(
      [
        "input-required-result-missing-input-response",
        "input-required-result-ignore-extra-params",
      ], modern, .notOffered,
      "the same; the suite warns that it could not find its tool, and a warning counts")
    + failures(
      [
        "sep-2164-resource-not-found:sep-2164-error-code",
        "sep-2164-resource-not-found:sep-2164-data-uri",
      ],
      modern, .notOffered,
      "no resources capability, so resources/read is an unknown method and not a missing "
        + "resource")
    + failures(
      ["server-sse-multiple-streams:server-sse-multiple-streams-session"], legacy, .byDesign,
      "no session id is issued and no stream is opened, so the scenario has nothing to open "
        + "two of; it reports that as a warning, and a warning counts")
    + failures(
      [
        "caching:sep-2549-prompts-list-caching-hints",
        "caching:sep-2549-resources-list-caching-hints",
        "caching:sep-2549-resources-templates-list-caching-hints",
      ], modern, .notOffered,
      "no prompts or resources to list. The tools/list and discover hints pass")
    + failures(
      [
        "server-stateless:sep-2575-server-rejects-undeclared-capability",
        "server-stateless:sep-2575-missing-capability-http-400",
      ], modern, .fixtureOnly,
      "no tool needs a client capability, so nothing can be refused for a missing one")
    + failures(
      [
        "server-stateless:sep-2575-http-server-no-independent-requests-on-stream",
        "server-stateless:sep-2575-server-no-log-without-loglevel",
      ], modern, .fixtureOnly, "there is no response stream and no log notification to inspect")

  /// The baseline file the suite reads for one revision, each entry under its reason.
  static func baseline(for revision: String) -> String {
    var lines = [
      "# Written by ConformanceHarnessTests from ConformanceSuite.expectedFailures.",
      "server:",
    ]
    for failure in expectedFailures where failure.revisions.contains(revision) {
      lines.append("  # \(failure.reason.rawValue): \(failure.detail)")
      lines.append("  - \(failure.entry)")
    }
    return lines.joined(separator: "\n") + "\n"
  }

  /// The arguments after `npx` for one revision's run.
  static func arguments(url: String, revision: String, baseline: String, results: String)
    -> [String]
  {
    [
      "--yes", "\(package)@\(version)", "server", "--url", url, "--requirements", revision,
      "--expected-failures", baseline, "--output-dir", results,
    ]
  }
}

/// The tools the suite's scenarios call by name, for the scenarios this endpoint can pass.
/// They are in the harness's registry only, so what the suite judges is the shipping call
/// path (the result framing, the error framing, a schema passed through untouched) and the
/// shipping registry gains nothing.
enum ConformanceFixtureTools {

  static let all = [simpleText, errorHandling, jsonSchema]

  private static let emptyOutput = MCPSchema.object(["text": MCPSchema.string("The answer.")])

  static let simpleText = MCPTool(
    name: "test_simple_text", title: "Simple text", description: "Returns a line of text.",
    inputSchema: MCPSchema.object([:]), outputSchema: emptyOutput, annotations: .read,
    grant: .read,
    run: { _, _ in
      MCPToolOutput(
        structured: .object(["text": .string("This is a simple text response for testing.")]))
    })

  static let errorHandling = MCPTool(
    name: "test_error_handling", title: "Error handling", description: "Always refuses.",
    inputSchema: MCPSchema.object([:]), outputSchema: emptyOutput, annotations: .read,
    grant: .read,
    run: { _, _ in
      throw MCPToolFailure("This tool intentionally returns an error for testing")
    })

  /// The input schema the `json-schema-2020-12` scenario looks for, keyword for keyword.
  static let jsonSchema = MCPTool(
    name: "json_schema_2020_12_tool", title: "JSON Schema 2020-12",
    description: "Tool with JSON Schema 2020-12 features",
    inputSchema: .object([
      "$schema": .string("https://json-schema.org/draft/2020-12/schema"),
      "type": .string("object"),
      "$defs": .object([
        "address": .object([
          "$anchor": .string("addressDef"), "type": .string("object"),
          "properties": .object([
            "street": .object(["type": .string("string")]),
            "city": .object(["type": .string("string")]),
          ]),
        ])
      ]),
      "properties": .object([
        "name": .object(["type": .string("string")]),
        "address": .object(["$ref": .string("#/$defs/address")]),
        "contactMethod": .object([
          "type": .string("string"), "enum": .array([.string("phone"), .string("email")]),
        ]),
        "phone": .object(["type": .string("string")]),
        "email": .object(["type": .string("string")]),
      ]),
      "allOf": .array([
        .object([
          "anyOf": .array([
            .object(["required": .array([.string("phone")])]),
            .object(["required": .array([.string("email")])]),
          ])
        ])
      ]),
      "if": .object([
        "properties": .object(["contactMethod": .object(["const": .string("phone")])]),
        "required": .array([.string("contactMethod")]),
      ]),
      "then": .object(["required": .array([.string("phone")])]),
      "else": .object(["required": .array([.string("email")])]),
      "additionalProperties": .bool(false),
    ]),
    outputSchema: emptyOutput, annotations: .read, grant: .read,
    run: { _, _ in MCPToolOutput(structured: .object(["text": .string("ok")])) })
}
