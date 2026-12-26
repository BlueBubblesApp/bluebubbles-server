//  DirectorySweeperTests
//  The one age-then-budget pass the upload store, the conversion cache and the staging
//  directory share, and the rule that makes it safe: it touches only what its owner wrote.
//
//  Two of the three copies it replaced deleted every entry they found in a directory a caller
//  could inject. So the case that matters most is the foreign file: aged far past the limit,
//  over a budget of zero, and still there afterwards.

import Foundation
import Testing

@testable import BBCore

@Suite("Directory sweeper")
struct DirectorySweeperTests {

  private func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sweeper-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  @discardableResult
  private func file(
    _ name: String, in directory: URL, bytes: Int = 8, age: TimeInterval = 0
  ) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try Data(repeating: 0x41, count: bytes).write(to: url)
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    return url
  }

  private func names(in directory: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
  }

  /// Claims names starting `ours-`, as a store claims the names it writes.
  private func sweeper(maximumAge: TimeInterval = 3600, sizeBudget: Int = .max)
    -> DirectorySweeper
  {
    DirectorySweeper(maximumAge: maximumAge, sizeBudget: sizeBudget) { $0.hasPrefix("ours-") }
  }

  @Test("A file the owner did not write survives any age and any budget")
  func foreignFileSurvives() throws {
    let directory = try directory()
    try file("someone-elses.txt", in: directory, age: 400 * 86_400)
    try file("ours-old", in: directory, age: 400 * 86_400)

    let outcome = sweeper(sizeBudget: 0).sweep(directory)

    #expect(try names(in: directory) == ["someone-elses.txt"])
    #expect(outcome.removed == 1)
  }

  @Test("A foreign file does not count against the budget")
  func foreignFileIsNotCounted() throws {
    let directory = try directory()
    try file("someone-elses.bin", in: directory, bytes: 1000)
    try file("ours-1", in: directory, bytes: 8)

    let outcome = sweeper(sizeBudget: 8).sweep(directory)

    #expect(outcome.removed == 0, "our file was evicted to make room for a file not ours")
    #expect(outcome.remainingBytes == 8)
  }

  @Test("An owned entry past its age is removed, and a fresh one is kept")
  func sweepsByAge() throws {
    let directory = try directory()
    try file("ours-old", in: directory, age: 7200)
    try file("ours-fresh", in: directory)

    sweeper(maximumAge: 3600).sweep(directory)

    #expect(try names(in: directory) == ["ours-fresh"])
  }

  @Test("Over the budget, the oldest owned entries go first, and only until it fits")
  func sweepsToBudget() throws {
    let directory = try directory()
    for index in 0..<5 {
      try file("ours-\(index)", in: directory, bytes: 1000, age: Double(100 - index))
    }

    let outcome = sweeper(sizeBudget: 2000).sweep(directory)

    #expect(try names(in: directory) == ["ours-3", "ours-4"])
    #expect(outcome.removed == 3)
    #expect(outcome.reclaimedBytes == 3000)
    #expect(outcome.remainingBytes == 2000)
  }

  @Test("A directory is one entry, sized one level deep")
  func directoryIsOneEntry() throws {
    let directory = try directory()
    let held = directory.appendingPathComponent("ours-held")
    try FileManager.default.createDirectory(at: held, withIntermediateDirectories: true)
    try file("a", in: held, bytes: 600)
    try file("b", in: held, bytes: 600)

    let outcome = sweeper(sizeBudget: 1000).sweep(directory)

    #expect(outcome.removed == 1)
    #expect(outcome.reclaimedBytes == 1200)
    #expect(!FileManager.default.fileExists(atPath: held.path))
  }

  /// The staging directory's entries are directories, whose modification date moves when a
  /// file is copied in, so they age by creation.
  @Test("Aged by creation, a recent write does not make an old entry young")
  func agesByCreation() throws {
    let directory = try directory()
    let url = try file("ours-created-long-ago", in: directory)
    try FileManager.default.setAttributes(
      [.creationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: url.path)

    DirectorySweeper(maximumAge: 3600, sizeBudget: .max, age: .created) {
      $0.hasPrefix("ours-")
    }.sweep(directory)

    #expect(try names(in: directory).isEmpty)
  }

  @Test("A directory that does not exist is an empty outcome")
  func absentDirectory() {
    let absent = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-sweeper-absent-\(UUID().uuidString)")
    #expect(sweeper().sweep(absent) == DirectorySweeper.Outcome())
  }

  @Test("A sweep asked for while one is running is not started, and stop waits for it")
  func backgroundSweepIsSingleFlight() async {
    let (started, didStart) = AsyncStream<Void>.makeStream()
    let (release, releasePass) = AsyncStream<Void>.makeStream()
    let sweeps = BackgroundSweep()

    let first = sweeps.startIfIdle {
      didStart.yield()
      for await _ in release { break }
    }
    for await _ in started { break }
    let second = sweeps.startIfIdle {}

    #expect(first)
    #expect(!second, "a second sweep started over the one still reading the directory")
    releasePass.yield()
    await sweeps.stop()
    #expect(sweeps.startIfIdle {}, "a finished sweep still held the slot")
    await sweeps.stop()
  }
}
