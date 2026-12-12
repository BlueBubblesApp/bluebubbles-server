//  LogsModel
//  The server's log, followed from the file sink while the Logs page is showing.
//
//  Followed rather than re-read on a timer: `FileSink.follow(tail:)` hands back the last
//  lines and a stream of every line after them, taken in one turn of the writer's queue so
//  nothing falls between. This model holds the tail so the Logs page renders what is already
//  there the moment it opens, and so opening it costs no subscription of its own.
//
//  Only while the page is showing, which `AppModel` says through `setShowing` as its
//  `selection` moves. Following for the life of the server meant, on a headless install, a
//  main-actor task resumption per log line into a window that had never been opened. The
//  2,000 retained lines are bounded and small; the wakeups were the cost. Nothing is lost by
//  not having followed: the tail is read back from the sink, so showing the page seeds it
//  exactly as it would have been. And on the model rather than a `.task` on the page: a view
//  that subscribes on its own is the shape this app does not use, and the one that produced
//  reference-counted subscriptions a scrolled-away row could cancel for the row still on
//  screen.
//
//  **A followed line reaches `lines` at most one `publishInterval` after it arrived, and
//  `lines` moves at most once per interval.** Every publication costs the page a full
//  re-filter of the tail and a text-view update, so a server logging twenty lines a second
//  must not cost twenty of them. The rule is a throttle, leading and trailing: a line arriving
//  when no window is open lands at once and opens one; lines arriving inside a window land
//  together at its end, which opens the next; a window that saw nothing closes. It is not a
//  debounce, which waits for a pause of that length: on a server that never pauses for that
//  long, a debounced page never moves. The windows are a `DrainLane` on the main actor, whose
//  clock a test drives.

import BBCore
import BBDiagnostics
import Foundation
import Logging
import Observation

@Observable
@MainActor
package final class LogsModel {

  /// How much of the log the page shows. Bounded so a server that has run for a month does
  /// not hold a month of lines in the window.
  package static let linesKept = 2000

  /// The most often `lines` moves while lines keep arriving, and the longest a line waits to
  /// reach it: about eight publications a second, a lateness nobody reading a log can see.
  package static let publishInterval: Duration = .milliseconds(120)

  /// The tail of the server's log, as last published. Empty when there is no server. Kept
  /// while the page is not showing, for the next visit.
  package private(set) var lines: [LogLine] = []
  /// Moves on every publication. The line count stops moving once the tail is at its cap, so
  /// it cannot be what a view keys its derived state on.
  package private(set) var version: UInt64 = 0
  /// Where that log is on disk, for Reveal in Finder. Nil when there is no server.
  package private(set) var fileURL: URL?

  /// The sink itself, for Clear. Nil when there is no server.
  @ObservationIgnored private var sink: FileSink?
  /// Lines followed since the last publication. Not observed, so a line landing here
  /// invalidates nothing. Bounded like the tail, because a burst inside one window can be
  /// longer than the tail it is about to replace.
  @ObservationIgnored private var arrived: [LogLine] = []
  private let tail = OwnedTask()
  /// The publication window: draining exactly while one is open. See the file header.
  private let publication: DrainLane

  /// - Parameter clock: what a publication window waits on. A test passes one it drives.
  package init(clock: any Clock<Duration> = ContinuousClock()) {
    publication = DrainLane(clock: clock)
  }

  /// Remembers the sink, and follows it if the page is already showing.
  package func attach(_ sink: FileSink, isShowing: Bool) {
    fileURL = sink.location
    self.sink = sink
    setShowing(isShowing)
  }

  /// Stops following and drops the tail, the file and the sink.
  package func detach() async {
    await tail.stop()
    await publication.stop()
    arrived = []
    lines = []
    version &+= 1
    fileURL = nil
    sink = nil
  }

  /// Follows the sink while the page is showing, and stops when it is not.
  package func setShowing(_ isShowing: Bool) {
    guard let sink, isShowing else {
      tail.cancel()
      return
    }
    guard !tail.isRunning else { return }
    startFollowing(sink)
  }

  /// Not a subscribe and a separate seed read: the tail and the stream arrive together from
  /// one call on the writer's queue, so there is nothing to order between them.
  private func startFollowing(_ sink: FileSink) {
    tail.run { @MainActor [weak self] in
      // Both halves arrive as `LogLine`, level included: the historical tail read back from
      // the file, and every line after it carrying the level the handler logged it at. The
      // page filters on that field and never reads the text to decide what a line is.
      let (history, updates) = sink.follow(tail: Self.linesKept)
      self?.seed(history)
      for await line in updates {
        guard let model = self else { return }
        model.receive(line)
      }
    }
  }

  /// The tail as the sink holds it, published at once. It already holds every line that was
  /// waiting for a window, so those are dropped rather than published twice.
  private func seed(_ history: [LogLine]) {
    arrived = []
    lines = history
    version &+= 1
  }

  /// One followed line: published now if no window is open, otherwise at the end of the one
  /// that is.
  package func receive(_ line: LogLine) {
    arrived.append(line)
    if arrived.count > Self.linesKept {
      arrived.removeFirst(arrived.count - Self.linesKept)
    }
    guard !publication.isDraining else { return }
    publishArrived()
  }

  /// Moves what has arrived into `lines` and opens a window, so the next publication waits
  /// for its end. Also each window's own pass, where nothing having arrived closes it.
  private func publishArrived() {
    guard !arrived.isEmpty else { return }
    lines.append(contentsOf: arrived)
    arrived.removeAll(keepingCapacity: true)
    if lines.count > Self.linesKept {
      lines.removeFirst(lines.count - Self.linesKept)
    }
    // A counter the viewer can key its filtering on. `lines.count` cannot serve: once the
    // tail is at its cap every append also drops one from the front, so the count stops
    // moving and a view keyed on it would freeze at 2,000 lines.
    version &+= 1
    // Marked from inside a window's own pass, this is picked up by the same drainer as one
    // more wait, which is what makes the windows back to back while lines keep arriving. The
    // pass runs on the main actor already; the compiler does not count an `isolated
    // MainActor` parameter as `@MainActor`, so the call is awaited.
    publication.markDirty(on: MainActor.shared, after: Self.publishInterval) { [weak self] _ in
      await self?.publishArrived()
    }
  }

  /// Whether a publication window is open, for a test to wait on.
  package var isHoldingLines: Bool { publication.isDraining }

  /// Empties the log file, its rotated copies and the tail on screen.
  ///
  /// The sink's `clear()` is a barrier on the writer's queue, so nothing written before
  /// this call survives it and the page's tail is reset in the same breath. The line
  /// logged afterwards is the first in the fresh file, so a support log that starts there
  /// says why it starts there.
  package func clear() {
    guard let sink else { return }
    sink.clear()
    arrived = []
    lines = []
    version &+= 1
    Logger(label: "bluebubbles.app").info("Log cleared from the Logs page")
  }
}
