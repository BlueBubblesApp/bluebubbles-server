//  JSONValueIntegerEqualityTests
//  `.int` and `.int64` are one number: equal, hashed alike, and written as the same bytes.
//
//  `parse` produces `.int64` and a `Codable` decode produces `.int`, so with synthesized
//  equality the same document compared unequal to itself depending on which reader built
//  it. The equality is the change; the bytes are what must not change with it, on the wire
//  (`serialize()`) or in a stored document (`JSONEncoder`).

import BBCore
import Foundation
import Testing

@Suite("JSON integer equality")
struct JSONValueIntegerEqualityTests {

  /// The edges of the range, zero and its neighbors, and the whole numbers around 2^53,
  /// where a `Double` stops holding every integer.
  static let integers: [Int64] = [
    0, 1, -1, 42, Int64(Int32.max) + 1, 9_007_199_254_740_991, 9_007_199_254_740_992,
    9_007_199_254_740_993, -9_007_199_254_740_993, .max, .min, .max - 1, .min + 1,
  ]

  @Test("The two integer cases are equal and hash alike, at every edge", arguments: integers)
  func equalAcrossCases(_ value: Int64) {
    let int = JSONValue.int(Int(value))
    let int64 = JSONValue.int64(value)
    #expect(int == int64)
    #expect(int64 == int)
    #expect(int.hashValue == int64.hashValue)
    #expect(Set([int, int64]).count == 1)
    // Inside a document too: arrays and objects compare their members with the same rule.
    #expect(JSONValue.array([int]) == .array([int64]))
    #expect(JSONValue.object(["n": int]) == .object(["n": int64]))
    #expect(
      JSONValue.object(["n": .array([int])]).hashValue
        == JSONValue.object(["n": .array([int64])]).hashValue)
  }

  @Test("Different integers, and an integer beside any other kind, stay unequal")
  func unequalStaysUnequal() {
    #expect(JSONValue.int(1) != .int64(2))
    #expect(JSONValue.int64(.max) != .int(Int(Int64.max - 1)))
    // A whole double renders as the same digits and is still a different value.
    #expect(JSONValue.int(1) != .double(1))
    #expect(JSONValue.int64(1) != .double(1))
    #expect(JSONValue.int64(1) != .bool(true))
    #expect(JSONValue.int(0) != .null)
    #expect(JSONValue.int(0) != .string("0"))
    #expect(JSONValue.array([.int(1)]) != .array([.int(1), .int(1)]))
  }

  @Test("Both cases serialize to the same bytes, as the digits", arguments: integers)
  func sameWireBytes(_ value: Int64) throws {
    let expected = Data(String(value).utf8)
    #expect(try JSONValue.int(Int(value)).serialize() == expected)
    #expect(try JSONValue.int64(value).serialize() == expected)
    #expect(
      try JSONValue.object(["n": .int(Int(value))]).serialize()
        == JSONValue.object(["n": .int64(value)]).serialize())
  }

  @Test("Both cases encode to the same bytes through Codable", arguments: integers)
  func sameStoredBytes(_ value: Int64) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let fromInt = try encoder.encode(JSONValue.object(["n": .int(Int(value))]))
    let fromInt64 = try encoder.encode(JSONValue.object(["n": .int64(value)]))
    #expect(fromInt == fromInt64)
    #expect(fromInt == Data(#"{"n":\#(value)}"#.utf8))
  }

  /// A whole number a `Double` holds exactly renders as the same digits in every case, so a
  /// payload's bytes cannot tell which case built it.
  @Test(
    "A whole number that fits a double writes the same bytes from all three cases",
    arguments: [Int64(0), 1, -1, 4096, 9_007_199_254_740_992, -9_007_199_254_740_992])
  func doublesAgree(_ value: Int64) throws {
    let expected = try JSONValue.int64(value).serialize()
    #expect(try JSONValue.int(Int(value)).serialize() == expected)
    #expect(try JSONValue.double(Double(value)).serialize() == expected)
  }

  @Test("A value read back by either reader equals the value that wrote it", arguments: integers)
  func roundTrips(_ value: Int64) throws {
    let written = JSONValue.object(["n": .int(Int(value)), "list": .array([.int64(value)])])
    let bytes = try written.serialize()
    let parsed = try JSONValue.parse(bytes)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: bytes)
    #expect(parsed == written)
    #expect(decoded == written)
    #expect(parsed == decoded)
    // And the reread writes the same bytes again, whichever case it holds.
    #expect(
      try JSONValue.canonicalBytes(parsed) == JSONValue.canonicalBytes(written))
    #expect(
      try JSONValue.canonicalBytes(decoded) == JSONValue.canonicalBytes(written))
  }
}

extension JSONValue {
  /// The sorted-keys encoding, so two objects built in different orders compare by content.
  fileprivate static func canonicalBytes(_ value: JSONValue) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
  }
}
