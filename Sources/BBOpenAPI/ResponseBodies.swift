//  ResponseBodies
//  The `data` each v2 route declares it answers with, as the document describes it: a view
//  read off the route table, like `MultipartBodies` and `RawBodies`. Nothing here is written by
//  hand.
//
//  Every v2 route declares its answer (`RouteDefinition.response`, held by
//  `ResponseBodyTests`), so its schema is GENERATED from the `ResponseShape` the handler sends
//  and cannot disagree with its payload; a route that degrades declares each shape it can
//  answer with (`ResponseDeclaration.oneOf`). The declarations with no shape are described from
//  what they promise: `.empty` as `data: null`, and `.entity`/`.entityList` with the schema
//  recorded for the v1 route that answers with the same row, which reuses that evidence rather
//  than transcribing fifty message fields by hand and cannot drift from what the shared
//  serializer emits.
//
//  A declaration wins over a recording of the same route: the type IS what the handler
//  sends, and a recording is one answer. The recording is not thrown away; it becomes the
//  check (`ResponseBodyTests`): every key a recorded v2 answer carries has to be a field its
//  declaration describes, at the same type.

import BBHTTPAPI
import BBRouteContract

package enum ResponseBodies {

  package typealias Schema = RequestBodies.Schema
  package typealias Property = RequestBodies.Property

  /// What a route's `data` is.
  package enum Kind: Sendable {
    /// A JSON object of one shape.
    case object
    /// A JSON array whose elements have one shape.
    case list
    /// One of several shapes, because the route answers differently depending on what it
    /// could reach (`sticker.save` on a Mac without Full Disk Access).
    case oneOf
    /// `null`: the route did the thing and has nothing to report.
    case empty
    /// One row of a v1 entity, described by the schema recorded for it.
    case entity(ResponseEntity)
    /// An array of rows of a v1 entity.
    case entityList(ResponseEntity)
  }

  /// One of the shapes a route can answer with, read off its `ResponseShape`.
  package struct Variant: Sendable {
    /// What has to be true for the route to answer with this shape: the route's summary for
    /// a route with one shape, the variant's condition for one that degrades.
    package let summary: String
    /// The whole of what the shape encodes: an object with fields, or a map.
    package let schema: Schema
    /// A real answer, encoded by the same code the route runs.
    package let example: OrderedJSON

    /// The shape's fields; empty for one whose keys are data (a map).
    package var properties: [Property] {
      if case .object(let properties) = schema { return properties }
      return []
    }
  }

  package struct Body: Sendable {
    package let summary: String
    package let kind: Kind
    /// Each shape the route can answer with; none for an empty or entity answer.
    package let variants: [Variant]

    /// The example the document shows beside the schema: the shape's own, as an array for
    /// a listing. Absent for an entity, whose recorded schema already shows it, and for a
    /// route with several shapes, whose examples sit on each.
    package var example: OrderedJSON? {
      switch kind {
      case .object: variants.first?.example
      case .list: variants.first.map { .array([$0.example]) }
      case .empty: .null
      case .oneOf, .entity, .entityList: nil
      }
    }
  }

  /// Every declared response, by handler.
  package static let byHandler: [HandlerID: Body] = RequestBodies.declaredResponses(body(for:))

  /// The `data` a declaration describes, or nil for one with no envelope (`.bytes`,
  /// `.noContent`, `.jsonRPC`), which the document describes from the declaration directly.
  static func body(for declaration: ResponseDeclaration) -> Body? {
    func variant(_ shape: any ResponseShape.Type, _ summary: String) -> Variant {
      Variant(summary: summary, schema: shape.schema, example: example(shape))
    }
    switch declaration {
    case .object(let shape, let summary):
      return Body(summary: summary, kind: .object, variants: [variant(shape, summary)])
    case .list(let shape, let summary):
      return Body(summary: summary, kind: .list, variants: [variant(shape, summary)])
    case .oneOf(let variants, let summary):
      return Body(
        summary: summary, kind: .oneOf,
        variants: variants.map { variant($0.shape, $0.condition) })
    case .empty(let summary):
      return Body(summary: summary, kind: .empty, variants: [])
    case .entity(let entity, let summary):
      return Body(summary: summary, kind: .entity(entity), variants: [])
    case .entityList(let entity, let summary):
      return Body(summary: summary, kind: .entityList(entity), variants: [])
    case .bytes, .noContent, .jsonRPC:
      return nil
    }
  }

  private static func example<Shape: ResponseShape>(_ shape: Shape.Type) -> OrderedJSON {
    ResponseEncoding.encode(Shape.example).ordered
  }

  /// The v1 route whose recorded `data` describes an entity, one row or a listing of them.
  static func recordedSource(of entity: ResponseEntity, list: Bool) -> HandlerID {
    switch entity {
    case .message: list ? .messageQuery : .messageSendText
    case .chat: list ? .chatQuery : .chatFind
    }
  }

  /// The declaration as the schema for `data`. An entity's is the schema recorded for it
  /// (`recordedSource(of:list:)`), nil when nothing is recorded.
  package static func schema(for body: Body) -> OrderedJSON? {
    switch body.kind {
    case .empty:
      return .obj([("type", .string("null")), ("description", .string(body.summary))])
    case .entity(let entity):
      return OpenAPIDocument.recordedResponse(of: recordedSource(of: entity, list: false))
    case .entityList(let entity):
      return OpenAPIDocument.recordedResponse(of: recordedSource(of: entity, list: true))
    case .object:
      return body.variants.first.map { element(body.summary, $0.schema) }
    case .list:
      return body.variants.first.map {
        .obj([
          ("type", .string("array")),
          ("description", .string(body.summary)),
          ("items", element("", $0.schema)),
        ])
      }
    case .oneOf:
      // OpenAPI 3.1 `oneOf`. The body's summary describes the route; each variant's
      // describes the condition under which that shape is the answer.
      return .obj([
        ("description", .string(body.summary)),
        ("oneOf", .array(body.variants.map { element($0.summary, $0.schema) })),
      ])
    }
  }

  /// A shape's schema. An array's ELEMENT carries no description of its own: the array
  /// already has one, and an empty `description` on every item is noise in the rendered
  /// document.
  private static func element(_ summary: String, _ schema: Schema) -> OrderedJSON {
    RequestBodies.schema(for: schema, summary)
  }
}
