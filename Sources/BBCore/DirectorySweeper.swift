//  DirectorySweeper
//  Reclaims a directory the server writes into, by age and then by size, touching only what
//  the store that owns the directory wrote.
//
//  Three stores keep files on disk between requests: the upload store, the converted-attachment
//  cache and the outgoing staging copies in Messages' container. Each needs the same pass: drop
//  what is past its age, then drop oldest-first until the total is inside a budget. Written
//  once per store, the copies drift on the one rule that decides whether a sweep is safe: a
//  sweep that deletes EVERY entry it finds, over a directory that is injectable and whose
//  default sits under Application Support beside things that are not ours, is one bad argument
//  away from deleting someone's files.
//
//  So the ownership predicate is a required argument, not an option with a permissive default:
//  a store cannot sweep without saying, by name, what it wrote. An entry the predicate does not
//  claim is neither removed nor counted against the budget, because a budget that counted
//  foreign files would evict our own to make room for them.
//
//  An entry is a file or a directory. A directory is sized one level deep, which is the shape
//  every store here writes (a unique directory holding one file under the name the user gave
//  it, or a chunked transfer's chunks); a deeper tree is undercounted, which can only make the
//  sweep reclaim later, never delete something it should not.
//
//  The pass is synchronous and reports what it did rather than logging it: BBCore links nothing
//  but Foundation, and a caller logs in its own words. `BackgroundSweep` runs it off the caller
//  under an owner a stop can wait for.

import Foundation

/// The age-then-budget pass over one directory.
package struct DirectorySweeper: Sendable {

  /// Which date makes an entry old.
  package enum Age: Sendable {
    /// When it was last written. Right for a file written once and never touched again.
    case modified
    /// When it was created. Right for a directory whose own modification date moves when a
    /// file is added to it.
    case created
  }

  /// What one pass did. Byte counts cover only the entries the predicate claimed.
  package struct Outcome: Sendable, Equatable {
    package var removed = 0
    package var reclaimedBytes = 0
    package var remainingBytes = 0
  }

  package let maximumAge: TimeInterval
  package let sizeBudget: Int
  package let age: Age
  private let owns: @Sendable (String) -> Bool

  /// - Parameters:
  ///   - owns: whether an entry, by its last path component, is one this store wrote. Required:
  ///     a sweep that does not know what it wrote must not delete anything.
  package init(
    maximumAge: TimeInterval,
    sizeBudget: Int,
    age: Age = .modified,
    owns: @escaping @Sendable (String) -> Bool
  ) {
    self.maximumAge = maximumAge
    self.sizeBudget = sizeBudget
    self.age = age
    self.owns = owns
  }

  /// How many owned entries the directory holds and their total size, removing nothing. An
  /// unreadable or absent directory holds nothing, as it does for `sweep`.
  package func measure(_ directory: URL) -> (entries: Int, bytes: Int) {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [.fileSizeKey])
    else { return (0, 0) }
    let owned = entries.filter { owns($0.lastPathComponent) }
    return (owned.count, owned.reduce(0) { $0 + Self.size(of: $1) })
  }

  /// Removes every owned entry, whatever its age, and says what went. For a person emptying a
  /// cache on purpose; what is not owned stays, as it does for `sweep`.
  @discardableResult
  package func removeAll(_ directory: URL) -> Outcome {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)
    else { return Outcome() }
    var outcome = Outcome()
    for url in entries where owns(url.lastPathComponent) {
      let size = Self.size(of: url)
      if Self.remove(url) {
        outcome.removed += 1
        outcome.reclaimedBytes += size
      } else {
        outcome.remainingBytes += size
      }
    }
    return outcome
  }

  /// Drops owned entries past `maximumAge`, then the oldest owned entries until the total is
  /// inside `sizeBudget`.
  ///
  /// A directory that cannot be read is an empty outcome, and an entry that cannot be removed
  /// is skipped: a sweep that cannot run is untidy, and failing the write that triggered it
  /// would be worse.
  @discardableResult
  package func sweep(_ directory: URL, now: Date = Date()) -> Outcome {
    let manager = FileManager.default
    let key: URLResourceKey =
      switch age {
      case .modified: .contentModificationDateKey
      case .created: .creationDateKey
      }
    // An unreadable or absent directory has nothing to reclaim; see the doc comment.
    guard
      let entries = try? manager.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: [key])
    else { return Outcome() }

    struct Entry {
      let url: URL
      let dated: Date
      let size: Int
    }

    var outcome = Outcome()
    var kept: [Entry] = []
    for url in entries where owns(url.lastPathComponent) {
      guard let dated = Self.date(of: url, key: key) else { continue }
      let size = Self.size(of: url)
      if now.timeIntervalSince(dated) > maximumAge {
        if Self.remove(url) {
          outcome.removed += 1
          outcome.reclaimedBytes += size
        }
        continue
      }
      kept.append(Entry(url: url, dated: dated, size: size))
    }

    var total = kept.reduce(0) { $0 + $1.size }
    if total > sizeBudget {
      // Oldest first, stopping the moment the total is back inside the budget.
      for entry in kept.sorted(by: { $0.dated < $1.dated }) {
        guard total > sizeBudget else { break }
        guard Self.remove(entry.url) else { continue }
        total -= entry.size
        outcome.removed += 1
        outcome.reclaimedBytes += entry.size
      }
    }
    outcome.remainingBytes = total
    return outcome
  }

  private static func date(of url: URL, key: URLResourceKey) -> Date? {
    // An entry whose date cannot be read is passed over rather than guessed at.
    guard let values = try? url.resourceValues(forKeys: [key]) else { return nil }
    return key == .creationDateKey ? values.creationDate : values.contentModificationDate
  }

  /// Whether the entry is gone. A refusal is reported as false and the entry is kept.
  private static func remove(_ url: URL) -> Bool {
    do {
      try FileManager.default.removeItem(at: url)
      return true
    } catch {
      return false
    }
  }

  /// Bytes at a path, following one level into a directory.
  static func size(of url: URL) -> Int {
    let manager = FileManager.default
    var isDirectory: ObjCBool = false
    guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return 0 }
    guard isDirectory.boolValue else { return fileSize(url) }
    // An unreadable directory counts as empty, which can only delay its eviction.
    let contents =
      (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey]))
      ?? []
    return contents.reduce(0) { $0 + fileSize($1) }
  }

  private static func fileSize(_ url: URL) -> Int {
    // A size that cannot be read counts as zero, which can only delay an eviction.
    (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
  }
}

/// Runs a sweep off the caller, one at a time, under an owner a stop can wait for.
///
/// A sweep is started after a write and the writer must not wait on a directory scan, so it
/// runs in a task. A sweep asked for while one is running is not started (the running one is
/// already reading the directory), and `stop()` is what the server's stop awaits so no sweep
/// outlives it.
package actor BackgroundSweep {

  private let flight = SingleFlightTask()

  package init() {}

  /// Starts `pass` unless a sweep started here is still running.
  ///
  /// - Returns: whether it started.
  @discardableResult
  package nonisolated func startIfIdle(_ pass: @escaping @Sendable () async -> Void) -> Bool {
    flight.runIfIdle(on: self) { _ in await pass() }
  }

  /// Cancels the running sweep and waits for it to return.
  package nonisolated func stop() async {
    await flight.stop()
  }
}
