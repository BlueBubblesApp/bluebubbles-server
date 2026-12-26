//  TerminationSignals
//  SIGINT and SIGTERM, delivered to a handler instead of ending the process.
//
//  Both binaries need the same three steps, and each step has a failure that makes no
//  noise. SIG_IGN first: a `DispatchSourceSignal` only sees a signal whose default action
//  has been suppressed, and without it the default disposition kills the process before
//  the handler runs, so tunnels are never told to close. Then the sources must outlive the
//  wait: a released source stops delivering, SIG_IGN stays behind, and the process ignores
//  every later `kill` with nothing listening. And two signals in a row are normal (a
//  terminal sends SIGINT and a supervisor follows with SIGTERM), so a one-shot wait must
//  survive the second.
//
//  The app quits through `NSApplication.terminate` on every signal; the CLI waits for the
//  first through `StopRequests` and then shuts down. Those are the two shapes below. What each
//  does with the signal is its own business, including whether to log it: BBCore has no
//  logging stack.
//
//  **A second signal is not always the same request.** The pair above (SIGINT and a
//  supervisor's SIGTERM) arrives within moments and must not cut a shutdown short. An operator
//  pressing Ctrl-C again a second or more later, at a shutdown that looks hung, is insisting.
//  `StopRequests` tells the two apart by the gap between them. Ignoring every later signal
//  leaves `kill -9` as the only way out of a hung stop, and that loses the daemon sweep that
//  runs once the wait ends.

import Dispatch
import Foundation

/// `@unchecked` because a `DispatchSourceSignal` is not `Sendable`. The sources are set in
/// `init`, never written again, and only canceled in `deinit`.
package final class TerminationSignals: @unchecked Sendable {

  /// The signals handled. SIGHUP is deliberately absent: a headless server started from a
  /// terminal that is then closed should keep running.
  package static let handled: [Int32] = [SIGINT, SIGTERM]

  // Immutable after init; held only so the sources live as long as this object does.
  private let sources: [any DispatchSourceSignal]

  /// Starts delivering every handled signal to `handler`, on `queue`, for the life of the
  /// returned object. Keep it: releasing it stops delivery while the signals stay ignored.
  package init(queue: DispatchQueue = .main, handler: @escaping @Sendable (Int32) -> Void) {
    sources = Self.handled.map { value in
      signal(value, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: value, queue: queue)
      source.setEventHandler { handler(value) }
      source.resume()
      return source
    }
  }

  deinit {
    for source in sources { source.cancel() }
  }
}

/// The first stop signal, and whether the operator then insisted.
///
/// Holds the signal sources for its own lifetime, so keep it for as long as the process should
/// answer them.
package final class StopRequests: Sendable {

  /// How long after the first signal another one counts as insisting rather than as the
  /// second half of a pair. See the file comment.
  package static let insistenceGap: Duration = .seconds(1)

  private struct State: Sendable {
    var firstAt: ContinuousClock.Instant?
    var insisted = false
    var onInsistence: [@Sendable () -> Void] = []
  }

  private let firstSignal = OnceContinuation<Int32>()
  private let state = Locked(State())
  private let gap: Duration
  /// Held so the sources live as long as this does. Nil for a test, which delivers signals
  /// through `receive(_:at:)` instead. Set once, from the initializer.
  private let installed = Locked<TerminationSignals?>(nil)

  /// Starts answering SIGINT and SIGTERM, on `queue`.
  package convenience init(queue: DispatchQueue = .main) {
    self.init(gap: Self.insistenceGap)
    let signals = TerminationSignals(queue: queue) { [weak self] value in
      self?.receive(value, at: .now)
    }
    installed.withLock { $0 = signals }
  }

  /// No handlers installed and nothing ignored, so a test cannot change how the test process
  /// answers a real signal; `receive(_:at:)` stands in for the signal.
  init(gap: Duration) {
    self.gap = gap
  }

  func receive(_ value: Int32, at instant: ContinuousClock.Instant) {
    let actions = state.withLock { state -> [@Sendable () -> Void] in
      guard let firstAt = state.firstAt else {
        state.firstAt = instant
        return []
      }
      guard !state.insisted, firstAt.duration(to: instant) >= gap else { return [] }
      state.insisted = true
      defer { state.onInsistence = [] }
      return state.onInsistence
    }
    firstSignal.resume(returning: value)
    for action in actions { action() }
  }

  /// Suspends until the first signal arrives, and returns it. A canceled wait for a stop
  /// signal is a request to stop too, so it answers SIGTERM.
  package func first() async -> Int32 {
    let handle = firstSignal
    return await withTaskCancellationHandler {
      // `value()` throws only an error it was resumed with, and nothing here resumes one.
      (try? await handle.value()) ?? SIGTERM
    } onCancel: {
      handle.resume(returning: SIGTERM)
    }
  }

  /// Runs `action` when the operator insists, or at once if they already have.
  package func onInsistence(_ action: @escaping @Sendable () -> Void) {
    let runNow = state.withLock { state -> Bool in
      guard !state.insisted else { return true }
      state.onInsistence.append(action)
      return false
    }
    if runNow { action() }
  }
}
