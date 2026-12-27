//  RecordedFixtureSourceTests
//  A fixture says which server answered it, or it does not load.
//
//  A fixture recorded from this server and read as the reference's would be diffed as a
//  contract while proving only that the server agrees with itself. The source used to be
//  guessed from a CORS header that the two servers happened to send differently; now the file
//  states it, and a file that does not cannot pass as either.

import Foundation
import Testing

@testable import BBParity

@Suite("Recorded fixture source")
struct RecordedFixtureSourceTests {

  /// A minimal fixture, with `recordedFrom` as given, or absent for nil.
  private func load(recordedFrom source: String?) throws -> RecordedFixture {
    var root: [String: Any] = [
      "request": ["method": "GET", "path": "/api/v1/ping", "body": ["kind": "empty"]],
      "response": ["status": 200, "headers": [:], "body": ["kind": "empty"]],
    ]
    if let source { root["recordedFrom"] = source }
    let url = FileManager.default.temporaryDirectory
      .appendingPathComponent("RecordedFixtureSourceTests-\(UUID().uuidString).json")
    try JSONSerialization.data(withJSONObject: root).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }  // Cleanup only.
    return try RecordedFixture.load(from: url)
  }

  @Test("The source is read from the file", arguments: [("node", "node"), ("swift", "swift")])
  func readsTheSource(written: String, expected: String) throws {
    #expect(try load(recordedFrom: written).recordedFrom.rawValue == expected)
  }

  @Test("A fixture that does not say, or names neither server, is refused")
  func refusesAnUnstatedSource() {
    for source in [nil, "", "electron"] {
      #expect(throws: RecordedFixture.CorpusError.self, "\(source ?? "absent")") {
        _ = try load(recordedFrom: source)
      }
    }
  }
}
