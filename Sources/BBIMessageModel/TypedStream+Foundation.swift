//  TypedStream+Foundation
//  Reads the Foundation classes a message body is made of out of a parsed `typedstream`.
//
//  Each class here is read from the groups its archived form is known to write, and nothing
//  else: an attributed string is its string object followed by (run, dictionary) groups, a
//  dictionary a count followed by key and value objects, a number a type encoding followed
//  by one value of that type. A class not named here is reported as `.unsupported` with its
//  archived name, never guessed at, and its contents are never read. That list is the whole
//  of what a hostile archive can make this code do.
//
//  The answer is held to `NSUnarchiver`'s, run by run and value by value, over a real
//  database (`TypedStreamCensusTests`).

import Foundation

package enum TypedStreamFoundation {

  /// Decodes a `typedstream` attributed body: an `NSAttributedString` or a bare `NSString`.
  package static func attributedBody(from data: Data) throws -> AttributedBody {
    let archive = try TypedStreamReader.read(data)
    var reader = ObjectReader(archive: archive)
    let root = try archive.rootObject()
    switch reader.kind(of: root) {
    case "NSAttributedString", "NSMutableAttributedString":
      return try reader.attributedString(root)
    case "NSString", "NSMutableString":
      let string = try reader.string(root)
      // What enumerating a plain string's attributes yields: one empty run over all of it.
      let length = string.utf16.count
      return AttributedBody(
        string: string,
        runs: length == 0 ? [] : [AttributedBodyRun(location: 0, length: length, attributes: [:])])
    default:
      throw TypedStreamError("the root object is not a string")
    }
  }
}

// MARK: - Objects

/// The classes read here, matched against an object's class chain most derived first, so a
/// private subclass an archive names reads as the public class it extends.
private let knownClasses: Set<String> = [
  "NSAttributedString", "NSMutableAttributedString", "NSString", "NSMutableString",
  "NSDictionary", "NSMutableDictionary", "NSArray", "NSMutableArray", "NSNumber", "NSValue",
  "NSData", "NSMutableData", "NSURL", "NSNull",
]

private struct ObjectReader {
  let archive: TypedStreamArchive
  private var depth = 0
  private var expandedValues = 0

  init(archive: TypedStreamArchive) { self.archive = archive }

  private mutating func recordValue() throws {
    expandedValues += 1
    guard expandedValues <= TypedStreamReader.maximumValues else {
      throw TypedStreamError("the archive expands to too many values")
    }
  }

  /// The first known class in an object's chain, or its own archived name if none is known.
  func kind(of index: Int) -> String? {
    let chain = archive.classChain(of: index)
    return chain.first { knownClasses.contains($0.name) }?.name ?? chain.first?.name
  }

  private func groups(of index: Int) throws -> [TypedStreamGroup] {
    guard case .object(_, let groups) = archive.entries[index] else {
      throw TypedStreamError("a reference to an object that was never finished")
    }
    return groups
  }

  /// The one value of a one-value group.
  private func single(_ group: TypedStreamGroup?) throws -> TypedStreamValue {
    guard let group, group.values.count == 1 else {
      throw TypedStreamError("expected a group of one value")
    }
    return group.values[0]
  }

  private func object(_ value: TypedStreamValue) throws -> Int? {
    switch value {
    case .nil: return nil
    case .entry(let index): return index
    default: throw TypedStreamError("expected an object")
    }
  }

  private func integer(_ value: TypedStreamValue) throws -> Int64 {
    guard case .integer(let number) = value else { throw TypedStreamError("expected an integer") }
    return number
  }

  private mutating func nested<T>(_ body: (inout Self) throws -> T) throws -> T {
    guard depth < TypedStreamReader.maximumDepth else {
      throw TypedStreamError("objects nest too deeply")
    }
    depth += 1
    defer { depth -= 1 }
    return try body(&self)
  }

  // MARK: Strings

  /// `NSString`: one `+` group, UTF-8.
  func string(_ index: Int) throws -> String {
    guard case .bytes(let bytes) = try single(try groups(of: index).first) else {
      throw TypedStreamError("a string has no bytes")
    }
    guard let string = String(data: bytes, encoding: .utf8) else {
      throw TypedStreamError("a string is not UTF-8")
    }
    return string
  }

  /// `NSAttributedString`: the string object, then for each run a group of two integers
  /// (the run's attribute-set number and its length), followed by that set's dictionary the
  /// first time the number appears. Runs cover the string exactly, in UTF-16 units.
  mutating func attributedString(_ index: Int) throws -> AttributedBody {
    let groups = try groups(of: index)
    guard let stringIndex = try object(try single(groups.first)),
      ["NSString", "NSMutableString"].contains(kind(of: stringIndex))
    else { throw TypedStreamError("an attributed string has no string") }
    let string = try string(stringIndex)
    let length = string.utf16.count

    var sets: [Int64: [String: AttributeValue]] = [:]
    var runs: [AttributedBodyRun] = []
    var location = 0
    var next = 1
    while location < length {
      guard next < groups.count, groups[next].values.count == 2 else {
        throw TypedStreamError("an attributed string's runs end before its text does")
      }
      let number = try integer(groups[next].values[0])
      let runLength = try integer(groups[next].values[1])
      next += 1
      guard runLength > 0, runLength <= Int64(length - location) else {
        throw TypedStreamError("a run's length does not fit the text")
      }
      if sets[number] == nil {
        guard let dictionary = try object(try single(groups[safe: next])) else {
          throw TypedStreamError("a run's attributes are nil")
        }
        next += 1
        sets[number] = try nested { try $0.attributes(dictionary) }
      }
      runs.append(
        AttributedBodyRun(location: location, length: Int(runLength), attributes: sets[number]!))
      try recordValue()
      location += Int(runLength)
    }
    guard next == groups.count else {
      throw TypedStreamError("an attributed string has groups past its last run")
    }
    return AttributedBody(string: string, runs: Self.coalesced(runs))
  }

  /// Adjacent runs with equal attributes are one run, which is how enumerating an attributed
  /// string reports them.
  private static func coalesced(_ runs: [AttributedBodyRun]) -> [AttributedBodyRun] {
    runs.reduce(into: []) { result, run in
      if let last = result.last, last.attributes == run.attributes {
        result[result.count - 1] = AttributedBodyRun(
          location: last.location, length: last.length + run.length, attributes: last.attributes)
      } else {
        result.append(run)
      }
    }
  }

  // MARK: Values

  /// An attribute dictionary: string keys only.
  private mutating func attributes(_ index: Int) throws -> [String: AttributeValue] {
    guard case .dictionary(let values) = try value(of: index) else {
      throw TypedStreamError("a run's attributes are not a dictionary of strings")
    }
    return values
  }

  /// One object, mapped into the modeled set.
  mutating func value(of index: Int) throws -> AttributeValue {
    try recordValue()
    let groups = try groups(of: index)
    switch kind(of: index) {
    case "NSString", "NSMutableString":
      return .string(try string(index))

    case "NSNumber", "NSValue":
      return try number(groups)

    case "NSData", "NSMutableData":
      // A length, then that many bytes.
      guard groups.count == 2, case .bytes(let bytes) = try single(groups[1]),
        try integer(try single(groups[0])) == Int64(bytes.count)
      else { throw TypedStreamError("data is malformed") }
      return .data(bytes)

    case "NSNull":
      return .null

    case "NSArray", "NSMutableArray":
      let count = try integer(try single(groups.first))
      guard count >= 0, count == Int64(groups.count - 1) else {
        throw TypedStreamError("an array's count does not match its elements")
      }
      return .array(
        try groups.dropFirst().map { group in
          guard let element = try object(try single(group)) else { return .null }
          return try nested { try $0.value(of: element) }
        })

    case "NSDictionary", "NSMutableDictionary":
      let count = try integer(try single(groups.first))
      let (entriesCount, overflow) = count.multipliedReportingOverflow(by: 2)
      guard count >= 0, !overflow, Int64(groups.count - 1) == entriesCount else {
        throw TypedStreamError("a dictionary's count does not match its entries")
      }
      var values: [String: AttributeValue] = [:]
      for pair in stride(from: 1, to: groups.count, by: 2) {
        guard let key = try object(try single(groups[pair])),
          ["NSString", "NSMutableString"].contains(kind(of: key))
        else { return .unsupported(className: "NSDictionary") }
        let value = try object(try single(groups[pair + 1]))
        values[try string(key)] =
          try value.map { item in try nested { try $0.value(of: item) } } ?? .null
      }
      return .dictionary(values)

    case "NSURL":
      return try url(groups)

    case let name:
      return .unsupported(className: name ?? "unknown")
    }
  }

  /// `NSNumber`: a C-string type encoding, then one value of that type.
  private func number(_ groups: [TypedStreamGroup]) throws -> AttributeValue {
    guard groups.count == 2, case .entry(let encodingIndex) = try single(groups[0]),
      case .cString(let encodingBytes) = archive.entries[encodingIndex]
    else { throw TypedStreamError("a number has no type encoding") }
    let encoding = String(decoding: encodingBytes, as: UTF8.self)
    switch try single(groups[1]) {
    case .integer(let value) where encoding.count == 1 && "cCsSiIlLqQB".contains(encoding):
      return .integer(Int(truncatingIfNeeded: value))
    case .float(let value) where encoding == "f" || encoding == "d":
      return .double(value)
    case .integer(let value) where encoding == "f" || encoding == "d":
      // A whole floating-point value is written as an integer.
      return .double(Double(value))
    default:
      return .unsupported(className: "NSValue")
    }
  }

  /// `NSURL`: a `c` saying whether it has a base, the base `NSURL` if so, then its relative
  /// string.
  private mutating func url(_ groups: [TypedStreamGroup]) throws -> AttributeValue {
    guard let url = try nested({ try $0.foundationURL(groups) }) else {
      return .unsupported(className: "NSURL")
    }
    return .url(url.absoluteString)
  }

  private mutating func foundationURL(_ groups: [TypedStreamGroup]) throws -> URL? {
    let hasBase = try integer(try single(groups.first)) != 0
    guard groups.count == (hasBase ? 3 : 2),
      let relativeIndex = try object(try single(groups.last)),
      ["NSString", "NSMutableString"].contains(kind(of: relativeIndex))
    else { throw TypedStreamError("a URL is malformed") }
    var base: URL?
    if hasBase {
      guard let baseIndex = try object(try single(groups[1])), kind(of: baseIndex) == "NSURL" else {
        throw TypedStreamError("a URL's base is not a URL")
      }
      base = try nested { reader in try reader.foundationURL(try reader.groups(of: baseIndex)) }
      if base == nil { return nil }
    }
    return URL(string: try string(relativeIndex), relativeTo: base)
  }
}

extension Array {
  fileprivate subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}
