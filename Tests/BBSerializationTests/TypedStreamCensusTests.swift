//  TypedStreamCensusTests
//  The Swift `typedstream` reader against `NSUnarchiver`, over every archive in a real chat.db.
//
//  Off unless `BB_TYPEDSTREAM_CENSUS=1`, because it needs a Messages database and Full Disk
//  Access, and reads all of it. It opens the database read-only, reads `ROWID` and the three
//  blob columns, and decodes every typedstream it finds both ways: every `attributedBody`, and
//  every nested data value inside `message_summary_info` and `payload_data`, which is where an
//  edited message keeps each revision.
//
//  Keyed archives (binary plists) are compared too, the secure reading the server uses against
//  the insecure one it replaced, so a class the allowlist lacks shows up here as a row that
//  stopped decoding.
//
//  It prints counts and row numbers only: never text, never an attribute value. A mismatch is
//  described by what differed (the string, the run count, which attribute key) and the row it
//  is in, so it can be found and looked at by hand.
//
//  `BB_TYPEDSTREAM_CENSUS_DB` points it at another copy of a database.

import Foundation
import GRDB
import Testing

@testable import BBIMessageModel

@Suite(
  "typedstream census",
  .enabled(if: ProcessInfo.processInfo.environment["BB_TYPEDSTREAM_CENSUS"] == "1"))
struct TypedStreamCensusTests {

  private struct Tally {
    var agreed = 0
    var bothRefused = 0
    var onlyUnarchiverRead = 0
    var onlySwiftRead = 0
    var differed = 0
    var unarchiverTime: Duration = .zero
    var swiftTime: Duration = .zero
    var examples: [String] = []

    mutating func note(_ line: String) {
      if examples.count < 40 { examples.append(line) }
    }

    var report: String {
      "agreed \(agreed), both refused \(bothRefused), only NSUnarchiver read \(onlyUnarchiverRead), "
        + "only Swift read \(onlySwiftRead), differed \(differed); "
        + "NSUnarchiver \(unarchiverTime), Swift \(swiftTime)"
    }
  }

  @Test("Every archive in the database decodes the same both ways")
  func census() throws {
    let path =
      ProcessInfo.processInfo.environment["BB_TYPEDSTREAM_CENSUS_DB"]
      ?? NSHomeDirectory() + "/Library/Messages/chat.db"
    var configuration = Configuration()
    configuration.readonly = true
    let database = try DatabaseQueue(path: path, configuration: configuration)

    var bodies = Tally()
    var nested = Tally()
    var keyed = Tally()
    var rows = 0
    try database.read { db in
      let cursor = try Row.fetchCursor(
        db,
        sql: "SELECT ROWID, attributedBody, message_summary_info, payload_data FROM message")
      while let row = try cursor.next() {
        rows += 1
        let rowID: Int64 = row[0]
        if let body: Data = row[1], !body.isEmpty {
          if AttributedBodyDecoder.isBinaryPlist(body) {
            compareKeyed(body, label: "row \(rowID) attributedBody", into: &keyed)
          } else {
            compare(body, label: "row \(rowID) attributedBody", into: &bodies)
          }
        }
        for (column, index) in [("message_summary_info", 2), ("payload_data", 3)] {
          guard let blob: Data = row[index], AttributedBodyDecoder.isBinaryPlist(blob),
            let plist = try? PropertyListSerialization.propertyList(from: blob, format: nil)
          else { continue }
          for (offset, leaf) in dataLeaves(of: plist).enumerated() {
            let label = "row \(rowID) \(column) leaf \(offset)"
            if AttributedBodyDecoder.isBinaryPlist(leaf) {
              compareKeyed(leaf, label: label, into: &keyed)
            } else {
              compare(leaf, label: label, into: &nested)
            }
          }
        }
      }
    }
    print("CENSUS rows \(rows)")
    print("CENSUS attributedBody: \(bodies.report)")
    print("CENSUS nested values: \(nested.report)")
    print("CENSUS keyed archives (insecure vs secure): \(keyed.report)")
    for line in bodies.examples + nested.examples + keyed.examples { print("CENSUS   \(line)") }
    #expect(bodies.differed + bodies.onlyUnarchiverRead + bodies.onlySwiftRead == 0)
    #expect(nested.differed + nested.onlyUnarchiverRead + nested.onlySwiftRead == 0)
    #expect(keyed.differed + keyed.onlyUnarchiverRead + keyed.onlySwiftRead == 0)
  }

  /// A keyed archive: the insecure reading (`unarchiverTime`) against the secure one the
  /// server uses (`swiftTime`).
  private func compareKeyed(_ data: Data, label: String, into tally: inout Tally) {
    let clock = ContinuousClock()
    var reference: AttributedBody?
    tally.unarchiverTime += clock.measure {
      reference = try? AttributedBodyDecoder.decodeKeyedInsecurely(data)
    }
    var candidate: Result<AttributedBody, any Error>!
    tally.swiftTime += clock.measure {
      candidate = Result { try AttributedBodyDecoder.decode(data) }
    }
    record(reference, candidate, label: label, into: &tally)
  }

  private func compare(_ data: Data, label: String, into tally: inout Tally) {
    let clock = ContinuousClock()
    var reference: AttributedBody?
    tally.unarchiverTime += clock.measure {
      reference = try? AttributedBodyDecoder.decodeWithUnarchiver(data)
    }
    var candidate: Result<AttributedBody, any Error>!
    tally.swiftTime += clock.measure {
      candidate = Result { try TypedStreamFoundation.attributedBody(from: data) }
    }
    record(reference, candidate, label: label, into: &tally)
  }

  private func record(
    _ reference: AttributedBody?, _ candidate: Result<AttributedBody, any Error>,
    label: String, into tally: inout Tally
  ) {
    switch (reference, candidate) {
    case (nil, .failure):
      tally.bothRefused += 1
    case (nil, .success):
      tally.onlySwiftRead += 1
      tally.note("\(label): only the server's reader read it")
    case (.some, .failure(let error)):
      tally.onlyUnarchiverRead += 1
      tally.note("\(label): the server's reader refused it: \(reason(error))")
    case (.some(let expected), .success(let actual)):
      if expected == actual {
        tally.agreed += 1
      } else {
        tally.differed += 1
        tally.note("\(label): \(difference(expected, actual))")
      }
    }
  }

  private func reason(_ error: any Error) -> String {
    if let error = error as? TypedStreamError { return error.reason }
    if case .decodingFailed(let reason) = error as? AttributedBodyError { return reason }
    return "\(error)"
  }

  /// What differs, without any of the content.
  private func difference(_ expected: AttributedBody, _ actual: AttributedBody) -> String {
    if expected.string != actual.string {
      return "string differs (\(expected.string.utf16.count) vs \(actual.string.utf16.count) units)"
    }
    if expected.runs.count != actual.runs.count {
      return "\(expected.runs.count) runs vs \(actual.runs.count)"
    }
    for (index, (left, right)) in zip(expected.runs, actual.runs).enumerated() where left != right {
      if left.location != right.location || left.length != right.length {
        return
          "run \(index) spans [\(left.location), \(left.length)] vs [\(right.location), \(right.length)]"
      }
      let keys = Set(left.attributes.keys).union(right.attributes.keys).sorted()
      let differing = keys.filter { left.attributes[$0] != right.attributes[$0] }.map { key in
        "\(key): \(kind(left.attributes[key])) vs \(kind(right.attributes[key]))"
      }
      return "run \(index) attributes: \(differing.joined(separator: "; "))"
    }
    return "differs"
  }

  private func kind(_ value: AttributeValue?) -> String {
    switch value {
    case nil: "absent"
    case .string?: "string"
    case .integer?: "integer"
    case .double?: "double"
    case .boolean?: "boolean"
    case .data?: "data"
    case .url?: "url"
    case .array(let values)?: "array(\(values.map(kind).joined(separator: ",")))"
    case .dictionary(let values)?:
      "dictionary(\(values.keys.sorted().map { "\($0)=\(kind(values[$0]))" }.joined(separator: ",")))"
    case .null?: "null"
    case .unsupported(let name)?: "unsupported \(name)"
    }
  }

  /// Every data value anywhere inside a property list.
  private func dataLeaves(of plist: Any) -> [Data] {
    switch plist {
    case let data as Data: [data]
    case let array as [Any]: array.flatMap(dataLeaves)
    case let dictionary as [String: Any]:
      dictionary.keys.sorted().flatMap { dataLeaves(of: dictionary[$0]!) }
    default: []
    }
  }
}
