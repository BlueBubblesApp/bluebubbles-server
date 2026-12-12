//  ResponseEncoding
//  One encoder for a `ResponseShape`, with three outputs: the `JSONValue` the route sends,
//  the same value in key order for the document's example, and the schema.
//
//  One pass, so the three cannot disagree: the schema is what the encoder saw the type write,
//  the example is the type's own example encoded, and the payload is the same code run on a
//  real value. Not `JSONEncoder`: that would go through `Data` and back, and lose what
//  `JSONValue` keeps (an integer stays `.int`, a fraction `.double`), which is the
//  distinction a strict client parser sees.
//
//  The rules (snake_case keys, nil as `null`) are the v2 conventions; `ResponseShape` says why,
//  and names the two departures a shape declares (`keyCasing`, `OmittedWhenNil`).

import BBCore
import Foundation

package enum ResponseEncoding {

  /// What one encoding produced.
  package struct Result {
    /// The payload, as the route sends it.
    package let value: JSONValue
    /// The same payload with its keys in declaration order, for the document.
    package let ordered: OrderedJSON
    /// The fields of a shape encoded as an object, described; empty for anything else.
    package let properties: [InputProperty]
    /// The whole encoding as the document describes it.
    package let schema: InputSchema
  }

  package static func encode(_ shape: some ResponseShape) -> Result {
    let root = Node()
    // `Encodable.encode(to:)` throws only when the encoder does, and this one never does.
    do {
      try shape.encode(to: NodeEncoder(node: root, casing: type(of: shape).keyCasing))
    } catch {
      // swiftlint:disable:next no_precondition_failure - our own shapes cannot fail
      preconditionFailure("a ResponseShape cannot fail to encode: \(error)")
    }
    root.descriptions = type(of: shape).fieldDescriptions
    return Result(
      value: root.value, ordered: root.ordered, properties: root.properties, schema: root.schema)
  }

  /// `first`, with each field's type taken from `other` where `first` sent `null`.
  static func merge(_ first: [InputProperty], _ other: [InputProperty]) -> [InputProperty] {
    let others = Dictionary(other.map { ($0.name, $0) }, uniquingKeysWith: { lhs, _ in lhs })
    return first.map { property in
      guard let alternative = others[property.name] else { return property }
      return InputProperty(
        property.name, merge(property.schema, alternative.schema), property.description,
        required: property.isRequired)
    }
  }

  static func merge(_ first: InputSchema, _ other: InputSchema) -> InputSchema {
    switch (first, other) {
    case (.anything, _): other
    case (.array(let lhs), .array(let rhs)): .array(of: merge(lhs, rhs))
    case (.object(let lhs), .object(let rhs)): .object(properties: merge(lhs, rhs))
    case (.map(let lhs), .map(let rhs)): .map(of: merge(lhs, rhs))
    default: first
    }
  }

  /// `byteCount` → `byte_count`, `contactID` → `contact_id`: a new word at each upper-case
  /// letter after a lower-case one or a digit, and before the last of a run of capitals that
  /// a lower-case letter follows.
  package static func snakeCase(_ name: String) -> String {
    let characters = Array(name)
    var result = ""
    for (index, character) in characters.enumerated() {
      if character.isUppercase, index > 0 {
        let previous = characters[index - 1]
        let next = index + 1 < characters.count ? characters[index + 1] : nil
        if previous.isLowercase || previous.isNumber
          || (previous.isUppercase && next?.isLowercase == true)
        {
          result.append("_")
        }
      }
      result.append(contentsOf: character.lowercased())
    }
    return result
  }
}

// MARK: - The tree the encoder builds

final class Node {
  enum Content {
    case unset
    case scalar(JSONValue)
    case object([(key: String, node: Node)])
    case array([Node])
    /// An `OmittedWhenNil` field with no value: in the schema, never on the wire.
    case omitted
  }

  var content: Content = .unset
  /// The field sentences of the shape this node is, when it is one.
  var descriptions: [String: String] = [:]
  /// An `OmittedWhenNil` field, which the schema lists as not required.
  var isOmissible = false
  /// The documented type of a `DocumentedNull` or a `FreeFormJSON`, which the value itself
  /// cannot show.
  var schemaHint: InputSchema?
  /// A `ResponseMap`: its keys are data, so it documents as a map and has no fields.
  var isMap = false

  /// The fields the wire carries: every one but an omitted one.
  private static func sent(_ fields: [(key: String, node: Node)]) -> [(key: String, node: Node)] {
    fields.filter {
      if case .omitted = $0.node.content { return false }
      return true
    }
  }

  var value: JSONValue {
    switch content {
    case .unset, .omitted: .null
    case .scalar(let value): value
    case .object(let fields):
      .object(
        Dictionary(Self.sent(fields).map { ($0.key, $0.node.value) }, uniquingKeysWith: { $1 }))
    case .array(let elements): .array(elements.map(\.value))
    }
  }

  var ordered: OrderedJSON {
    switch content {
    case .unset, .omitted: .null
    case .scalar(let value): Self.ordered(value)
    case .object(let fields):
      .object(Self.sent(fields).map { (key: $0.key, value: $0.node.ordered) })
    case .array(let elements): .array(elements.map(\.ordered))
    }
  }

  var properties: [InputProperty] {
    guard !isMap, case .object(let fields) = content else { return [] }
    return fields.map { field in
      InputProperty(
        field.key, field.node.schema, descriptions[field.key] ?? "",
        required: !field.node.isOmissible)
    }
  }

  var schema: InputSchema {
    if let schemaHint { return schemaHint }
    return switch content {
    case .unset, .omitted: .anything
    case .scalar(let value): Self.schema(of: value)
    case .object(let fields):
      isMap
        ? .map(of: fields.map(\.node.schema).reduce(.anything, ResponseEncoding.merge))
        : .object(properties: properties)
    case .array(let elements): .array(of: elements.first?.schema ?? .anything)
    }
  }

  /// A `JSONValue` carried whole: its own type, and an array's element type from its first
  /// element. An object's members are not described: they are somebody else's keys.
  private static func schema(of value: JSONValue) -> InputSchema {
    switch value {
    case .bool: .boolean
    case .int, .int64: .integer
    case .double: .number
    case .string: .string
    case .array(let elements): .array(of: elements.first.map(schema(of:)) ?? .anything)
    case .null, .object: .anything
    }
  }

  private static func ordered(_ value: JSONValue) -> OrderedJSON {
    switch value {
    case .null: .null
    case .bool(let flag): .bool(flag)
    case .int(let number): .int(number)
    case .int64(let number): Int(exactly: number).map(OrderedJSON.int) ?? .double(Double(number))
    case .double(let number): .double(number)
    case .string(let text): .string(text)
    case .array(let elements): .array(elements.map(ordered))
    case .object(let fields):
      .object(fields.sorted { $0.key < $1.key }.map { (key: $0.key, value: ordered($0.value)) })
    }
  }
}

// MARK: - The encoder

struct NodeEncoder: Encoder {
  let node: Node
  var codingPath: [any CodingKey] = []
  /// The casing of the shape being encoded, which a nested value that is not a shape keeps.
  var casing: ResponseKeyCasing
  var userInfo: [CodingUserInfoKey: Any] { [:] }

  init(node: Node, codingPath: [any CodingKey] = [], casing: ResponseKeyCasing) {
    self.node = node
    self.codingPath = codingPath
    self.casing = casing
  }

  func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
    if case .object = node.content {} else { node.content = .object([]) }
    return KeyedEncodingContainer(
      KeyedNodeContainer<Key>(node: node, codingPath: codingPath, casing: casing))
  }

  func unkeyedContainer() -> any UnkeyedEncodingContainer {
    if case .array = node.content {} else { node.content = .array([]) }
    return UnkeyedNodeContainer(node: node, codingPath: codingPath, casing: casing)
  }

  func singleValueContainer() -> any SingleValueEncodingContainer {
    SingleValueNodeContainer(node: node, codingPath: codingPath, casing: casing)
  }

  /// Encodes `value` into a fresh node: a `JSONValue` as itself (an embedded entity keeps
  /// its own keys), free-form JSON as itself documented as any JSON, an omissible field as its
  /// value or as nothing, a documented null as `null` with its type, a map with its keys as
  /// given, a shape with its field sentences and its own casing, anything else by its own
  /// `encode`.
  static func node(
    for value: some Encodable, codingPath: [any CodingKey], casing: ResponseKeyCasing
  ) throws -> Node {
    if let field = value as? any OmissibleField {
      guard let present = field.presentValue else {
        let absent = Node()
        absent.content = .omitted
        absent.isOmissible = true
        return absent
      }
      let child = try node(for: present, codingPath: codingPath, casing: casing)
      child.isOmissible = true
      return child
    }
    let child = Node()
    if let raw = value as? JSONValue {
      child.content = .scalar(raw)
      return child
    }
    if let free = value as? FreeFormJSON {
      child.content = .scalar(free.value)
      child.schemaHint = .freeForm
      return child
    }
    if let null = value as? DocumentedNull {
      child.content = .scalar(.null)
      child.schemaHint = null.documented
      return child
    }
    if let map = value as? any MapField {
      child.isMap = true
      var fields: [(key: String, node: Node)] = []
      for entry in map.sortedEntries {
        let value: any Encodable = entry.value
        fields.append(
          (key: entry.key, node: try node(for: value, codingPath: codingPath, casing: casing)))
      }
      child.content = .object(fields)
      return child
    }
    let shape = value as? any ResponseShape
    let own = shape.map { type(of: $0).keyCasing } ?? casing
    try value.encode(to: NodeEncoder(node: child, codingPath: codingPath, casing: own))
    if let shape {
      child.descriptions = type(of: shape).fieldDescriptions
    }
    return child
  }
}

struct KeyedNodeContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
  let node: Node
  var codingPath: [any CodingKey]
  let casing: ResponseKeyCasing

  private func append(_ key: Key, _ child: Node) {
    guard case .object(var fields) = node.content else { return }
    fields.append((key: casing.key(key.stringValue), node: child))
    node.content = .object(fields)
  }

  private func append(_ key: Key, scalar: JSONValue) {
    let child = Node()
    child.content = .scalar(scalar)
    append(key, child)
  }

  mutating func encodeNil(forKey key: Key) throws { append(key, scalar: .null) }
  mutating func encode(_ value: Bool, forKey key: Key) throws { append(key, scalar: .bool(value)) }
  mutating func encode(_ value: String, forKey key: Key) throws {
    append(key, scalar: .string(value))
  }
  mutating func encode(_ value: Double, forKey key: Key) throws {
    append(key, scalar: .double(value))
  }
  mutating func encode(_ value: Float, forKey key: Key) throws {
    append(key, scalar: .double(Double(value)))
  }
  mutating func encode(_ value: Int, forKey key: Key) throws { append(key, scalar: .int(value)) }
  mutating func encode(_ value: Int8, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: Int16, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: Int32, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: Int64, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: UInt, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: UInt8, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: UInt16, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: UInt32, forKey key: Key) throws { try encodeInteger(value, key) }
  mutating func encode(_ value: UInt64, forKey key: Key) throws { try encodeInteger(value, key) }

  private func encodeInteger(_ value: some BinaryInteger, _ key: Key) throws {
    append(key, scalar: Int(exactly: value).map(JSONValue.int) ?? .int64(Int64(clamping: value)))
  }

  mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
    append(key, try NodeEncoder.node(for: value, codingPath: codingPath + [key], casing: casing))
  }

  // A nil optional is `null`, never an absent key: the v2 rule `ResponseShape` states. Every
  // overload is written out because each has a default that SKIPS a nil, and one missed
  // here would leave a key out without a sound.
  mutating func encodeIfPresent(_ value: Bool?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: String?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Double?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Float?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Int?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Int8?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Int16?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Int32?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: Int64?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: UInt?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: UInt8?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: UInt16?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: UInt32?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent(_ value: UInt64?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }
  mutating func encodeIfPresent<T: Encodable>(_ value: T?, forKey key: Key) throws {
    if let value { try encode(value, forKey: key) } else { try encodeNil(forKey: key) }
  }

  mutating func nestedContainer<NestedKey: CodingKey>(
    keyedBy keyType: NestedKey.Type, forKey key: Key
  ) -> KeyedEncodingContainer<NestedKey> {
    let child = Node()
    append(key, child)
    return NodeEncoder(node: child, codingPath: codingPath + [key], casing: casing)
      .container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
    let child = Node()
    append(key, child)
    return NodeEncoder(node: child, codingPath: codingPath + [key], casing: casing)
      .unkeyedContainer()
  }

  mutating func superEncoder() -> any Encoder {
    NodeEncoder(node: node, codingPath: codingPath, casing: casing)
  }
  mutating func superEncoder(forKey key: Key) -> any Encoder {
    let child = Node()
    append(key, child)
    return NodeEncoder(node: child, codingPath: codingPath + [key], casing: casing)
  }
}

struct UnkeyedNodeContainer: UnkeyedEncodingContainer {
  let node: Node
  var codingPath: [any CodingKey]
  let casing: ResponseKeyCasing
  var count: Int {
    guard case .array(let elements) = node.content else { return 0 }
    return elements.count
  }

  private func append(_ child: Node) {
    guard case .array(var elements) = node.content else { return }
    elements.append(child)
    node.content = .array(elements)
  }

  mutating func encodeNil() throws {
    let child = Node()
    child.content = .scalar(.null)
    append(child)
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    append(try NodeEncoder.node(for: value, codingPath: codingPath, casing: casing))
  }

  mutating func nestedContainer<NestedKey: CodingKey>(
    keyedBy keyType: NestedKey.Type
  ) -> KeyedEncodingContainer<NestedKey> {
    let child = Node()
    append(child)
    return NodeEncoder(node: child, codingPath: codingPath, casing: casing)
      .container(keyedBy: keyType)
  }

  mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
    let child = Node()
    append(child)
    return NodeEncoder(node: child, codingPath: codingPath, casing: casing).unkeyedContainer()
  }

  mutating func superEncoder() -> any Encoder {
    NodeEncoder(node: node, codingPath: codingPath, casing: casing)
  }
}

struct SingleValueNodeContainer: SingleValueEncodingContainer {
  let node: Node
  var codingPath: [any CodingKey]
  let casing: ResponseKeyCasing

  mutating func encodeNil() throws { node.content = .scalar(.null) }
  mutating func encode(_ value: Bool) throws { node.content = .scalar(.bool(value)) }
  mutating func encode(_ value: String) throws { node.content = .scalar(.string(value)) }
  mutating func encode(_ value: Double) throws { node.content = .scalar(.double(value)) }
  mutating func encode(_ value: Float) throws { node.content = .scalar(.double(Double(value))) }
  mutating func encode(_ value: Int) throws { node.content = .scalar(.int(value)) }
  mutating func encode(_ value: Int8) throws { integer(value) }
  mutating func encode(_ value: Int16) throws { integer(value) }
  mutating func encode(_ value: Int32) throws { integer(value) }
  mutating func encode(_ value: Int64) throws { integer(value) }
  mutating func encode(_ value: UInt) throws { integer(value) }
  mutating func encode(_ value: UInt8) throws { integer(value) }
  mutating func encode(_ value: UInt16) throws { integer(value) }
  mutating func encode(_ value: UInt32) throws { integer(value) }
  mutating func encode(_ value: UInt64) throws { integer(value) }

  private func integer(_ value: some BinaryInteger) {
    node.content = .scalar(
      Int(exactly: value).map(JSONValue.int) ?? .int64(Int64(clamping: value)))
  }

  mutating func encode<T: Encodable>(_ value: T) throws {
    let child = try NodeEncoder.node(for: value, codingPath: codingPath, casing: casing)
    node.content = child.content
    node.descriptions = child.descriptions
    node.schemaHint = child.schemaHint
    node.isMap = child.isMap
  }
}
