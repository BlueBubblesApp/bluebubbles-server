//  SingleInstanceLock
//  One server per user account, enforced before anything is built.
//
//  Two instances do not fail cleanly; they CORRUPT each other, and the failure looks like a
//  bug somewhere else entirely. Observed while testing FaceTime: three copies were running,
//  and the two that lost the race for port 1234 stayed alive retrying, tearing down and
//  rebinding the Private API socket every few seconds. Each rebind disconnected the injected
//  helpers from the instance that HAD won the port, so the working server intermittently lost
//  the helper for no visible reason. The port conflict was reported; the socket damage was
//  not.
//
//  WHY flock AND NOT A PID FILE. A pid file records an intention; the lock records a fact.
//  The kernel releases an `flock` when the holder dies (including on SIGKILL, a panic, or a
//  yanked power cord) so there is no stale lock to clean up and no window where a crashed
//  server keeps its successor out. A pid file has to be validated against a live process,
//  which races: the pid may have been recycled by something unrelated. The pid is still
//  WRITTEN here, but only so the error message can name the process; it is never the lock.
//
//  Scope is the user account, not the machine. Two macOS users each running their own server
//  have separate home directories and therefore separate locks, which is the supported setup
//  the port-conflict message already refers to.

import BBInterfaces
import BBPrivateAPIContract
import Darwin
import Foundation
import Logging
import os

package enum SingleInstanceLock {

  private static let logger = Logger(label: "bluebubbles.lifecycle.lock")

  /// The open descriptor, held for the life of the process.
  ///
  /// Never closed on purpose: closing releases the lock, so this deliberately leaks. The
  /// kernel reclaims it at exit, which is exactly the release semantics wanted.
  private static let descriptor = OSAllocatedUnfairLock<Int32>(initialState: -1)

  /// Deliberately NOT under `ApplicationSupport.directory`, and so not moved by
  /// `BB_SUPPORT_DIRECTORY`. That override redirects FILES; what two servers fight over is
  /// the port and the Private API sockets in Messages' and FaceTime's containers, and neither
  /// moves with it. A redirected run beside the real server would take the same helpers off
  /// it, so it has to meet the same lock.
  package static var defaultPath: String {
    SocketLocation.supportDirectory + "/bluebubbles-server.lock"
  }

  /// Another instance already holds the lock.
  package struct AlreadyRunning: LocalizedError {
    package let existingPID: pid_t?
    package let path: String

    package var errorDescription: String? {
      let who = existingPID.map { "process \($0)" } ?? "another process"
      return """
        BlueBubbles Server is already running (\(who)).

        Running two copies does not just fail on the port; they fight over the \
        Private API socket, which disconnects the helpers from whichever copy is \
        actually serving requests. Stop the running server before starting another.

        Lock: \(path)
        """
    }
  }

  /// Takes the lock, or throws `AlreadyRunning`.
  ///
  /// Call before building the server: the point is to fail before touching the port, the
  /// socket, or the database, none of which tolerate a second writer.
  @discardableResult
  package static func acquire(path: String = SingleInstanceLock.defaultPath) throws -> Int32 {
    // Idempotent. The GUI app can stop and restart the server inside ONE process, and an
    // flock is tied to the open file description rather than the process, so a second
    // open+flock from the same process is refused just like a stranger's would be, and
    // restarting would fail with an error naming our own pid.
    if let held = descriptor.withLock({ $0 >= 0 ? $0 : nil }) { return held }

    try FileManager.default.createDirectory(
      atPath: (path as NSString).deletingLastPathComponent,
      withIntermediateDirectories: true
    )

    let fd = open(path, O_RDWR | O_CREAT, 0o644)
    guard fd >= 0 else {
      throw NSError(
        domain: NSPOSIXErrorDomain, code: Int(errno),
        userInfo: [
          NSLocalizedDescriptionKey:
            "Could not open the single-instance lock at \(path): "
            + String(cString: strerror(errno))
        ]
      )
    }

    if flock(fd, LOCK_EX | LOCK_NB) != 0 {
      let failure = errno
      // Read the holder's pid for the message. Best effort: the lock is the authority,
      // and a missing or unreadable pid must not turn a clean refusal into a crash.
      let existing = (try? String(contentsOfFile: path, encoding: .utf8))
        .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
      close(fd)
      guard failure == EWOULDBLOCK else {
        throw NSError(
          domain: NSPOSIXErrorDomain, code: Int(failure),
          userInfo: [
            NSLocalizedDescriptionKey:
              "Could not take the single-instance lock at \(path): "
              + String(cString: strerror(failure))
          ]
        )
      }
      throw AlreadyRunning(existingPID: existing, path: path)
    }

    // CLOSE-ON-EXEC, and this is what makes `POST /server/restart/hard` survivable.
    //
    // `ServerLifecycle` replaces the process image with `execv`. A file lock is held per open
    // file DESCRIPTION, and an inherited description keeps its lock across an exec, so
    // without this the replacement image inherits a descriptor that still holds `LOCK_EX`
    // while its own `descriptor` static resets to -1 and `acquire()` opens a fresh one. The
    // new fd is then refused by the lock the old one is still holding, and the server exits
    // with "already running", naming its own pid. Reproduced outside this codebase: a process
    // that flocks a file and re-executes itself without this flag is denied re-acquisition
    // with EWOULDBLOCK.
    //
    // Belt and braces with the explicit `release()` before the exec: this covers any other
    // path that might exec, including one nobody has written yet.
    if fcntl(fd, F_SETFD, FD_CLOEXEC) == -1 {
      logger.warning(
        "Could not set close-on-exec on the single-instance lock; a hard restart may refuse to re-acquire it",
        metadata: ["errno": .stringConvertible(errno)])
    }

    // Ours. Record the pid so a future refusal can name us.
    ftruncate(fd, 0)
    let pid = "\(getpid())"
    _ = pid.withCString { write(fd, $0, strlen($0)) }

    descriptor.withLock { $0 = fd }
    return fd
  }

  /// Releases the lock.
  ///
  /// Two callers: tests, which take and drop it repeatedly in one process, and the hard
  /// restart, which must not carry the lock into the image that replaces it. Ordinary exit
  /// still relies on the process ending.
  package static func release() {
    descriptor.withLock { fd in
      guard fd >= 0 else { return }
      flock(fd, LOCK_UN)
      close(fd)
      fd = -1
    }
  }
}
