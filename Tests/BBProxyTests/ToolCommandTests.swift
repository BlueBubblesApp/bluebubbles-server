//  ToolCommandTests
//  One command of an external tool, run to completion, and the four ways that ends.
//
//  A failed exit and a timeout throw unless the caller said it expects them: `tailscale
//  status` exits non-zero while the node is down, and `tailscale up` is killed by a backstop
//  when it ignores its own `--timeout`, and in both cases what it printed is the answer.
//  Each command here is `/bin/sh` with a script, so nothing outside a stock macOS runs.

import Foundation
import Testing

@testable import BBProxy

@Suite("Running a tool's command")
struct ToolCommandTests {

  private func run(
    _ script: String, timeout: Duration = .seconds(10), tolerating: ToolCommand.Tolerated = []
  ) async throws -> ToolCommand.Result {
    try await ToolCommand.run(
      ToolCommand.Program(
        tool: "Shell", executablePath: "/bin/sh", environment: ["BB_TOOL_TEST": "set"]),
      arguments: ["-c", script], describedAs: "test", timeout: timeout,
      tolerating: tolerating)
  }

  @Test("A command that succeeds returns everything it printed, both streams merged")
  func succeeds() async throws {
    let result = try await run(#"echo "out $BB_TOOL_TEST"; echo err 1>&2"#)
    #expect(result.succeeded && !result.timedOut)
    #expect(result.output.contains("out set") && result.output.contains("err"))
  }

  @Test("A program that is not there is named, and nothing is launched")
  func missingExecutable() async throws {
    await #expect(throws: ToolCommandError.executableMissing(tool: "Shell", path: "/nowhere/sh")) {
      try await ToolCommand.run(
        ToolCommand.Program(tool: "Shell", executablePath: "/nowhere/sh"), arguments: [],
        describedAs: "test", timeout: .seconds(1))
    }
  }

  @Test("A failed exit throws with the tool's own words, unless it is expected")
  func failure() async throws {
    await #expect(
      throws: ToolCommandError.commandFailed(tool: "Shell", command: "test", output: "no node")
    ) {
      try await run("echo no node; exit 3")
    }
    let tolerated = try await run("echo no node; exit 3", tolerating: .failure)
    #expect(!tolerated.succeeded && !tolerated.timedOut && tolerated.output == "no node")
  }

  @Test("A timeout throws, unless it is expected, when it is a result with no output")
  func timeout() async throws {
    await #expect(throws: ToolCommandError.timedOut(tool: "Shell", command: "test")) {
      try await run("sleep 5", timeout: .milliseconds(200))
    }
    let tolerated = try await run("sleep 5", timeout: .milliseconds(200), tolerating: .timeout)
    #expect(tolerated == ToolCommand.Result(output: "", succeeded: false, timedOut: true))
  }

  @Test("Tolerating a timeout does not tolerate a failure")
  func timeoutToleranceAlone() async throws {
    await #expect(throws: ToolCommandError.self) {
      try await run("exit 1", tolerating: .timeout)
    }
  }
}
