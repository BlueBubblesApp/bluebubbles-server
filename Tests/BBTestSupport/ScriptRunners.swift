//  ScriptRunners
//  The AppleScript runners a test hands a sender when it means to reach the send path.
//
//  `UnreachableScriptRunner` is for a test that must never get there. These two are for one
//  that must: `FailingScriptRunner` stands in for Messages refusing the script, and
//  `RecordingScriptRunner` for Messages taking it, keeping what each call was handed. Six
//  private copies existed across four targets, two of them identical, and each kept a
//  different slice of the call (the handler, the arguments, the file paths, the attempt
//  count); this keeps the whole call, so a test reads the slice it asserts on.
//
//  `RecordingScriptRunner` is a class behind a lock rather than an actor so that a test reads
//  what it recorded without an `await`, which is what the retry tests' `#expect`s do.

import BBAppleScript
import Foundation

/// A runner whose every call throws `error`, standing in for Messages refusing the script.
package struct FailingScriptRunner: AppleScriptRunning {

  package let error: any Error

  /// - Parameter error: what every call throws. The default is the shape a real refusal
  ///   takes, `MessageSendError.scriptFailed`.
  package init(
    _ error: any Error = MessageSendError.scriptFailed(number: -1, message: "refused in a test")
  ) {
    self.error = error
  }

  package func run(
    key: String, source: String, handler: String,
    arguments: [AppleScriptValue], target: String, timeout: Duration
  ) async throws -> String? {
    throw error
  }
}

/// A runner that keeps every call it was handed, and answers each with `outcome`.
package final class RecordingScriptRunner: AppleScriptRunning, @unchecked Sendable {

  /// One call, as the sender made it.
  package struct Call: Sendable {
    package let key: String
    package let handler: String
    package let arguments: [AppleScriptValue]
    package let target: String
  }

  private let lock = NSLock()
  private var recorded: [Call] = []
  private let outcome: @Sendable (_ attempt: Int) throws -> String?

  /// - Parameter outcome: called with the attempt number, 1-based, after the call is recorded.
  ///   The default accepts every script and returns nothing, which is Messages taking a send.
  package init(outcome: @escaping @Sendable (_ attempt: Int) throws -> String? = { _ in nil }) {
    self.outcome = outcome
  }

  /// A runner that records every call and fails each one with `error`.
  ///
  /// Typed as `AppleScriptError`, the runner's own failure, so a call site can write
  /// `.alwaysFailing(.timedOut(target: "Messages"))`.
  package static func alwaysFailing(_ error: AppleScriptError) -> RecordingScriptRunner {
    RecordingScriptRunner { _ in throw error }
  }

  /// Every call, in order.
  package var calls: [Call] { lock.withLock { recorded } }

  /// How many calls were made.
  package var attempts: Int { calls.count }

  /// The handler each call named, in order.
  package var handlers: [String] { calls.map(\.handler) }

  /// The arguments each call was handed, in order.
  package var arguments: [[AppleScriptValue]] { calls.map(\.arguments) }

  /// Every file path handed to any call, in order.
  package var paths: [String] {
    calls.flatMap(\.arguments).compactMap { value in
      if case .path(let path) = value { return path }
      return nil
    }
  }

  package func run(
    key: String, source: String, handler: String,
    arguments: [AppleScriptValue], target: String, timeout: Duration
  ) async throws -> String? {
    let attempt = lock.withLock {
      recorded.append(Call(key: key, handler: handler, arguments: arguments, target: target))
      return recorded.count
    }
    return try outcome(attempt)
  }
}
