//  ResponseShape
//  A v2 response's `data`, as a type: what the route answers with, and the schema the
//  document declares for it, from one declaration.
//
//  WHY A TYPE
//  A v2 payload built as a `JSONValue.object([…])` literal and a schema written again by hand
//  are two accounts of one response with nothing joining them, and they disagree without
//  anything noticing: a field documented as optional that the serializer always sends, a
//  field the serializer added that the document never mentions. Encoding a `ResponseShape`
//  is the payload, and encoding its `example` is the schema (`ResponseEncoding`), so a field
//  cannot be in one and not the other. What is left by hand is prose: a sentence per field,
//  which `ResponseShapeTests` requires for every key the type encodes and no other.
//
//  THE WIRE RULES IT ENCODES BY, which are the v2 conventions:
//    - our own keys are `snake_case`: a property `byteCount` is the key `byte_count`;
//    - an optional that is nil is sent as `null`, never left out, so a client sees every key
//      every time and can tell "nothing" from "this server does not send that";
//    - an integer is a JSON integer and a `Double` a JSON number, exactly as `JSONValue`
//      carries them.
//  Two departures are declared where they apply, never inferred, because each is a contract
//  a shipped client already reads:
//    - `keyCasing` `.asDeclared`, for a v2 shape that extends a v1 entity and so keeps the
//      entity's `camelCase` (the v2 contact list and the picture writes);
//    - `@OmittedWhenNil` on a field a route leaves OUT when it has no value, because absent
//      means something there that `null` would not: "this macOS cannot answer" on the chat
//      presentation state, "the link has none" on a FaceTime link.
//  A field that is `null` on every response this server can give (and is a string where the
//  reference has one) is `DocumentedNull`, so its type is still documented. Two field types
//  say what a plain property cannot: `ResponseMap`, an object whose keys are data (a feature
//  flag's id), documented as `additionalProperties` rather than as the example's keys; and
//  `FreeFormJSON`, somebody else's document passed through whole (an iMessage app's payload),
//  documented as any JSON on purpose rather than as a field nobody described.
//
//  WHAT IS NOT A SHAPE, AND IS STILL DECLARED. A v2 route answers with a shape, or with one of
//  the declarations below that has none, and every v2 route says which (`ResponseBodyTests`):
//  `.empty` for a route that did the thing and has nothing to report, `.entity`/`.entityList`
//  for the v1 message or chat row the shared serializer builds (one definition of what a
//  message looks like, held to the reference by the parity harness), `.bytes`, `.noContent`
//  and `.jsonRPC`. None of those is a `JSONValue` the handler assembled.
//
//  v1 never uses this: its payloads are the reference's, transcribed with `JSONValue`'s exact
//  integer handling, and held to the reference by the parity harness instead.

import BBCore
import Foundation

/// A v2 response body, encoded by the v2 rules above.
package protocol ResponseShape: Encodable, Sendable {
  /// A response this route really gave, with every optional present, so the schema can be
  /// read off it. Trimmed where a value is long (`data` in an image).
  static var example: Self { get }
  /// Other real answers, for a field `example` sends as `null`: its type is read from the
  /// first of these that sends a value. A route whose answers differ by what was found
  /// (`detail` on success, `method` on a refusal) needs one of each.
  static var otherExamples: [Self] { get }
  /// One sentence per field, keyed by its wire name (`byte_count`, not `byteCount`).
  static var fieldDescriptions: [String: String] { get }
  /// How a property name becomes a key. `.snakeCase` unless the shape extends a v1 entity.
  static var keyCasing: ResponseKeyCasing { get }
}

extension ResponseShape {
  package static var otherExamples: [Self] { [] }
  package static var keyCasing: ResponseKeyCasing { .snakeCase }

  /// The value as the route sends it.
  package var json: JSONValue { ResponseEncoding.encode(self).value }

  /// The fields, described, with each type read from the examples. Empty for a shape whose
  /// keys are data (`ResponseMap`), which has no fields of its own.
  package static var properties: [InputProperty] {
    ([example] + otherExamples).map { ResponseEncoding.encode($0).properties }
      .reduce(into: [InputProperty]()) { merged, next in
        merged = merged.isEmpty ? next : ResponseEncoding.merge(merged, next)
      }
  }

  /// The whole of what the shape encodes, as the document describes it: an object with
  /// `properties`, or a map.
  package static var schema: InputSchema {
    ([example] + otherExamples).map { ResponseEncoding.encode($0).schema }
      .dropFirst().reduce(ResponseEncoding.encode(example).schema, ResponseEncoding.merge)
  }
}

/// How a shape's property names become its keys.
package enum ResponseKeyCasing: Sendable, Equatable {
  /// `byteCount` → `byte_count`: every key of our own.
  case snakeCase
  /// The property name as written: a shape that extends a v1 entity, whose keys are the
  /// entity's `camelCase` and are already read by shipped clients.
  case asDeclared

  func key(_ name: String) -> String {
    switch self {
    case .snakeCase: ResponseEncoding.snakeCase(name)
    case .asDeclared: name
    }
  }
}

/// A field LEFT OUT of the response when it is nil, rather than sent as `null`.
///
/// Only where absence is the contract: see the header. The document lists the field as not
/// required, which is the one way a schema says "may be absent".
@propertyWrapper
package struct OmittedWhenNil<Value: Encodable & Sendable>: Encodable, Sendable {
  package var wrappedValue: Value?

  package init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }

  /// Outside `ResponseEncoding`, which leaves the key out, a nil encodes as `null`.
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    if let wrappedValue { try container.encode(wrappedValue) } else { try container.encodeNil() }
  }
}

/// What `ResponseEncoding` asks of an `OmittedWhenNil` without knowing its value's type.
protocol OmissibleField {
  var presentValue: (any Encodable)? { get }
}

extension OmittedWhenNil: OmissibleField {
  var presentValue: (any Encodable)? { wrappedValue }
}

/// A field that is `null` on every response this server gives, documented with the type it
/// would have: `id` on a contact's phone number, which is a string where a source has one.
package struct DocumentedNull: Encodable, Sendable {
  let documented: InputSchema

  package init(_ documented: InputSchema) { self.documented = documented }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encodeNil()
  }
}

/// An object whose keys are data rather than fields: a feature flag's id, a diagnostic's
/// name. Encoded with its keys exactly as given (never re-cased) and in sorted order, and
/// documented as `additionalProperties` of the value's type, because the example's keys are
/// one Mac's, not a list a client can rely on.
package struct ResponseMap<Value: Encodable & Sendable>: Encodable, Sendable {
  package let entries: [String: Value]

  package init(_ entries: [String: Value]) { self.entries = entries }

  /// Outside `ResponseEncoding`, a plain object.
  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(entries)
  }
}

/// What `ResponseEncoding` asks of a `ResponseMap` without knowing its value's type.
protocol MapField {
  var sortedEntries: [(key: String, value: any Encodable)] { get }
}

extension ResponseMap: MapField {
  var sortedEntries: [(key: String, value: any Encodable)] {
    entries.sorted { $0.key < $1.key }.map { (key: $0.key, value: $0.value as any Encodable) }
  }
}

/// JSON passed through whole: a document that is somebody else's to shape, such as the
/// payload an iMessage app put in its balloon. Sent exactly as given and documented as any
/// JSON, deliberately.
package struct FreeFormJSON: Encodable, Sendable {
  package let value: JSONValue

  package init(_ value: JSONValue) { self.value = value }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}

/// A v1 entity a v2 route answers with as it is, from the serializer v1 uses: one definition
/// of what a message or a chat looks like, which keeps v1's `camelCase` and is held to the
/// reference by the parity harness. The document describes it with the schema recorded for
/// the v1 route that answers with the same row.
package enum ResponseEntity: String, Sendable, CaseIterable {
  /// A message row, as `POST /api/v1/message/text` answers with one.
  case message
  /// A chat row, as `POST /api/v1/chat/query` answers with them.
  case chat
}

/// One of the shapes a route that DEGRADES can answer with, and when.
package struct ResponseVariant: Sendable {
  package let shape: any ResponseShape.Type
  /// What has to be true for the route to answer with this shape. Written as a condition,
  /// not as a label: "when the sticker store is readable", not "full".
  package let condition: String

  package init(_ shape: any ResponseShape.Type, when condition: String) {
    self.shape = shape
    self.condition = condition
  }
}

/// What a route declares it answers with.
package enum ResponseDeclaration: Sendable {
  /// `data` is one `shape`.
  case object(any ResponseShape.Type, summary: String)
  /// `data` is an array of `shape`, a listing's rows.
  case list(any ResponseShape.Type, summary: String)
  /// `data` is one of several shapes, because the route answers with less when it cannot
  /// reach everything (`sticker.save` on a Mac without Full Disk Access). Without this, a
  /// route that degrades documents whichever shape its author had in mind, and a decoder
  /// generated from the document fails on a response the server legitimately sends.
  case oneOf([ResponseVariant], summary: String)
  /// `data` is left out: the route did the thing and has nothing to report. Declared rather
  /// than left bare, because "answers with nothing" and "nobody documented this" would look
  /// the same in the document.
  case empty(summary: String)
  /// `data` is one row of a v1 entity, from the serializer v1 uses (every v2 send answers
  /// with the message it sent).
  case entity(ResponseEntity, summary: String)
  /// `data` is an array of rows of a v1 entity, a listing's rows.
  case entityList(ResponseEntity, summary: String)
  /// No envelope: the body is bytes of `contentType`. A route that serves a file, an image or
  /// the landing page; a generated client must not try to decode it as JSON.
  case bytes(contentType: String, summary: String)
  /// No body, and a success status that is not 200.
  case noContent(status: Int, summary: String)
  /// No envelope: the route speaks JSON-RPC 2.0, and its status, headers and body are that
  /// protocol's. The MCP route, and nothing else. `status` is the one the document describes:
  /// 200 for the endpoint, 405 for the methods it does not take.
  case jsonRPC(status: Int, summary: String)

  package var isJSONRPC: Bool {
    if case .jsonRPC = self { return true }
    return false
  }

  /// Every shape the route may answer with; empty for one that answers with no shape.
  package var shapes: [any ResponseShape.Type] {
    switch self {
    case .object(let shape, _), .list(let shape, _): [shape]
    case .oneOf(let variants, _): variants.map(\.shape)
    case .empty, .entity, .entityList, .bytes, .noContent, .jsonRPC: []
    }
  }

  package var summary: String {
    switch self {
    case .object(_, let summary), .list(_, let summary), .oneOf(_, let summary),
      .empty(let summary), .entity(_, let summary), .entityList(_, let summary),
      .bytes(_, let summary), .noContent(_, let summary), .jsonRPC(_, let summary):
      summary
    }
  }
}
