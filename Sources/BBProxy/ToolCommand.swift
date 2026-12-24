//  ToolCommand
//  Running one command of an external tool to completion, and the four ways that fails.
//
//  zrok and Tailscale each wrapped `Subprocess` the same way: check the binary exists, run
//  it with merged output, map a timeout and a launch failure, refuse a non-zero exit, and
//  each declared the same four error cases with the tool's name in the sentence. One runner
//  and one error, with the tool named, so a third binary tunnel gets both by calling rather
//  than by copying.
//
//  Deliberately NOT `DaemonProcess`: that supervises a long-running tunnel, waits for a
//  readiness line, and restarts what dies. None of that applies to `zrok overview` or
//  `tailscale status`, and every one of those behaviors would be actively wrong for them.

import BBCore
import Foundation
import Logging

/// What running one command of an external tool can fail with.
///
/// `tool` is the name a person reads ("zrok", "Tailscale") and is also what prefixes the
/// diagnostic code, so a report says which tool without a second field.
package enum ToolCommandError: BBError, Equatable {
  case executableMissing(tool: String, path: String)
  case launchFailed(tool: String, reason: String)
  /// The command ran and failed. `output` is the tool's own words, which are the only
  /// useful explanation; "exit status 1" names nothing a user could act on.
  case commandFailed(tool: String, command: String, output: String)
  /// Not `TimedOut`: the sentence names the tool and the command, which is what a person acts on.
  case timedOut(tool: String, command: String)

  package var message: String {
    switch self {
    case .executableMissing(let tool, let path):
      "the \(tool) program is missing at \(path)"
    case .launchFailed(_, let reason):
      reason
    case .commandFailed(let tool, _, let output):
      output.isEmpty ? "\(tool) failed without printing anything" : output
    case .timedOut(let tool, let command):
      "\(tool) \(command) did not finish in time"
    }
  }

  package var tool: String {
    switch self {
    case .executableMissing(let tool, _), .launchFailed(let tool, _),
      .commandFailed(let tool, _, _), .timedOut(let tool, _):
      tool
    }
  }

  package var code: String {
    let prefix = tool.lowercased()
    return switch self {
    case .executableMissing: "\(prefix).executable_missing"
    case .launchFailed: "\(prefix).launch_failed"
    case .commandFailed: "\(prefix).command_failed"
    case .timedOut: "\(prefix).timed_out"
    }
  }

  package var domain: Subsystem { .proxy }

  /// Every case is folded into `ProxyError.tunnelFailed` by the provider, whose message
  /// is what a person reads; this is what a diagnostic report carries for one caught on
  /// its own.
  package var title: String { "\(tool) reported a problem" }

  /// `message` already carries the tool's own words, which are the only useful explanation.
  package var body: String { message }
}

/// A subprocess that is expected to finish, as opposed to one that is expected to stay up.
package enum ToolCommand {

  package struct Result: Sendable, Equatable {
    package let output: String
    package let succeeded: Bool
    /// Killed by the backstop timeout, with its output lost. Only ever true when the
    /// caller tolerated `.timeout`; otherwise a timeout throws.
    package let timedOut: Bool
  }

  /// The program a command runs, and what every command of it is run with.
  package struct Program: Sendable {
    /// The name a person reads ("zrok", "Tailscale"), which also prefixes the error's code.
    package let tool: String
    package let executablePath: String
    package let environment: [String: String]
    package let logger: Logger?

    package init(
      tool: String, executablePath: String, environment: [String: String] = [:],
      logger: Logger? = nil
    ) {
      self.tool = tool
      self.executablePath = executablePath
      self.environment = environment
      self.logger = logger
    }
  }

  /// The endings a caller expects, and so wants as a `Result` rather than a throw.
  package struct Tolerated: OptionSet, Sendable {
    package let rawValue: Int
    package init(rawValue: Int) { self.rawValue = rawValue }

    /// A non-zero exit: `tailscale status` exits non-zero while the node is down, and
    /// that is the answer.
    package static let failure = Tolerated(rawValue: 1 << 0)
    /// Being killed by the backstop timeout, with the output lost.
    package static let timeout = Tolerated(rawValue: 1 << 1)
  }

  /// Everything a finished command printed, or the error that stopped it.
  ///
  /// Output is drained CONCURRENTLY rather than read after the process exits. A pipe holds
  /// about 64KB, and `zrok overview` on an account with a few shares prints more than that;
  /// so waiting for the exit first would deadlock: the tool blocks writing into a full pipe
  /// nobody is reading, and we block waiting for a process that can never finish.
  /// `Subprocess` owns the draining, the timeout and the stdin detach.
  ///
  /// Merged output, because zrok puts its errors on one stream and its answers on the
  /// other, and which is which has moved between versions.
  package static func run(
    _ program: Program,
    arguments: [String],
    describedAs command: String,
    timeout: Duration,
    tolerating tolerated: Tolerated = []
  ) async throws -> Result {
    let tool = program.tool
    guard FileManager.default.isExecutableFile(atPath: program.executablePath) else {
      throw ToolCommandError.executableMissing(tool: tool, path: program.executablePath)
    }
    let result: Subprocess.Result
    do {
      result = try await Subprocess.run(
        program.executablePath, arguments,
        environment: program.environment,
        output: .merged,
        timeout: timeout
      )
    } catch let failure as Subprocess.Failure {
      switch failure {
      case .timedOut:
        if tolerated.contains(.timeout) {
          return Result(output: "", succeeded: false, timedOut: true)
        }
        throw ToolCommandError.timedOut(tool: tool, command: command)
      case .launchFailed(_, let reason):
        throw ToolCommandError.launchFailed(tool: tool, reason: reason)
      }
    }
    let output = result.trimmedText
    program.logger?.trace(
      "\(tool) command finished",
      metadata: [
        "command": .string(command),
        "status": .stringConvertible(result.status),
      ])
    guard result.succeeded || tolerated.contains(.failure) else {
      throw ToolCommandError.commandFailed(tool: tool, command: command, output: output)
    }
    return Result(output: output, succeeded: result.succeeded, timedOut: false)
  }
}
