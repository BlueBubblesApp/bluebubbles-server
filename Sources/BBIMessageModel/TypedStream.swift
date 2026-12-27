//  TypedStream
//  Reads Apple's `typedstream` archive format as DATA: no class is instantiated, no code runs.
//
//  Why this exists instead of `NSUnarchiver`
//  -----------------------------------------
//  `NSUnarchiver` has no secure mode. It instantiates whatever class an archive names and
//  runs that class's `initWithCoder:` on the bytes, and a message body is a stranger's input:
//  what Messages stores in `payload_data` and the nested values of `message_summary_info` is
//  what the sender put there. A reader that only parses can refuse a class but cannot be made
//  to run one.
//
//  The format is self-describing, which is what makes a reader of it possible without knowing
//  every class: an object is a class chain followed by GROUPS of values, and each group is
//  prefixed with its own Objective-C type encoding (`@`, `i`, `+`, `[12c]`, …), ending at an
//  end-of-object marker. So this reader walks any archive to its end and keeps every object as
//  its class name and its typed groups. Turning those groups into a string, a dictionary or a
//  number is `TypedStreamFoundation`'s job, and only for the classes it names.
//
//  A reader that SCANS for strings cannot work, and one did not: the length-prefixed strings
//  in an archive are class names and attribute keys, while the message text is a typed value
//  inside a group. This one follows the structure, and `TypedStreamCensusTests` holds it to
//  `NSUnarchiver`'s answer over a real database.
//
//  The bounds are the point of it, since the input is hostile: nesting is capped
//  (`maximumDepth`), every length is checked against the bytes that remain before anything is
//  allocated, and a reference to an entry that does not exist yet is an error, not a crash.
//  Every failure is a thrown `TypedStreamError`; nothing here traps.

import BBCore
import Foundation

/// Why an archive could not be read. The reason is for a log line; it never carries content.
package struct TypedStreamError: BBError, Equatable {
  package let reason: String

  package init(_ reason: String) { self.reason = reason }

  package var code: String { "typedstream.malformed" }
  package var domain: Subsystem { .iMessage }
  package var title: String { "A message archive could not be read" }
  package var body: String { "The archive is malformed: \(reason)." }
}

/// One value read from a group. Objects, classes and C strings are entries in the archive's
/// shared table, so a value names them by INDEX and never holds them: a back-reference and
/// the literal it refers to read the same way, and a cycle in a crafted archive is just two
/// indices.
package enum TypedStreamValue: Sendable, Equatable {
  case integer(Int64)
  case float(Double)
  /// `+` (an unshared string), a byte array, an atom or a selector: raw bytes, no encoding.
  case bytes(Data)
  /// An object, class or C string, by its index in `TypedStreamArchive.entries`.
  case entry(Int)
  case `nil`
  case array([TypedStreamValue])
  case structure([TypedStreamValue])
  /// `!`: a field the writer skipped. It carries nothing.
  case ignored
}

/// A group of values and the type encodings that introduced them.
package struct TypedStreamGroup: Sendable, Equatable {
  package let encodings: [String]
  package let values: [TypedStreamValue]
}

/// A class in a superclass chain. `superclass` is an entry index, or nil at a root class.
package struct TypedStreamClass: Sendable, Equatable {
  package let name: String
  package let version: Int64
  package let superclass: Int?
}

/// An entry in the archive's shared table: what a reference number refers to.
package enum TypedStreamEntry: Sendable, Equatable {
  /// An object: the entry index of its class, and its contents up to the end marker.
  case object(classIndex: Int, groups: [TypedStreamGroup])
  case `class`(TypedStreamClass)
  case cString(Data)
  /// An object whose contents are still being read. Only a crafted archive refers to one.
  case pending
}

/// A whole archive: its top-level groups and the shared table they index into.
package struct TypedStreamArchive: Sendable, Equatable {
  package let groups: [TypedStreamGroup]
  package let entries: [TypedStreamEntry]

  /// The archive's single root object, which is what a message blob holds.
  package func rootObject() throws -> Int {
    guard groups.count == 1, groups[0].values.count == 1,
      case .entry(let index) = groups[0].values[0]
    else { throw TypedStreamError("the archive does not hold exactly one root object") }
    return index
  }

  /// The class names of an object, most derived first. Bounded, so a crafted superclass
  /// cycle ends.
  package func classChain(of objectIndex: Int) -> [TypedStreamClass] {
    guard case .object(let classIndex, _)? = entries[safe: objectIndex] else { return [] }
    var chain: [TypedStreamClass] = []
    var next: Int? = classIndex
    while let index = next, chain.count < TypedStreamReader.maximumDepth,
      case .class(let entry)? = entries[safe: index]
    {
      chain.append(entry)
      next = entry.superclass
    }
    return chain
  }
}

extension Array {
  fileprivate subscript(safe index: Int) -> Element? {
    indices.contains(index) ? self[index] : nil
  }
}

// MARK: - Reader

package struct TypedStreamReader {

  /// How deeply objects, arrays and structs may nest. A message body nests four or five deep
  /// (an attributed string, its dictionary, a value, a number); this is far past that and far
  /// short of exhausting the stack on a crafted archive.
  package static let maximumDepth = 64

  /// Total values one archive may parse or expand into. Bounds both zero-byte/shared-encoding
  /// amplification in `TypedStreamReader` and DAG ("billion laughs") back-reference expansion
  /// in `TypedStreamFoundation`.
  package static let maximumValues = 65_536

  // The head byte's reserved values, as signed bytes. Anything outside -128...-111 is a
  // literal single-byte integer, which is why a small integer costs one byte.
  private static let tagInteger2: Int8 = -127
  private static let tagInteger4: Int8 = -126
  /// Measured from `NSArchiver`: a value past 32 bits. Listed nowhere else, and needed for
  /// any 64-bit number.
  private static let tagInteger8: Int8 = -121
  private static let tagFloatingPoint: Int8 = -125
  private static let tagNew: Int8 = -124
  private static let tagNil: Int8 = -123
  private static let tagEndOfObject: Int8 = -122
  private static let tagRange: ClosedRange<Int8> = -128 ... -111
  /// Reference numbers start one past the last tag, so the first 238 fit in the head byte.
  private static let firstReference: Int64 = -110

  private let bytes: [UInt8]
  private var position = 0
  private var littleEndian = true
  private var sharedStrings: [Data] = []
  private var entries: [TypedStreamEntry] = []
  private var depth = 0
  private var valueCount = 0

  /// Parses a whole archive. Throws `TypedStreamError` on anything malformed or truncated.
  package static func read(_ data: Data) throws -> TypedStreamArchive {
    var reader = TypedStreamReader(bytes: [UInt8](data))
    return try reader.readArchive()
  }

  private init(bytes: [UInt8]) { self.bytes = bytes }

  private mutating func readArchive() throws -> TypedStreamArchive {
    let version = try readInteger(signed: false)
    guard version == 4 else { throw TypedStreamError("streamer version \(version) is not 4") }
    let signatureLength = try readInteger(signed: false)
    guard signatureLength == 11 else { throw TypedStreamError("the signature is not 11 bytes") }
    switch String(decoding: try take(11), as: UTF8.self) {
    case "streamtyped": littleEndian = true
    case "typedstream": littleEndian = false
    default: throw TypedStreamError("the signature is not a typedstream signature")
    }
    _ = try readInteger(signed: false)  // the system version; every Mac writes 1000

    var groups: [TypedStreamGroup] = []
    while position < bytes.count {
      groups.append(try readGroup(head: try readHead()))
    }
    return TypedStreamArchive(groups: groups, entries: entries)
  }

  // MARK: Primitives

  private var remaining: Int { bytes.count - position }

  private mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
    guard count >= 0, count <= remaining else {
      throw TypedStreamError("a value runs past the end of the archive")
    }
    defer { position += count }
    return bytes[position..<position + count]
  }

  private mutating func readHead() throws -> Int8 {
    Int8(bitPattern: try take(1).first!)
  }

  private mutating func readFixed(_ width: Int) throws -> UInt64 {
    let slice = try take(width)
    let ordered = littleEndian ? Array(slice.reversed()) : Array(slice)
    return ordered.reduce(0) { $0 << 8 | UInt64($1) }
  }

  private mutating func readInteger(signed: Bool, head given: Int8? = nil) throws -> Int64 {
    let head = try given ?? readHead()
    if !Self.tagRange.contains(head) {
      return signed ? Int64(head) : Int64(UInt8(bitPattern: head))
    }
    switch head {
    case Self.tagInteger2:
      let raw = UInt16(try readFixed(2))
      return signed ? Int64(Int16(bitPattern: raw)) : Int64(raw)
    case Self.tagInteger4:
      let raw = UInt32(try readFixed(4))
      return signed ? Int64(Int32(bitPattern: raw)) : Int64(raw)
    case Self.tagInteger8:
      // Kept as its bit pattern: an unsigned value past `Int64.max` reads back negative, as
      // it does in `NSNumber`'s own 64-bit accessor.
      return Int64(bitPattern: try readFixed(8))
    default:
      throw TypedStreamError("tag \(head) where an integer belongs")
    }
  }

  private mutating func readFloatingPoint(width: Int, head given: Int8? = nil) throws -> Double {
    let head = try given ?? readHead()
    guard head == Self.tagFloatingPoint else {
      return Double(try readInteger(signed: true, head: head))
    }
    let raw = try readFixed(width)
    return width == 4 ? Double(Float(bitPattern: UInt32(raw))) : Double(bitPattern: raw)
  }

  /// A length, checked against what is left before anything is built from it.
  private mutating func readLength(head: Int8? = nil) throws -> Int {
    let length = try readInteger(signed: false, head: head)
    guard length >= 0, length <= Int64(remaining) else {
      throw TypedStreamError("a length of \(length) runs past the end of the archive")
    }
    return Int(length)
  }

  private mutating func readUnsharedString(head given: Int8? = nil) throws -> Data? {
    let head = try given ?? readHead()
    if head == Self.tagNil { return nil }
    return Data(try take(try readLength(head: head)))
  }

  private mutating func readSharedString(head given: Int8? = nil) throws -> Data? {
    let head = try given ?? readHead()
    switch head {
    case Self.tagNil:
      return nil
    case Self.tagNew:
      guard let string = try readUnsharedString() else {
        throw TypedStreamError("a shared string is nil")
      }
      sharedStrings.append(string)
      return string
    default:
      let index = try reference(head: head)
      guard sharedStrings.indices.contains(index) else {
        throw TypedStreamError("a shared string reference points nowhere")
      }
      return sharedStrings[index]
    }
  }

  private mutating func reference(head: Int8) throws -> Int {
    let (index, overflow) = try readInteger(signed: true, head: head)
      .subtractingReportingOverflow(Self.firstReference)
    guard !overflow, index >= 0, index < Int64(Int32.max) else {
      throw TypedStreamError("a reference number is out of range")
    }
    return Int(index)
  }

  /// A back-reference into the shared table, which must already hold the entry.
  private mutating func entryReference(head: Int8) throws -> Int {
    let index = try reference(head: head)
    guard entries.indices.contains(index) else {
      throw TypedStreamError("a reference points past the entries read so far")
    }
    return index
  }

  // MARK: Structure

  private mutating func nested<T>(_ body: (inout Self) throws -> T) throws -> T {
    guard depth < Self.maximumDepth else { throw TypedStreamError("the archive nests too deeply") }
    depth += 1
    defer { depth -= 1 }
    return try body(&self)
  }

  private mutating func readGroup(head: Int8) throws -> TypedStreamGroup {
    guard let encodingBytes = try readSharedString(head: head) else {
      throw TypedStreamError("a group has no type encoding")
    }
    let encodings = try TypedStreamEncoding.split(String(decoding: encodingBytes, as: UTF8.self))
    var values: [TypedStreamValue] = []
    for encoding in encodings {
      values.append(try readValue(encoding))
    }
    return TypedStreamGroup(encodings: encodings, values: values)
  }

  private mutating func readValue(_ encoding: String) throws -> TypedStreamValue {
    valueCount += 1
    guard valueCount <= Self.maximumValues else {
      throw TypedStreamError("the archive holds too many values")
    }
    switch encoding {
    // A char is always one literal byte: the head tags do not apply to it.
    case "c": return .integer(Int64(Int8(bitPattern: try take(1).first!)))
    case "C", "B": return .integer(Int64(try take(1).first!))
    case "s", "i", "l", "q": return .integer(try readInteger(signed: true))
    // The writer stores every integer in its shortest SIGNED form, so `UInt64.max` is the one
    // byte `0xFF`: an unsigned value is read signed and then cut to its width, which is what
    // `NSUnarchiver` answers (measured: `UInt64.max` reads back as -1 through `int64Value`).
    case "S": return .integer(Int64(UInt16(truncatingIfNeeded: try readInteger(signed: true))))
    case "I", "L": return .integer(Int64(UInt32(truncatingIfNeeded: try readInteger(signed: true))))
    case "Q": return .integer(try readInteger(signed: true))
    case "f": return .float(try readFloatingPoint(width: 4))
    case "d": return .float(try readFloatingPoint(width: 8))
    case "+": return try readUnsharedString().map(TypedStreamValue.bytes) ?? .nil
    case "%", ":": return try readSharedString().map(TypedStreamValue.bytes) ?? .nil
    case "*": return try readCString()
    case "#": return try readClass(head: try readHead())
    case "@": return try nested { try $0.readObject() }
    case "!": return .ignored
    default: break
    }
    if encoding.hasPrefix("[") {
      let (count, element) = try TypedStreamEncoding.array(encoding)
      if element == "c" || element == "C" {
        return .bytes(Data(try take(count)))
      }
      // Every element but `!` reads at least one byte, so a count past the bytes left is a
      // lie, refused before it can spin.
      guard element != "!", count <= remaining else {
        throw TypedStreamError("an array claims more elements than the archive holds")
      }
      return try nested { reader in
        var elements: [TypedStreamValue] = []
        elements.reserveCapacity(min(count, Self.maximumValues))
        for _ in 0..<count {
          let before = reader.position
          elements.append(try reader.readValue(element))
          // Empty structs (`{}`), structs of ignored fields, and zero-length nested arrays
          // consume no bytes, which otherwise lets nested `[N[N{}]]` spin past `remaining`.
          if count > 1, reader.position == before {
            throw TypedStreamError("an array element consumes no bytes")
          }
        }
        return .array(elements)
      }
    }
    if encoding.hasPrefix("{") {
      let fields = try TypedStreamEncoding.structFields(encoding)
      return try nested { reader in
        .structure(try fields.map { try reader.readValue($0) })
      }
    }
    throw TypedStreamError("unknown type encoding `\(encoding)`")
  }

  private mutating func readCString() throws -> TypedStreamValue {
    let head = try readHead()
    switch head {
    case Self.tagNil:
      return .nil
    case Self.tagNew:
      guard let string = try readSharedString() else {
        throw TypedStreamError("a C string is nil")
      }
      entries.append(.cString(string))
      return .entry(entries.count - 1)
    default:
      let index = try entryReference(head: head)
      guard case .cString = entries[index] else {
        throw TypedStreamError("a C string reference points at something else")
      }
      return .entry(index)
    }
  }

  /// A class, as a chain of literal classes ending in nil or a reference. Every literal class
  /// in the chain gets a table entry, in the order the chain is written.
  private mutating func readClass(head first: Int8) throws -> TypedStreamValue {
    var literals: [(name: String, version: Int64)] = []
    var head = first
    while head == Self.tagNew {
      guard literals.count < Self.maximumDepth else {
        throw TypedStreamError("a superclass chain is too long")
      }
      guard let name = try readSharedString() else { throw TypedStreamError("a class has no name") }
      literals.append((String(decoding: name, as: UTF8.self), try readInteger(signed: true)))
      head = try readHead()
    }
    var superclass: Int?
    if head != Self.tagNil {
      superclass = try entryReference(head: head)
      guard case .class = entries[superclass!] else {
        throw TypedStreamError("a class reference points at something else")
      }
    }
    guard !literals.isEmpty else { return superclass.map(TypedStreamValue.entry) ?? .nil }

    // Entries are numbered in stream order, most derived first, but each one's superclass is
    // the NEXT literal, so the indices are reserved before the chain is linked.
    let base = entries.count
    for (offset, literal) in literals.enumerated() {
      let next = offset + 1 < literals.count ? base + offset + 1 : superclass
      entries.append(
        .class(TypedStreamClass(name: literal.name, version: literal.version, superclass: next)))
    }
    return .entry(base)
  }

  private mutating func readObject() throws -> TypedStreamValue {
    let head = try readHead()
    switch head {
    case Self.tagNil:
      return .nil
    case Self.tagNew:
      // The object's number is taken BEFORE its class and contents are read, which is the
      // order the writer numbered it in.
      let index = entries.count
      entries.append(.pending)
      guard case .entry(let classIndex) = try readClass(head: try readHead()) else {
        throw TypedStreamError("an object has no class")
      }
      var groups: [TypedStreamGroup] = []
      var next = try readHead()
      while next != Self.tagEndOfObject {
        groups.append(try readGroup(head: next))
        next = try readHead()
      }
      entries[index] = .object(classIndex: classIndex, groups: groups)
      return .entry(index)
    default:
      let index = try entryReference(head: head)
      switch entries[index] {
      case .object, .pending: return .entry(index)
      default: throw TypedStreamError("an object reference points at something else")
      }
    }
  }
}

// MARK: - Type encodings

/// The subset of Objective-C type-encoding syntax a typedstream group uses.
enum TypedStreamEncoding {

  /// Splits a group's encoding string into one encoding per value: `"ii"` is two values,
  /// `"{_NSRange=QQ}"` one.
  static func split(_ encodings: String) throws -> [String] {
    let characters = Array(encodings)
    var result: [String] = []
    var start = 0
    while start < characters.count {
      let end = try endOfEncoding(characters, from: start)
      result.append(String(characters[start..<end]))
      start = end
    }
    guard !result.isEmpty else { throw TypedStreamError("a group's type encoding is empty") }
    return result
  }

  private static func endOfEncoding(_ characters: [Character], from start: Int) throws -> Int {
    var depth = 0
    var index = start
    while index < characters.count {
      switch characters[index] {
      case "[", "{", "(":
        depth += 1
        guard depth <= TypedStreamReader.maximumDepth else {
          throw TypedStreamError("a type encoding nests too deeply")
        }
      case "]", "}", ")":
        depth -= 1
        guard depth >= 0 else { throw TypedStreamError("a type encoding is unbalanced") }
      default:
        break
      }
      index += 1
      if depth == 0 { return index }
    }
    throw TypedStreamError("a type encoding is unterminated")
  }

  /// `[12c]` → (12, "c").
  static func array(_ encoding: String) throws -> (count: Int, element: String) {
    let inner = encoding.dropFirst().dropLast()
    guard encoding.hasSuffix("]") else { throw TypedStreamError("an array encoding is unclosed") }
    let digits = inner.prefix { $0.isASCII && $0.isNumber }
    let element = String(inner.dropFirst(digits.count))
    guard let count = Int(digits), !element.isEmpty, try split(element).count == 1 else {
      throw TypedStreamError("an array encoding is malformed")
    }
    return (count, element)
  }

  /// `{_NSRange=QQ}` → ["Q", "Q"]. The name, if any, is not needed to read the fields.
  static func structFields(_ encoding: String) throws -> [String] {
    guard encoding.hasSuffix("}") else { throw TypedStreamError("a struct encoding is unclosed") }
    let inner = String(encoding.dropFirst().dropLast())
    // A name ends at an `=` that comes before any nested type; with no such `=` there is no
    // name, and the whole of it is fields.
    let nameEnd = inner.firstIndex { "={[(".contains($0) }
    let fields =
      nameEnd.map { inner[$0] == "=" ? String(inner[inner.index(after: $0)...]) : inner } ?? inner
    return fields.isEmpty ? [] : try split(fields)
  }
}
