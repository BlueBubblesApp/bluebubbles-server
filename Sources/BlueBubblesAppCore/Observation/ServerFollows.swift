//  ServerFollows
//  The loop behind every counted follow of a table the app's pages read for themselves.
//
//  Live state is followed, never polled (see this module's `CLAUDE.md`), and every follow is
//  a child model's: it runs on that model's own `OwnedTask`, and the model clears what it held
//  in the `detach` the attachment list runs, after `await`ing the task's `stop()`, because a
//  follow canceled while it is suspended in its seed or its apply still resumes, and the line
//  after the `await` is a write. `AppModel` holds no table of follows to forget an entry in.
//
//  A follow whose elements ARE the state is written out in its model, subscribe-then-seed,
//  because each one's seed and apply are its own. A follow that only COUNTS changes to a
//  table, for a page that reads the rows itself, is this loop, shared by `WebhooksModel` and
//  `TableVersionsModel`.

import Foundation
import Logging

/// Counts the elements of a table observation, and follows it again when it fails.
@MainActor
package enum TableChangeCounter {

  /// Returns when its task is canceled, when the observation ends without failing, or when
  /// `bump` answers false because whatever it counts for has gone.
  ///
  /// Only that something changed, never the rows: the page reads through its own
  /// `ScreenModel`, so a read that fails lands where the page can say so. Needs no seed: a
  /// GRDB observation's first element is the current state, so the counter moves once as soon
  /// as it attaches and the page reads from a standing start.
  ///
  /// - Parameters:
  ///   - name: what the warning names when the observation fails.
  ///   - interval: the most often the counter may move. The stream keeps only the newest
  ///     element, so whatever changed during the pause arrives as one move after it.
  package static func count<Element: Sendable>(
    named name: String,
    of subscribe: @MainActor () -> AsyncThrowingStream<Element, any Error>,
    atMostEvery interval: Duration? = nil,
    bump: @MainActor () -> Bool
  ) async {
    var failures = 0
    while !Task.isCancelled {
      do {
        for try await _ in subscribe() {
          failures = 0
          guard bump() else { return }
          if let interval { try await Task.sleep(for: interval) }
        }
        // The observation ended without failing: the server stopped observing.
        return
      } catch is CancellationError {
        return  // The owning model's `detach`.
      } catch {
        // The observation failed, which means the database did. The page reads when THIS
        // moves, so a follow that stopped here would freeze the page on what it last showed.
        // So: one move now, for the page to read and show what it finds, then follow again
        // after a pause that lengthens while it keeps failing.
        logger.warning(
          "A followed table stopped reporting changes; following it again",
          metadata: ["follow": .string(name), "error": .string("\(error)")])
        guard bump() else { return }
        failures += 1
        do {
          try await Task.sleep(for: .seconds(min(60, 5 * failures)))
        } catch {
          return
        }
      }
    }
  }

  private static let logger = Logger(label: "bluebubbles.app.follows")
}
