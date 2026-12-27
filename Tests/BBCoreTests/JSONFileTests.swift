//  JSONFileTests
//  A small state file is read, set aside when it will not decode, and replaced whole.
//
//  The set-aside is the property worth pinning: a store that treats an undecodable file as
//  empty and then saves has destroyed the only record of what it listed.

import BBCore
import Foundation
import Testing

@Suite("JSON file")
struct JSONFileTests {

  private func temporaryFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-jsonfile-\(UUID().uuidString)")
    return directory.appendingPathComponent("nested/state.json")
  }

  @Test("A file never written reads as missing")
  func missing() throws {
    let file = JSONFile(try temporaryFile())
    guard case .missing = file.read([String].self) else {
      Issue.record("expected missing")
      return
    }
  }

  @Test("A written value reads back, its folder created on the way")
  func roundTrip() throws {
    let file = JSONFile(try temporaryFile())
    defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
    try file.write(["a", "b"], using: JSONFile.readableEncoder)
    try file.write(["c"], using: JSONFile.readableEncoder)
    guard case .value(let read) = file.read([String].self) else {
      Issue.record("expected a value")
      return
    }
    #expect(read == ["c"])
  }

  @Test("A file that will not decode is set aside with its bytes, and the next write is clean")
  func undecodableIsSetAside() throws {
    let file = JSONFile(try temporaryFile())
    defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
    try FileManager.default.createDirectory(
      at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true)
    let damaged = Data("{\"not\": \"a list\"}".utf8)
    try damaged.write(to: file.url)

    guard case .undecodable(let data, _, let keptAt) = file.read([String].self) else {
      Issue.record("expected undecodable")
      return
    }
    #expect(data == damaged)
    #expect(keptAt == file.asideURL)
    #expect(try Data(contentsOf: file.asideURL) == damaged, "the evidence is kept")
    #expect(!FileManager.default.fileExists(atPath: file.url.path), "and moved, not copied")

    // A save afterward does not touch what was set aside.
    try file.write(["fresh"], using: JSONFile.readableEncoder)
    #expect(try Data(contentsOf: file.asideURL) == damaged)
  }

  @Test("A file that cannot be read is left where it is")
  func unreadableStays() throws {
    let file = JSONFile(try temporaryFile())
    defer { try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent()) }
    // A directory where the file should be: there, and not readable as a file.
    try FileManager.default.createDirectory(at: file.url, withIntermediateDirectories: true)
    guard case .unreadable = file.read([String].self) else {
      Issue.record("expected unreadable")
      return
    }
    #expect(FileManager.default.fileExists(atPath: file.url.path))
  }
}
