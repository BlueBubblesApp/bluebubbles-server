//  LogRotationTests
//  The log file rotates at its cap, shifts its copies down by one, and drops the oldest.
//
//  A rotation that stops shifting keeps one old file and overwrites it, so a support request
//  arrives with ten minutes of history instead of forty megabytes; one that stops dropping
//  grows the logs directory without bound on a server nobody restarts. Neither fails a write,
//  and neither shows until someone needs the log. The cap is a parameter here so a test rotates
//  on a few hundred bytes; the shipping value is pinned on its own.

import BBDiagnostics
import Foundation
import Testing

@Suite("Log rotation")
struct LogRotationTests {

  /// A directory of its own, so the rotated copies of one test can never meet another's.
  private static func directory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-rotation-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
  }

  /// One 60-byte line: two of them cross a 100-byte cap, one does not.
  private static func line(_ label: String) -> String {
    let text = "BB test rotation \(label) "
    return text + String(repeating: "x", count: 59 - text.utf8.count) + "\n"
  }

  /// The file at `url`, or its rotated copy numbered `rotation` (`server.log.2`), or nil when
  /// it does not exist.
  private static func contents(of url: URL, rotation: Int? = nil) -> String? {
    let file = rotation.map { url.appendingPathExtension("\($0)") } ?? url
    guard let data = FileManager.default.contents(atPath: file.path) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  /// Writes are queued; `tail` runs on the same queue, so it returns after every write before
  /// it, rotation included.
  private static func settle(_ sink: FileSink) {
    _ = sink.tail(lines: 1)
  }

  @Test("The shipping cap is 10 MiB")
  func shippingCap() {
    #expect(FileSink.defaultMaxBytes == 10 * 1024 * 1024)
  }

  /// Twice past the cap: each rotation moves the current file to `.1` and `.1` to `.2`. Then
  /// twice more, past the three copies the default keeps, and the oldest is gone rather than
  /// shifted to a fourth.
  @Test("Past the cap the file shifts down one, and the oldest copy is dropped")
  func shiftAndDrop() throws {
    let directory = try Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("server.log")
    let sink = FileSink(url: url, maxBytes: 100)

    func batch(_ label: String) -> String { Self.line("\(label)1") + Self.line("\(label)2") }

    // Under the cap: nothing rotates.
    sink.write(Self.line("a1"))
    Self.settle(sink)
    #expect(Self.contents(of: url) == Self.line("a1"))
    #expect(Self.contents(of: url, rotation: 1) == nil)

    // Past it, once: the write that crossed the cap is in the rotated file, which is whole,
    // and the current file starts empty.
    sink.write(Self.line("a2"))
    Self.settle(sink)
    #expect(Self.contents(of: url) == "")
    #expect(Self.contents(of: url, rotation: 1) == batch("a"))

    // Past it, twice: `.1` moved to `.2`.
    sink.write(Self.line("b1"))
    sink.write(Self.line("b2"))
    Self.settle(sink)
    #expect(Self.contents(of: url) == "")
    #expect(Self.contents(of: url, rotation: 1) == batch("b"))
    #expect(Self.contents(of: url, rotation: 2) == batch("a"))
    #expect(Self.contents(of: url, rotation: 3) == nil)

    // A third time fills `.3`; a fourth drops the oldest rather than keeping a `.4`.
    for label in ["c", "d"] {
      sink.write(Self.line("\(label)1"))
      sink.write(Self.line("\(label)2"))
    }
    Self.settle(sink)
    #expect(Self.contents(of: url, rotation: 1) == batch("d"))
    #expect(Self.contents(of: url, rotation: 2) == batch("c"))
    #expect(Self.contents(of: url, rotation: 3) == batch("b"))
    #expect(Self.contents(of: url, rotation: 4) == nil)

    // And writing carries on into the fresh file.
    sink.write(Self.line("e1"))
    Self.settle(sink)
    #expect(Self.contents(of: url) == Self.line("e1"))
  }

  /// The size counted toward the cap starts at what the file already holds, so a server that
  /// restarts often still rotates rather than appending to one file for ever.
  @Test("A file reopened near its cap rotates on the next write that crosses it")
  func reopenedFileCountsItsSize() throws {
    let directory = try Self.directory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let url = directory.appendingPathComponent("server.log")
    let earlier = Self.line("before restart")
    try Data(earlier.utf8).write(to: url)

    let sink = FileSink(url: url, maxBytes: 100)
    sink.write(Self.line("after restart"))
    Self.settle(sink)

    #expect(Self.contents(of: url) == "")
    #expect(Self.contents(of: url, rotation: 1) == earlier + Self.line("after restart"))
  }
}
