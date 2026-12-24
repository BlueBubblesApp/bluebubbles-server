//  TypedStreamReaderTests
//  The `typedstream` reader against `NSUnarchiver`, on archives `NSArchiver` writes.
//
//  `NSArchiver` is the writer of the archives in chat.db, so every input here is the real
//  format. Each case decodes the same bytes both ways and requires the same `AttributedBody`;
//  the hostile cases require a thrown error and nothing worse. The same comparison over a
//  real database is `TypedStreamCensusTests`.

import BBTestCore
import Foundation
import Testing

@testable import BBIMessageModel

@Suite("typedstream reader")
struct TypedStreamReaderTests {

  /// Both decoders over the same bytes. The reference is the `NSUnarchiver` path.
  private func compare(_ data: Data, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let expected = try AttributedBodyDecoder.decodeWithUnarchiver(data)
    let actual = try TypedStreamFoundation.attributedBody(from: data)
    #expect(actual == expected, sourceLocation: sourceLocation)
  }

  @Test("A plain attributed string, an empty one and a bare string")
  func plain() throws {
    try compare(Archive.typedStream("Hello, world"))
    try compare(Archive.typedStream(""))
    try compare(NSArchiver.archivedData(withRootObject: NSString(string: "bare")))
    try compare(NSArchiver.archivedData(withRootObject: NSString(string: "")))
  }

  /// Vectors written to the format by hand and checked against `node-typedstream`
  /// (`Tools/protocol-vectors`): bare strings, a length past one byte, and a length that
  /// collides with a tag.
  @Test("The committed typedstream vectors decode to their text")
  func committedVectors() throws {
    let url = Repository.url("Tests/BBSocketIOTests/ProtocolFixtures/typedstream-vectors.json")
    struct Vector: Decodable {
      let name: String
      let expectedText: String
      let base64: String
    }
    struct Fixture: Decodable { let vectors: [Vector] }
    let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    #expect(fixture.vectors.count == 5)
    for vector in fixture.vectors {
      let data = try #require(Data(base64Encoded: vector.base64), "\(vector.name)")
      #expect(try TypedStreamFoundation.attributedBody(from: data).string == vector.expectedText)
      try compare(data)
    }
  }

  @Test("Lengths past one byte: strings, keys and data of 127 to 70,000 bytes")
  func lengths() throws {
    for count in [127, 128, 200, 255, 256, 40_000, 70_000] {
      let text = String(repeating: "a", count: count)
      try compare(Archive.typedStream(text))
      try compare(
        Archive.typedStream(
          "x",
          attributes: [
            (NSRange(location: 0, length: 1), [.init(text): Data(repeating: 7, count: count)])
          ]))
    }
  }

  @Test("Text outside the Basic Multilingual Plane counts in UTF-16 units")
  func surrogates() throws {
    let text = "a\u{1F600}b\u{FFFC}c"
    try compare(
      Archive.typedStream(text, attributes: [(NSRange(location: 1, length: 2), [.init("k"): 1])]))
  }

  @Test("Numbers of every width, floating point and Booleans")
  func numbers() throws {
    let values: [Any] = [
      0, 1, -1, 127, 128, -129, 40_000, -40_000, Int(Int32.max) + 1, Int64.max, Int64.min,
      UInt64.max, Int8(-3), UInt8(250), Int16(-300), UInt32.max, 1.5, -2.25, 3.0, Float(0.1),
      Double.pi, true, false,
    ]
    for value in values {
      try compare(
        Archive.typedStream(
          "x", attributes: [(NSRange(location: 0, length: 1), [.init("n"): value])]))
    }
  }

  @Test("Data, URLs, arrays, nested dictionaries and null")
  func containers() throws {
    let attributes: [NSAttributedString.Key: Any] = [
      .init("data"): Data([0, 1, 2, 255]),
      .init("url"): URL(string: "https://example.com/a?b=c")!,
      .init("relative"): URL(string: "b/c", relativeTo: URL(string: "https://example.com/a/"))!,
      .init("file"): URL(fileURLWithPath: "/tmp/x"),
      .init("array"): [1, "two", [3]] as [Any],
      .init("dictionary"): ["a": 1, "b": ["c": "d"]] as [String: Any],
      .init("null"): NSNull(),
    ]
    for (key, value) in attributes {
      try compare(
        Archive.typedStream("xyz", attributes: [(NSRange(location: 0, length: 2), [key: value])]))
    }
  }

  @Test("Runs that share a dictionary, and runs that touch")
  func sharedRuns() throws {
    try compare(
      Archive.typedStream(
        "abcdefgh",
        attributes: [
          (NSRange(location: 0, length: 2), [.init("k"): "one"]),
          (NSRange(location: 2, length: 2), [.init("k"): "two"]),
          (NSRange(location: 4, length: 2), [.init("k"): "one"]),
          (NSRange(location: 6, length: 1), [.init("k"): "one", .init("j"): 2]),
        ]))
  }

  @Test("A truncated archive throws at every length")
  func truncation() throws {
    let data = Archive.typedStream(
      "Hello", attributes: [(NSRange(location: 0, length: 5), [.init("k"): ["a": 1]])])
    for length in 0..<data.count {
      #expect(throws: TypedStreamError.self) {
        try TypedStreamFoundation.attributedBody(from: data.prefix(length))
      }
    }
  }

  @Test("No single-byte change makes the reader do worse than throw")
  func mutation() throws {
    let data = Archive.typedStream(
      "Hello", attributes: [(NSRange(location: 0, length: 5), [.init("k"): [1, "a", 2.5]])])
    for index in data.indices {
      for byte: UInt8 in [0x00, 0x7F, 0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x92, 0xFF] {
        var mutated = data
        mutated[index] = byte
        _ = try? TypedStreamFoundation.attributedBody(from: mutated)
      }
    }
  }

  @Test("Hostile structure is refused: deep nesting, huge counts, dangling references")
  func hostile() throws {
    var nested: Any = "leaf"
    for _ in 0..<200 { nested = [nested] }
    let deep = Archive.typedStream(
      "x", attributes: [(NSRange(location: 0, length: 1), [.init("deep"): nested])])
    #expect(throws: TypedStreamError.self) { try TypedStreamFoundation.attributedBody(from: deep) }

    // A group claiming a 9,999-element array of integers with one byte left.
    var header = Data([0x04, 0x0B]) + Data("streamtyped".utf8) + Data([0x81, 0xE8, 0x03])
    header += Data([0x84, 0x07]) + Data("[9999i]".utf8) + Data([0x00])
    #expect(throws: TypedStreamError.self) { try TypedStreamReader.read(header) }

    // An object reference to an entry that does not exist.
    var dangling = Data([0x04, 0x0B]) + Data("streamtyped".utf8) + Data([0x81, 0xE8, 0x03])
    dangling += Data([0x84, 0x01, 0x40, 0x99])
    #expect(throws: TypedStreamError.self) { try TypedStreamReader.read(dangling) }
  }
}
