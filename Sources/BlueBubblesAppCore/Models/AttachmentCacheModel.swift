//  AttachmentCacheModel
//  The converted-attachment cache's size, and emptying it, for the Advanced tab.
//
//  The server keeps the cache inside a budget on its own (`AttachmentConversion.sweep`), so
//  this is for somebody reclaiming disk space now, or checking what the cache costs. Every
//  entry is a conversion of an attachment still on disk, so clearing costs the next download
//  a re-encode and nothing else: one click, no confirmation, by the rule for undoing the
//  server's own bookkeeping.

import BBCore
import Foundation
import Observation

@MainActor
@Observable
package final class AttachmentCacheModel {

  /// What the cache holds, or what a clear removed.
  package struct Usage: Sendable, Equatable {
    package var files: Int
    package var bytes: Int
    package init(files: Int, bytes: Int) {
      self.files = files
      self.bytes = bytes
    }

    /// "12 files, 3.4 MB", or "Empty".
    package var summary: String {
      files == 0
        ? "Empty"
        : "\(files.counted("file")), "
          + ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
  }

  package struct Doors: Sendable {
    /// Throws `ServerNotRunning` with no server.
    package var usage: @MainActor @Sendable () async throws -> Usage
    package var clear: @MainActor @Sendable () async throws -> Usage
    package init(
      usage: @escaping @MainActor @Sendable () async throws -> Usage,
      clear: @escaping @MainActor @Sendable () async throws -> Usage
    ) {
      self.usage = usage
      self.clear = clear
    }
  }

  package let screen: ScreenModel<Usage>
  /// What the last clear removed.
  package private(set) var status: ActionOutcome?

  private let doors: Doors

  package init(doors: Doors) {
    self.doors = doors
    screen = ScreenModel { try await doors.usage() }
  }

  /// Empties the cache, says what went, and re-reads the size.
  package func clear() async {
    status = nil
    await screen.perform(failureMessage: "Could not clear the converted attachments.") {
      let removed = try await doors.clear()
      status = .done(
        removed.files == 0 ? "There was nothing to clear." : "Cleared \(removed.summary).")
    }
  }
}
