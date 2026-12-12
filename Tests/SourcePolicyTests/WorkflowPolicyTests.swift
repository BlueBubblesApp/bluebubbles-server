//  WorkflowPolicyTests
//  The Swift workflows pass `Tools/ci/workflow-policy.py`, and the check reads every one.
//
//  A workflow runs third-party code with the repository's token, on every pull request and
//  every release, and nothing in `swift build` reads it. The rules (pinned actions from an
//  allowlist, read-only tokens, no schedule or branch push, no credential left on disk, no
//  secret outside the release, no event text spliced into a script) are one Python script,
//  so the gate's Linux job and the pre-commit hook run them without a Swift build. This runs
//  the same script inside `swift test`, so a workflow edit that breaks one fails where it was
//  made. It also holds the script to the tree: a new `swift-*.yml` or action the script does
//  not read would be a workflow nothing checks, and the scanner's list of them is compared
//  with the script's.

import BBTestCore
import Foundation
import Testing

@Suite("Workflow policy")
struct WorkflowPolicyTests {

  static let policy = PolicyRule(
    rule: "The Swift workflows pin every action to a commit SHA from the allowlist, declare "
      + "a read-only top-level `permissions:`, run on pull requests and releases only, persist "
      + "no checkout credential, keep secrets in the release workflow and pass event text "
      + "through `env:`.",
    fix: "Run `python3 Tools/ci/workflow-policy.py` and apply the fix each line names.",
    home: #".claude/docs/workflow.md, "The workflow policy""#)

  private static let script = "Tools/ci/workflow-policy.py"

  @Test("The Swift workflows pass the workflow policy")
  func workflowsPass() throws {
    let run = try PythonTool.run(Self.script)
    let findings = run.lines(startingWith: ".github/")
    #expect(run.status == 0, Self.policy.comment(findings.isEmpty ? [run.output] : findings))
  }

  @Test("The check reads every Swift workflow and action")
  func checkReadsEveryWorkflow() throws {
    var expected = try SourceScanner.files(
      under: [".github/workflows"], extensions: ["yml"], minimum: 4
    )
    .map(\.path)
    .filter { $0.split(separator: "/").last?.hasPrefix("swift-") == true }
    if FileManager.default.fileExists(atPath: Repository.url(".github/actions").path) {
      expected += try SourceScanner.files(under: [".github/actions"], extensions: ["yml"])
        .map(\.path).filter { $0.hasSuffix("/action.yml") }
    }
    let run = try PythonTool.run(Self.script)
    let summary = try #require(run.lines(startingWith: "workflow-policy: ").last)
    let checked =
      summary.split(separator: ":", maxSplits: 1).last?
      .split(separator: " ").map(String.init).filter { $0.hasPrefix(".github/") } ?? []
    #expect(
      Set(checked) == Set(expected),
      "the script read \(checked.sorted()); the tree holds \(expected.sorted())")
  }

  @Test("Each rule fires on a broken copy of a workflow")
  func eachRuleFires() throws {
    let run = try PythonTool.run(Self.script, "--self-test")
    #expect(
      run.status == 0,
      Comment(rawValue: "python3 \(Self.script) --self-test failed:\n" + run.output))
  }
}
