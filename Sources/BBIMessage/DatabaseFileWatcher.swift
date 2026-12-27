//  DatabaseFileWatcher
//  kqueue vnode notifications on chat.db and its WAL sidecar, through `DispatchSource`.
//
//  Its own file so the primary signal is read apart from the detector that consumes it
//  (`ChangeDetector.swift`), which also runs the `PRAGMA data_version` backup and decides
//  what a wake means. This class only arms descriptors and calls back; it reads no rows.

import Dispatch
import Foundation
import Logging

import struct os.OSAllocatedUnfairLock

/// Watches chat.db and its WAL sidecar.
///
/// The WAL is the one that matters: SQLite in WAL mode appends there and only checkpoints
/// into the main file periodically, so a watcher looking only at `chat.db` sees activity in
/// bursts minutes late. Watching both is what makes delivery feel immediate.
///
/// `-shm` is deliberately not watched. SQLite writes it through `mmap`, and stores into a
/// mapping raise no vnode events, so a source on it never fires.
package final class DatabaseFileWatcher: Sendable {

  private let paths: [String]
  private let queue = DispatchQueue(label: "bluebubbles.chatdb-watch")
  private let onChange: @Sendable () -> Void
  private let logger: Logger
  private struct WatcherState {
    var sources: [String: any DispatchSourceFileSystemObject] = [:]
    var stopped = false
  }

  /// Path -> its armed source and lifecycle flag. Guarded because arming happens from the
  /// owner and, after a rename, from the watch queue.
  private let state = OSAllocatedUnfairLock<WatcherState>(initialState: WatcherState())

  package init(
    databasePath: String,
    onChange: @escaping @Sendable () -> Void,
    logger: Logger = Logger(label: "bluebubbles.chatdb-watch")
  ) {
    self.paths = [databasePath, databasePath + "-wal"]
    self.onChange = onChange
    self.logger = logger
  }

  /// The paths with a live source, in declaration order.
  package var watchedPaths: [String] {
    state.withLockUnchecked { state in paths.filter { state.sources[$0] != nil } }
  }

  package func start() {
    state.withLockUnchecked { $0.stopped = false }
    armMissing()
  }

  /// Arms every path that exists and is not yet watched.
  ///
  /// A missing sidecar at startup is normal: the WAL exists only while a writer holds it,
  /// so `start()` skips it without error, and this is how it gets picked up later. The
  /// detector calls it on every backup pass; a file that appears is watched within one.
  package func armMissing() {
    for path in paths where !isWatching(path) { arm(path) }
  }

  private func isWatching(_ path: String) -> Bool {
    state.withLockUnchecked { $0.sources[path] != nil }
  }

  private func arm(_ path: String) {
    guard !state.withLockUnchecked({ $0.stopped }) else { return }
    let descriptor = open(path, O_EVTONLY)
    guard descriptor >= 0 else { return }

    let source = DispatchSource.makeFileSystemObjectSource(
      fileDescriptor: descriptor,
      // .delete and .rename matter because a descriptor follows the vnode, not the
      // name: if the file is replaced, the source keeps watching the old, unlinked one
      // and silently goes deaf. Re-arm by name instead.
      eventMask: [.write, .extend, .delete, .rename, .link],
      queue: queue
    )

    source.setEventHandler { [weak self] in
      guard let self else { return }
      let flags = source.data
      if flags.contains(.delete) || flags.contains(.rename) {
        self.logger.debug(
          "chat.db file was replaced; re-arming the watcher",
          metadata: ["path": .string(path)])
        self.disarm(path)
        // Not inline: the replacement may not exist yet. If it still does not after the
        // delay, the next backup pass arms it.
        self.queue.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self] in
          self?.arm(path)
        }
      }
      self.onChange()
    }
    source.setCancelHandler { close(descriptor) }

    let outcome = state.withLockUnchecked {
      state -> (installed: Bool, replaced: (any DispatchSourceFileSystemObject)?) in
      guard !state.stopped else { return (false, nil) }
      let previous = state.sources[path]
      state.sources[path] = source
      return (true, previous)
    }
    guard outcome.installed else {
      // Stopped while opening the descriptor: cancel immediately so its cancel handler
      // closes `descriptor` without leaking an FD.
      source.cancel()
      source.resume()
      return
    }
    outcome.replaced?.cancel()
    source.resume()
  }

  private func disarm(_ path: String) {
    let source = state.withLockUnchecked { $0.sources.removeValue(forKey: path) }
    source?.cancel()
  }

  package func stop() {
    let all = state.withLockUnchecked { state -> [any DispatchSourceFileSystemObject] in
      state.stopped = true
      let values = Array(state.sources.values)
      state.sources.removeAll()
      return values
    }
    for source in all { source.cancel() }
  }

  deinit { stop() }
}
