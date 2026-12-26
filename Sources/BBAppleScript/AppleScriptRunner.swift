//  AppleScriptRunner
//  Compiled AppleScript with typed parameters.
//
//  Why compiled scripts with parameters
//  ------------------------------------
//  Shelling out to `osascript` with the message text interpolated into the source forces
//  escaping for TWO layers at once (the shell and the AppleScript parser) and every send
//  then re-parses the script, spawns a process, and depends on that escaping being exactly
//  right for arbitrary user text. A quote in a message is a broken send at best.
//
//  Here the script is compiled ONCE and values are passed as Apple Event parameters to a
//  handler. There is no string interpolation, so there is no escaping layer and no injection
//  surface: a message containing quotes, backslashes or newlines is just a string parameter.
//
//  Threading: this runs on the MAIN thread, and it has to
//  ---------------------------------------------------
//  `NSAppleScript` is not thread-safe, but that is the smaller half. AppleScript's remote
//  send does not wait on the Foundation run loop: a stack sample of a hung call shows it
//  inside the Carbon event loop:
//
//      UASRemoteSend -> InternalComponentActive -> AEDefaultActiveProc
//        -> WNEInternal -> GetNextEventMatchingMask -> RunCurrentEventLoopInMode -> mach_msg
//
//  That reply is delivered through the process's main event loop. Executing on a private
//  run-loop thread compiles, looks reasonable, and blocks forever.
//
//  So work is posted to the main thread with `waitUntilDone: false` and bridged back with
//  `awaitContinuation`, under a deadline every caller states. Three consequences worth
//  stating plainly:
//
//    - **The caller suspends, it does not block.** Blocking with `waitUntilDone: true` from
//      an async context parks a Swift-concurrency cooperative thread for the whole send:
//      seconds, on a real one, and deadlocks outright under a parallel test runner.
//    - **The caller is answered in time, whatever Messages does.** A target that never
//      replies would otherwise hold the request open forever. The deadline ends the wait,
//      not the script: see `AppleScriptRunner.run`.
//    - **The host must pump a main run loop.** An AppKit/SwiftUI app does this by definition.
//      A plain executable must run one itself; see Tools/send-probe, the end-to-end check.
//      The `swift test` host runs what is posted here as well, so a test that reaches a real
//      runner puts a real send through Messages: hand it a stub `AppleScriptRunning`.
//
//  See `docs/agents/imessage.md`.

import BBCore
import Carbon
import Foundation
import Logging

package enum AppleScriptError: BBError, Equatable {
  case compilationFailed(message: String)
  /// The script ran and raised. `number` is the AppleScript error number, which is the part
  /// worth branching on: -1743 is "not permitted", -600 is "application isn't running".
  case executionFailed(number: Int, message: String)
  /// Automation permission for the target application has not been granted.
  case notPermitted(target: String)
  case targetNotRunning(target: String)
  /// No answer in time: the runner's deadline passed, or AppleScript's own Apple Event
  /// timeout did (-1712).
  ///
  /// **Not a failure to act.** The event may have been delivered and carried out, with only
  /// the reply missing, so a caller must not treat this as "nothing happened" and try again:
  /// for a send, trying again is a second message.
  case timedOut(target: String)

  /// AppleScript error numbers that mean something specific enough to act on.
  static func mapped(number: Int, message: String, target: String) -> AppleScriptError {
    switch number {
    case -1743, -10004: .notPermitted(target: target)
    case -600, -609: .targetNotRunning(target: target)
    case -1712: .timedOut(target: target)
    default: .executionFailed(number: number, message: message)
    }
  }
}

/// A value that can cross into AppleScript as a handler parameter.
public enum AppleScriptValue: Sendable, Equatable {
  case string(String)
  case integer(Int)
  case boolean(Bool)
  /// A filesystem path, delivered as an alias-resolvable POSIX path string. The script side
  /// applies `as POSIX file`, because doing so here would fail for a file that does not
  /// exist yet.
  case path(String)
  case list([AppleScriptValue])

  var descriptor: NSAppleEventDescriptor {
    switch self {
    case .string(let value), .path(let value):
      NSAppleEventDescriptor(string: value)
    case .integer(let value):
      NSAppleEventDescriptor(int32: Int32(clamping: value))
    case .boolean(let value):
      NSAppleEventDescriptor(boolean: value)
    case .list(let values):
      {
        let list = NSAppleEventDescriptor.list()
        // AppleEvent lists are 1-indexed, and `insert(at: 0)` appends.
        for value in values { list.insert(value.descriptor, at: 0) }
        return list
      }()
    }
  }
}

// MARK: - The execution thread

/// What one execution needs. Sendable so it can cross to the main thread.
struct ScriptRequest: Sendable {
  let key: String
  let source: String
  let handler: String
  let arguments: [AppleScriptValue]
  let target: String
}

/// The main thread's script runner, owning every compiled script.
///
/// `@unchecked Sendable`: all mutable state is touched only on the main thread, which is the
/// invariant this type exists to provide. The compiler cannot see that, so it is asserted
/// here and kept honest by making the type private and never handing out an `NSAppleScript`.
///
/// Two things about the threading are load-bearing, and both were learned the hard way:
///
/// 1. **The main thread, scheduled via `perform(_:on:with:waitUntilDone:)`.** See the file
///    header for why no other thread will do.
///    `NSAppleScript` is not thread-safe, and `executeAppleEvent` pumps a run loop while it
///    waits for the target application's reply. Hand-rolling this with `CFRunLoopPerformBlock`
///    deadlocks when the block is posted in a mode the loop is not running.
///
/// 2. **Never `waitUntilDone: true` from an async caller.** That blocks the calling thread,
///    and when the caller is a Swift concurrency task the blocked thread belongs to the
///    cooperative pool. A real send holds it for a second or more; under a parallel test
///    runner it deadlocked outright. Completion is delivered by callback and bridged with
///    `awaitContinuation`, so the caller suspends instead of blocking.
///
/// `@unchecked` because its one `var`, `compiled`, is touched only on the main thread, inside
/// `invoke(_:)`, which `perform(_:on:with:waitUntilDone:)` puts there.
private final class ScriptExecutor: NSObject, @unchecked Sendable {

  static let shared = ScriptExecutor()

  /// Touched only on the main thread.
  ///
  /// Read and written through `cachedScript`/`cache`: never handed to a callee as
  /// `inout`. See `invoke(_:)`.
  private var compiled: [String: NSAppleScript] = [:]
  /// Per-key FIFO queues, touched only on the main thread. `NSAppleScript` pumps a nested run
  /// loop during `executeAppleEvent` (including `delay 1` on attachments), so serializing per
  /// compiled script key prevents a second call from re-entering the same `NSAppleScript`
  /// instance while allowing unrelated scripts to run without blocking behind a timed-out one.
  private var pendingByKey: [String: [WorkBox]] = [:]
  private var inFlightKeys: Set<String> = []

  private override init() { super.init() }

  /// Runs a request on the script thread and calls back when it finishes. Never blocks the
  /// caller.
  func execute(
    _ request: ScriptRequest,
    completion: @escaping @Sendable (Result<String?, AppleScriptError>) -> Void
  ) {
    let box = WorkBox(request: request, completion: completion)
    perform(#selector(invoke(_:)), on: .main, with: box, waitUntilDone: false)
  }

  /// Enqueues `box` on the main thread and drains queued requests for the same script key
  /// strictly one at a time.
  ///
  /// `NSAppleScript.executeAppleEvent` pumps a nested run loop while waiting for Messages to
  /// reply (and during `delay 1` on attachment sends). If another `invoke(_:)` for the same
  /// key is delivered inside that nested loop, it appends to `pendingByKey[key]` and returns
  /// immediately rather than re-entering the same compiled `NSAppleScript` instance.
  @objc private func invoke(_ box: WorkBox) {
    MainActor.assumeIsolated {
      let key = box.request.key
      pendingByKey[key, default: []].append(box)
      guard inFlightKeys.insert(key).inserted else { return }
      defer {
        inFlightKeys.remove(key)
        if pendingByKey[key]?.isEmpty == true { pendingByKey.removeValue(forKey: key) }
      }
      while var queue = pendingByKey[key], !queue.isEmpty {
        let next = queue.removeFirst()
        pendingByKey[key] = queue
        let result = AppleScriptRunner.execute(
          next.request,
          cachedScript: { [weak self] key in self?.compiled[key] },
          store: { [weak self] key, script in self?.compiled[key] = script }
        )
        next.completion(result)
      }
    }
  }

  private final class WorkBox: NSObject, Sendable {
    let request: ScriptRequest
    let completion: @Sendable (Result<String?, AppleScriptError>) -> Void
    init(
      request: ScriptRequest,
      completion: @escaping @Sendable (Result<String?, AppleScriptError>) -> Void
    ) {
      self.request = request
      self.completion = completion
    }
  }
}

// MARK: - Public interface

/// Compiles scripts once and runs their handlers.
/// The AppleScript boundary.
///
/// A protocol for the same reason `ProcessRunning`, `PermissionProbing`, `HTTPTransport`,
/// `AlertStoring` and `AccessControlPersistence` are: it is where this server stops and
/// something outside it begins.
///
/// With a concrete runner the only paths a test could reach would be the validations that
/// run BEFORE the script does. What a `-1743` becomes, whether a failure is worth retrying
/// under a different spelling of the chat GUID, and what a caller is told when no spelling
/// works are the paths a user actually meets.
public protocol AppleScriptRunning: Sendable {
  /// - Parameter timeout: Required, for the reason `Subprocess.run`'s is: a script with no
  ///   deadline waits as long as the target application takes to answer, which is forever
  ///   for one that has hung. Past it the call throws `AppleScriptError.timedOut`.
  func run(
    key: String,
    source: String,
    handler: String,
    arguments: [AppleScriptValue],
    target: String,
    timeout: Duration
  ) async throws -> String?
}

extension AppleScriptRunner: AppleScriptRunning {}

public actor AppleScriptRunner {

  private let logger: Logger

  public init(logger: Logger = Logger(label: "bluebubbles.applescript")) {
    self.logger = logger
  }

  /// Compiles a script if it is not already compiled, then calls one of its handlers.
  ///
  /// - Parameters:
  ///   - key: Cache key. Compilation is the expensive part, so it happens once per key.
  ///   - source: The script source. Contains handlers only: never interpolated values.
  ///   - handler: The handler to call. AppleScript lowercases handler names internally.
  ///   - arguments: Positional parameters, passed as Apple Event descriptors.
  ///   - target: Named only for error reporting, so "not permitted" says what it wanted.
  ///   - timeout: How long to wait for the script to finish. No default; see
  ///     `AppleScriptRunning`.
  ///
  /// The deadline ends the WAIT, not the script. A script already running on the main
  /// thread cannot be interrupted from outside, and is left to finish (AppleScript's own
  /// Apple Event timeout bounds each event it sends) with its result discarded. What the
  /// deadline guarantees is that the caller, usually a request, is answered.
  @discardableResult
  public func run(
    key: String,
    source: String,
    handler: String,
    arguments: [AppleScriptValue] = [],
    target: String = "Messages",
    timeout: Duration
  ) async throws -> String? {
    let request = ScriptRequest(
      key: key, source: source, handler: handler, arguments: arguments, target: target
    )
    let started = ContinuousClock.now
    let outcome: Result<String?, AppleScriptError>
    do {
      outcome = try await awaitContinuation(
        timeout: timeout,
        timeoutError: { AppleScriptError.timedOut(target: target) },
        register: { handle in
          // A completion after the deadline finds the handle already resolved and is
          // dropped: `OnceContinuation` delivers only the first answer.
          ScriptExecutor.shared.execute(request) { _ = handle.resume(returning: $0) }
        },
        abandon: { _ in }
      )
    } catch let error as AppleScriptError {
      outcome = .failure(error)
    }
    let elapsed = ContinuousClock.now - started

    // The handler and the time, never `arguments`: they carry the message text and the
    // attachment path.
    switch outcome {
    case .success(let value):
      logger.debug(
        "AppleScript completed",
        metadata: [
          "handler": .string(handler),
          "ms": .stringConvertible(elapsed.milliseconds),
        ])
      return value
    case .failure(let error):
      logger.debug(
        "AppleScript failed",
        metadata: [
          "handler": .string(handler),
          "ms": .stringConvertible(elapsed.milliseconds),
          "error": .string(Redaction.identifiers(in: String(describing: error))),
        ])
      throw error
    }
  }

  /// Compiles if needed and runs the handler, on the main thread.
  ///
  /// `@MainActor` so the compiler refuses any other thread. Two threads using `NSAppleScript`
  /// at once do not crash: a call occasionally answers -1708 (no such handler) or -1751 for a
  /// handler its script does have, which reads as a script bug. Repeated calls from the
  /// main thread alone never do.
  ///
  /// - Parameters:
  ///   - cachedScript: Looks up an already-compiled script. A closure rather than an
  ///     `inout` dictionary so the caller's access ENDS before the script runs; see
  ///     `ScriptExecutor.invoke(_:)` for why holding it across execution crashes.
  ///   - store: Records a newly compiled script, in an equally short access.
  @MainActor
  static func execute(
    _ request: ScriptRequest,
    cachedScript: (String) -> NSAppleScript?,
    store: (String, NSAppleScript) -> Void
  ) -> Result<String?, AppleScriptError> {
    let (key, source, handler) = (request.key, request.source, request.handler)
    let (arguments, target) = (request.arguments, request.target)
    var errorInfo: NSDictionary?

    let script: NSAppleScript
    if let existing = cachedScript(key) {
      script = existing
    } else {
      guard let created = NSAppleScript(source: source) else {
        return .failure(.compilationFailed(message: "NSAppleScript refused the source"))
      }
      guard created.compileAndReturnError(&errorInfo) else {
        return .failure(.compilationFailed(message: Self.message(from: errorInfo)))
      }
      // Stored BEFORE the run, so a re-entrant invocation of the same script reuses
      // this compilation rather than compiling a second copy.
      store(key, created)
      script = created
    }

    // Address the event at ourselves: the handler lives in OUR script, and it is the
    // `tell application "Messages"` inside it that crosses the process boundary.
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
    guard
      let selfTarget = NSAppleEventDescriptor(
        descriptorType: typeProcessSerialNumber,
        bytes: &psn,
        length: MemoryLayout<ProcessSerialNumber>.size
      )
    else {
      return .failure(.executionFailed(number: 0, message: "could not address the current process"))
    }

    let event = NSAppleEventDescriptor(
      eventClass: AEEventClass(kASAppleScriptSuite),
      eventID: AEEventID(kASSubroutineEvent),
      targetDescriptor: selfTarget,
      returnID: AEReturnID(kAutoGenerateReturnID),
      transactionID: AETransactionID(kAnyTransactionID)
    )
    event.setParam(
      NSAppleEventDescriptor(string: handler), forKeyword: AEKeyword(keyASSubroutineName)
    )
    if !arguments.isEmpty {
      event.setParam(
        AppleScriptValue.list(arguments).descriptor, forKeyword: AEKeyword(keyDirectObject)
      )
    }

    let result = script.executeAppleEvent(event, error: &errorInfo)
    if let errorInfo {
      let number = (errorInfo[NSAppleScript.errorNumber] as? Int) ?? 0
      return .failure(
        .mapped(number: number, message: Self.message(from: errorInfo), target: target)
      )
    }
    return .success(result.stringValue)
  }

  private static func message(from info: NSDictionary?) -> String {
    (info?[NSAppleScript.errorMessage] as? String) ?? "unknown AppleScript error"
  }
}

extension AppleScriptError {
  package var code: String {
    switch self {
    case .compilationFailed: "applescript.compilation_failed"
    case .executionFailed: "applescript.execution_failed"
    case .notPermitted: "applescript.not_permitted"
    case .targetNotRunning: "applescript.target_not_running"
    case .timedOut: "applescript.timed_out"
    }
  }

  package var domain: Subsystem { .messaging }

  package var title: String { "An AppleScript could not run" }

  package var body: String {
    switch self {
    case .compilationFailed(let message): message
    case .executionFailed(let number, let message): "\(message) (error \(number))"
    case .notPermitted(let target):
      "This server is not permitted to control \(target). Grant it under Privacy & Security → Automation."
    case .targetNotRunning(let target): "\(target) is not running."
    case .timedOut(let target):
      "\(target) did not answer in time. What was asked of it may still have been done."
    }
  }
}
