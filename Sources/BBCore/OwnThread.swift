//  OwnThread
//  Synchronous work that holds its thread for seconds, run on a thread of its own.
//
//  The cooperative pool has one thread per core. A synchronous call that runs for seconds on
//  it (a framework enumeration, a blocking XPC round trip) holds one of those threads the
//  whole time, and on a two-core Mac that is half of everything the server can do at once:
//  HTTP handlers, service starts and socket heartbeats all queue behind it. A whole
//  address-book index pass is such a call, and takes tens of seconds on a slow disk.
//
//  This waits for the work to FINISH, cancellation included. A canceled caller sets the
//  flag the body is handed and goes on waiting, because the body is what owns the clean-up
//  (discarding a half-built rebuild, say), and a caller that returned first would leave it
//  running unseen. So the body has to check the flag at whatever granularity it can stop
//  at. Work that cannot be interrupted at all, such as one blocked XPC call, wants the
//  opposite trade, and `LaunchAtLogin` makes it for itself.

import Foundation

/// Runs `body` on a newly started thread and returns what it returns.
///
/// - Parameter body: handed a check that turns true once the calling task is canceled. It
///   should stop soon after, by throwing `CancellationError` or returning what it has.
/// - Throws: whatever `body` throws.
package func onOwnThread<T: Sendable>(
  _ body: @escaping @Sendable (_ isCanceled: @escaping @Sendable () -> Bool) throws -> T
) async throws -> T {
  let canceled = Locked(false)
  let answer = OnceContinuation<T>()
  Thread {
    answer.resume(with: Result { try body { canceled.value } })
  }.start()
  return try await withTaskCancellationHandler {
    try await answer.value()
  } onCancel: {
    canceled.withLock { $0 = true }
  }
}
