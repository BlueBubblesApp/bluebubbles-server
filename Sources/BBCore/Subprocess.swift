//  Subprocess
//  The one way to run a child process.
//
//  Five decisions every caller would otherwise make on its own, and get wrong differently:
//
//    - **Draining.** A pipe holds 64 KB. Calling `waitUntilExit()` before reading it
//      deadlocks the moment a child writes more than that: the child blocks on a full pipe,
//      the parent blocks waiting for the child.
//    - **Timeouts.** A command with no deadline can hang the caller forever; an unpacker
//      that decides to prompt is enough.
//    - **stdin.** Detached, because tools prompt: `unzip` asks when an archive contains a
//      name that already exists, and a child waiting for an answer hangs the caller.
//    - **Where the wait happens.** `waitUntilExit()` blocks. Called from an async function
//      it parks a cooperative-pool thread, which is a thread the rest of the server needs,
//      so the wait is taken off the pool.
//    - **Cancellation.** A canceled caller's child is stopped, and the call THROWS
//      `CancellationError` rather than returning what the child said before it died. A
//      killed child's output is not an answer.
//
//  Only for a tool a stock macOS has. `/usr/bin/sdef`, `lipo`, `git` and the rest of that
//  family are `xcode-select` stubs: with no developer tools they do not run, and the system
//  offers the person an install. Some need more than Command Line Tools: `sdef` refuses
//  without a full Xcode. `StockToolPolicyTests` checks every tool the shipping code names.
//
//  NOT for long-lived processes. A supervised daemon needs streaming output, readiness
//  signals, a termination handler and a record that outlives a crash; see
//  `BBProxy.DaemonProcess` and `DaemonLedger`, which are a different problem and stay their
//  own types. Neither puts a child in a process group of its own: `Process` cannot, so a
//  child shares the server's group and is only ever signaled by its own pid.

import Foundation
import os

package enum Subprocess {

  /// The most child output that is kept, per call.
  ///
  /// Every caller here runs a tool with a few lines of output; the cap is there so that no
  /// caller has to reason about an unbounded child.
  static let maximumCapturedBytes = 4 * 1024 * 1024

  /// How long a child gets between SIGTERM and SIGKILL.
  static let terminationGrace = Duration.seconds(2)

  // MARK: - What came back

  package struct Result: Sendable {
    /// The child's exit status. Zero is success by convention; a few of the binaries we
    /// call do not honor it, which is why this is reported rather than interpreted.
    package let status: Int32
    /// Whatever was captured, per the `Output` mode. Empty under `.discarded`.
    package let output: Data

    package var succeeded: Bool { status == 0 }
    package var text: String { String(decoding: output, as: UTF8.self) }
    /// The usual want: output as text, without the trailing newline every CLI adds.
    package var trimmedText: String {
      text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
  }

  /// What to do with the child's two output streams.
  package enum Output: Sendable {
    /// Both into one stream.
    ///
    /// The right default for tools whose choice of stream is not stable: zrok, tar and
    /// unzip all put some of their answer on stderr and some on stdout, and which is which
    /// has moved between versions.
    case merged
    /// stdout captured, stderr discarded. For a command whose stderr is noise we have no
    /// use for: `csrutil`.
    case standardOutputOnly
    /// Both discarded. For a launch whose output would only interleave into our log with
    /// no context; the caller finds out whether it worked some other way.
    case discarded
  }

  package enum Failure: BBError, Equatable {
    case launchFailed(executable: String, reason: String)
    /// Not `TimedOut`: the sentence names the executable, and a caller inside a request
    /// must not have a killed child answered as that route's 504.
    case timedOut(executable: String, seconds: Double)
  }

  // MARK: - Running one

  /// Runs a command to completion and returns what it said.
  ///
  /// - Parameter timeout: Required, with no default, deliberately: a command with no
  ///   deadline can hang the caller forever, and a default is how that happens by oversight.
  /// - Throws: `Failure.launchFailed` if the binary could not be started at all: a missing
  ///   file, or the wrong architecture, which `posix_spawn` reports here rather than as a
  ///   non-zero exit. `Failure.timedOut` if it had to be killed. `CancellationError` if the
  ///   calling task was canceled while the child was still running, after the child has
  ///   been stopped: what it printed by then is not the answer to anything.
  package static func run(
    _ executable: String,
    _ arguments: [String] = [],
    environment: [String: String] = [:],
    output: Output = .merged,
    timeout: Duration
  ) async throws -> Result {
    let (process, drain) = try prepare(
      executable, arguments, environment: environment, output: output
    )

    // Awaited through the termination handler rather than by blocking a thread on
    // `waitUntilExit()`. The handler is installed BEFORE `run()`, synchronously: assigned
    // from inside a `Task` it loses the race against a command that exits quickly
    // (`echo hello`, nearly always), Foundation calls nothing, and the continuation is
    // resumed by nobody. `OnceContinuation` holds a signal that arrives before the wait attaches.
    let exited = OnceContinuation<Void>()
    let terminated = Locked(false)
    process.terminationHandler = { _ in
      terminated.withLock { $0 = true }
      exited.resume(returning: ())
    }

    do {
      try process.run()
      drain.didLaunch()
    } catch {
      drain.detach()
      throw Failure.launchFailed(
        executable: executable, reason: String(describing: error)
      )
    }

    // The deadline does not cancel the wait: it KILLS THE CHILD, which makes the wait finish
    // on its own, since `terminationHandler` is the only thing that resumes it. SIGTERM can be
    // caught or ignored, which would leave the wait suspended forever, so SIGKILL follows
    // after a grace period.
    let killed = Locked(false)
    let stoppedForCancellation = Locked(false)
    let cancelEscalation = OwnedTask()
    let cancelDisarmed = Locked(false)
    let watchdog = Task {
      try await Task.sleep(for: timeout)
      guard !terminated.value, process.isRunning else { return }
      killed.withLock { $0 = true }
      await Self.terminateAndEscalate(process, terminated: terminated)
    }

    // Cancellation reaches the CHILD, not just the wait: `exited` is resumed only by
    // `terminationHandler`, so without this a canceled caller waits out the full timeout.
    // A child that catches or ignores SIGTERM gets the same SIGKILL grace as a timeout.
    await withTaskCancellationHandler {
      // `try?`: nothing resumes `exited` with an error; the handler only ever signals.
      _ = try? await exited.value()
    } onCancel: {
      guard !terminated.value, process.isRunning else { return }
      stoppedForCancellation.withLock { $0 = true }
      cancelDisarmed.withLock { disarmed in
        guard !disarmed else { return }
        cancelEscalation.run {
          await Self.terminateAndEscalate(process, terminated: terminated)
        }
      }
    }
    watchdog.cancel()
    cancelDisarmed.withLock { disarmed in
      disarmed = true
      cancelEscalation.cancel()
    }

    let output = await drain.finish()

    if killed.value {
      throw Failure.timedOut(executable: executable, seconds: timeout.seconds)
    }
    // Only when WE stopped it. A child that had already exited when the cancellation
    // arrived finished on its own, and its output is a real answer.
    if stoppedForCancellation.value {
      throw CancellationError()
    }
    return Result(status: process.terminationStatus, output: output)
  }

  /// Sends SIGTERM and escalates to SIGKILL after `terminationGrace` if the child has not
  /// yet exited. Checking `terminated` prevents signaling a recycled PID after exit.
  private static func terminateAndEscalate(
    _ process: Process, terminated: Locked<Bool>
  ) async {
    process.terminate()
    // Long enough for a well-behaved child to flush and exit, short enough that a caller
    // already past its deadline or canceled is not stuck on a child that ignores SIGTERM.
    try? await Task.sleep(for: Self.terminationGrace)
    guard !Task.isCancelled, !terminated.value, process.isRunning else { return }
    kill(process.processIdentifier, SIGKILL)
  }

  /// Whether a launched child inherits the server's environment or receives only the
  /// explicit dictionary passed by the caller.
  package enum EnvironmentInheritance: Sendable {
    case inherit
    case replace
  }

  /// Starts a command and does NOT wait for it.
  ///
  /// For a launch whose result is established some other way: `DylibInjector` starts an
  /// application with an inserted dylib and then confirms the injection by whether the
  /// helper connects, which is the only evidence that actually means anything.
  package static func launch(
    _ executable: String,
    _ arguments: [String] = [],
    environment: [String: String] = [:],
    environmentInheritance: EnvironmentInheritance = .inherit
  ) throws {
    let (process, _) = try prepare(
      executable, arguments, environment: environment,
      environmentInheritance: environmentInheritance, output: .discarded
    )
    do {
      try process.run()
    } catch {
      throw Failure.launchFailed(
        executable: executable, reason: String(describing: error)
      )
    }
  }

  // MARK: - Shared setup

  /// Builds the process and starts draining it, without running it.
  ///
  /// The drain is attached BEFORE `run()` in every path above, which is what makes the
  /// 64 KB pipe limit a non-issue: output is absorbed as it arrives rather than read after
  /// the child has finished, so a chatty command cannot fill the pipe and block itself.
  private static func prepare(
    _ executable: String,
    _ arguments: [String],
    environment: [String: String],
    environmentInheritance: EnvironmentInheritance = .inherit,
    output: Output
  ) throws -> (Process, Drain) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    switch environmentInheritance {
    case .replace:
      process.environment = environment
    case .inherit:
      if !environment.isEmpty {
        process.environment = ProcessInfo.processInfo.environment
          .merging(environment) { _, new in new }
      }
    }

    // ALWAYS detached, with no way to ask for otherwise: a child that prompts would wait on
    // a terminal nobody is watching (see the header).
    process.standardInput = FileHandle.nullDevice

    switch output {
    case .discarded:
      process.standardOutput = FileHandle.nullDevice
      process.standardError = FileHandle.nullDevice
      return (process, Drain(pipe: nil))
    case .standardOutputOnly:
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = FileHandle.nullDevice
      return (process, Drain(pipe: pipe))
    case .merged:
      let pipe = Pipe()
      process.standardOutput = pipe
      process.standardError = pipe
      return (process, Drain(pipe: pipe))
    }
  }

  /// Absorbs a pipe as it fills.
  ///
  /// Two things here are load-bearing, and getting either wrong hangs the caller forever
  /// rather than failing:
  ///
  ///   1. **Our copy of the write end is closed once the child is running.** `Pipe` holds
  ///      both ends, and while this process holds a writable one the reader has a live
  ///      writer and can never see EOF: we would be waiting on ourselves. The child dup'd
  ///      its own descriptor during spawn, so closing ours does not affect it.
  ///   2. **EOF is detected in the readability handler, not by `readToEnd()`.** An empty
  ///      `availableData` IS the end-of-file signal. `readToEnd()` looks like the tidy way
  ///      to collect the remainder and is the trap: it blocks until every write end is
  ///      closed, which is the same condition, so it deadlocks in exactly the case it
  ///      looks like it handles.
  ///
  /// The handler runs on a queue Foundation owns while the caller reads the result on its
  /// own, so what it has captured sits behind a `Locked`.
  private final class Drain: Sendable {
    private let captured = Locked(Data())
    // swiftlint:disable:next dispatch_semaphore - raised by a handler on a queue Foundation owns
    private let reachedEOF = DispatchSemaphore(value: 0)
    private let pipe: Pipe?

    init(pipe: Pipe?) {
      self.pipe = pipe
      pipe?.fileHandleForReading.readabilityHandler = { [self] handle in
        let chunk = handle.availableData
        guard !chunk.isEmpty else {
          // Every writer is gone. Detach first so this cannot be re-entered, then
          // release anyone waiting in `finish`.
          handle.readabilityHandler = nil
          reachedEOF.signal()
          return
        }
        // CAPPED, so a child that spews cannot grow the parent's heap without limit. The TAIL
        // is kept rather than the head: every caller here reads output to diagnose a failure,
        // and a failure says what went wrong at the end.
        captured.withLock { buffer in
          buffer.append(chunk)
          if buffer.count > Subprocess.maximumCapturedBytes {
            buffer.removeFirst(buffer.count - Subprocess.maximumCapturedBytes)
          }
        }
      }
    }

    /// Drops our write end so the reader can reach EOF.
    ///
    /// Called immediately after `run()` succeeds, and only then: before the spawn there is
    /// nothing to close, and closing early would hand the child a dead descriptor.
    func didLaunch() {
      guard let pipe else { return }
      try? pipe.fileHandleForWriting.close()
    }

    /// Detaches and returns what has arrived, without waiting for more. On its own, for the
    /// spawn-failed path where there is nothing to wait for.
    @discardableResult
    func detach() -> Data {
      guard let pipe else { return Data() }
      pipe.fileHandleForReading.readabilityHandler = nil
      return captured.withLock { $0 }
    }

    /// Gives the pipe a moment to finish draining, then detaches, so output written just
    /// before the child died is not lost.
    ///
    /// The wait is BOUNDED: a grandchild holding the pipe open (a daemonizing tool, which
    /// `BBProxy` handles elsewhere and nothing here prevents) would otherwise reproduce the
    /// very hang this type exists to avoid, so it degrades to returning what we have. And it
    /// is OFF THE COOPERATIVE POOL, which is what this file's fourth header bullet promises:
    /// a `DispatchSemaphore.wait` here would be up to two seconds' stall of a thread the
    /// runtime expects back.
    func finish() async -> Data {
      guard pipe != nil else { return detach() }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        // A thread of ours to block, rather than one of the pool's. Short-lived: it ends as
        // soon as EOF arrives or the bound expires.
        let waiter = Thread { [reachedEOF] in
          _ = reachedEOF.wait(timeout: .now() + 2)
          continuation.resume()
        }
        waiter.stackSize = 64 * 1024
        waiter.start()
      }
      return detach()
    }
  }
}

extension Subprocess.Failure {
  package var code: String {
    switch self {
    case .launchFailed: "subprocess.launch_failed"
    case .timedOut: "subprocess.timed_out"
    }
  }

  package var domain: Subsystem { .subprocess }

  /// Not user-facing on its own. Every caller wraps this in an error of its own that can
  /// say what the command was FOR: "the tunnel binary could not be started" means
  /// something to a person; "/usr/bin/sntp exited 1" does not.
  package var title: String { "A command could not be run" }

  package var body: String {
    switch self {
    case .launchFailed(let executable, let reason):
      "\(executable) could not be started: \(reason)"
    case .timedOut(let executable, let seconds):
      "\(executable) did not finish within \(Int(seconds)) seconds and was stopped."
    }
  }
}
