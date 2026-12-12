//  RequestBodies
//  JSON request bodies the document describes in full, read off each route's declaration.
//
//  Every other schema in the document is INFERRED from recorded fixtures, which is the right
//  default for a SHAPE: a schema derived from a real payload cannot describe a field the
//  server does not actually accept. It is no use at all for the other half of the question.
//  An inferred body names the fields one recording happened to carry, types them, and says
//  nothing about what any of them mean, which value to send, or which of them decide what
//  comes back — and it carries no example, because a recording is not one. A client author
//  reading `{"category": "integer"}` knows the field exists and still cannot use the route.
//
//  So every write route documents its body, with a description per field and a sample a
//  reader can copy. A route with a `RouteInput` documents it THERE: its `.body` fields are the
//  properties and its `BodyDocumentation` the summary and samples, so the document describes
//  the fields the handler reads through. Nothing here is written by hand: a body the document
//  describes is a route's declaration, and `RouteInputCoverageTests` fails the build on a
//  route with a request and no declaration. Three rules keep it honest, all enforced by
//  `RequestBodyTests`:
//
//  1. A declaration WINS over an inferred body, because it is the more complete description:
//     but for a route that does have a fixture it must be a SUPERSET of what was inferred.
//     That makes a declaration able to add a field the reference never had, and unable to
//     quietly drop one that was really recorded.
//  2. Every property carries a description, and every body carries an `example`. The example
//     is the point of the exercise: it is what a client author copies.
//  3. A route that takes NO body says so (`BodyDocumentation.none`), and the reason is emitted
//     into the operation's description. "This route has no input" and "nobody documented
//     this route" are indistinguishable otherwise, and the difference is what the reader came
//     for.
//
//  A file upload and a raw body are declared on the route the same way
//  (`BodyDocumentation.form` and `.raw`), and emitted by `OpenAPIDocument`. This file holds
//  the declaration model, the table, the bodyless routes and the schema emission.
//
//  See `docs/api/README.md` § Request bodies.

import BBHTTPAPI
import BBRouteContract

package enum RequestBodies {

  // MARK: - The declaration model

  /// A property's shape and a described property: the vocabulary is `InputSchema` and
  /// `InputProperty`, beside the request fields that are documented with it.
  package typealias Schema = InputSchema
  package typealias Property = InputProperty

  /// One named sample; see `BodyExample`.
  package typealias Example = BodyExample

  package struct Body: Sendable {
    package let summary: String
    package let properties: [Property]
    /// What a caller can copy and send. Never empty.
    ///
    /// A single entry is rendered as the media type's `example`, several as its `examples`
    /// map: the two are mutually exclusive in OpenAPI, and emitting `example` for the common
    /// case keeps every other route's output unchanged.
    package let examples: [Example]
    /// False where every field is optional, so the route works with no body at all.
    package let isRequired: Bool
    /// True where the body is an ARRAY of the object `properties` describes.
    ///
    /// The three contact write routes are batch routes and their bodies are arrays:
    /// `ContactHandlers.entries(in:)` reads the top level as a list and wraps a bare object
    /// into a one-element one. Documenting them as objects would be a declaration that WINS
    /// over the recorded array schema and describes a body no client sends, which is the one
    /// way this table can be worse than no table at all.
    package let isBatch: Bool

    /// The first sample, which is the one a reader meets first.
    package var example: OrderedJSON { examples[0].value }

    package init(
      summary: String, properties: [Property], example: OrderedJSON, required: Bool = true,
      batch: Bool = false
    ) {
      self.init(
        summary: summary, properties: properties,
        examples: [Example("default", summary, nil, example)], required: required, batch: batch)
    }

    package init(
      summary: String, properties: [Property], examples: [Example], required: Bool = true,
      batch: Bool = false
    ) {
      self.summary = summary
      self.properties = properties
      self.examples = examples
      self.isRequired = required
      self.isBatch = batch
    }
  }

  // MARK: - The tables

  /// Every documented JSON body, keyed by handler, from each route's input.
  ///
  /// A property a v1 rule marks required is documented as required, whatever its field says:
  /// where the reference validates, its rules decide.
  package static let byHandler: [HandlerID: Body] = declared { input in
    guard case .json(let doc) = input.body else { return nil }
    return Body(
      summary: doc.summary,
      properties: input.fields(in: .body).map {
        Property(
          $0.name, $0.schema, $0.description,
          required: $0.isRequired || $0.rules.contains { $0 == .required || $0 == .present })
      },
      examples: doc.examples, required: doc.isRequired, batch: doc.isBatch)
  }

  /// Write routes that take NO body, and why, from each route's input
  /// (`BodyDocumentation.none`).
  ///
  /// Declared rather than left out, because "this route has no documented input" and "nobody
  /// has documented this route" look identical in the emitted file — and the reason is
  /// EMITTED, as a sentence in the operation's description, so a reader asking "what do I
  /// send here?" is answered rather than left to infer it from an absence. Every write route
  /// has to appear in one table or the other; `RequestBodyTests` fails the build otherwise.
  ///
  /// Each entry is read by a client author, so it says what the route does with what it
  /// already has — the path, a query parameter — rather than merely asserting that the body
  /// is empty.
  package static let bodyless: [HandlerID: String] = declared { input in
    guard case .none(let reason) = input.body else { return nil }
    return reason
  }

  /// What each route's `RouteInput` says about its body, by handler, where it says it.
  static func declared<Value>(_ read: (RouteInput) -> Value?) -> [HandlerID: Value] {
    var result: [HandlerID: Value] = [:]
    for entry in RouteCatalog.routes where result[entry.route.handlerID] == nil {
      guard let input = entry.route.input, let value = read(input) else { continue }
      result[entry.route.handlerID] = value
    }
    return result
  }

  /// What each route's `ResponseDeclaration` says, by handler, where it says it.
  static func declaredResponses<Value>(_ read: (ResponseDeclaration) -> Value?)
    -> [HandlerID: Value]
  {
    var result: [HandlerID: Value] = [:]
    for entry in RouteCatalog.routes where result[entry.route.handlerID] == nil {
      guard let declaration = entry.route.response, let value = read(declaration) else {
        continue
      }
      result[entry.route.handlerID] = value
    }
    return result
  }

  // MARK: - Emission

  /// The declaration as an OpenAPI schema.
  ///
  /// A batch body is the same object wrapped in an array, with the summary moved out to the
  /// array so a reader meets it before the element's fields rather than inside them.
  /// - Parameter validation: the route's rule set when the reference validates its body,
  ///   which then decides what is required and what values are allowed. The declarations
  ///   here say the same thing a second time, and two tables kept by hand had already come
  ///   apart: `tempGuid` and `method` on `POST /message/text` were required here and are not
  ///   to the server.
  package static func schema(for body: Body, validation: ValidationRuleSet? = nil) -> OrderedJSON {
    let rules = validation.map { set in
      Dictionary(set.fields.map { ($0.field, $0.rules) }, uniquingKeysWith: +)
    }
    func isRequired(_ property: Property) -> Bool {
      guard let rules else { return property.isRequired }
      return rules[property.name]?.contains { $0 == .required || $0 == .present } ?? false
    }
    func allowed(_ property: Property) -> [String]? {
      for case .inList(let values) in rules?[property.name] ?? [] { return values }
      return nil
    }
    let required = body.properties.filter(isRequired)
    let object = OrderedJSON.obj([
      ("type", .string("object")),
      ("description", body.isBatch ? nil : .string(body.summary)),
      (
        "properties",
        .object(
          body.properties.map { property in
            (
              property.name,
              schema(for: property.schema, property.description, allowed: allowed(property))
            )
          })
      ),
      ("required", required.isEmpty ? nil : .array(required.map { .string($0.name) })),
    ])
    guard body.isBatch else { return object }
    return .obj([
      ("type", .string("array")),
      ("description", .string(body.summary)),
      ("items", object),
    ])
  }

  static func schema(for schema: Schema, _ description: String, allowed: [String]? = nil)
    -> OrderedJSON
  {
    switch schema {
    case .array(let element):
      return .obj([
        ("type", .string("array")),
        ("description", .string(description)),
        ("items", self.schema(for: element, "")),
      ])
    case .object(let properties):
      return .obj([
        ("type", .string("object")),
        ("description", description.isEmpty ? nil : .string(description)),
        (
          "properties",
          .object(properties.map { ($0.name, self.schema(for: $0.schema, $0.description)) })
        ),
        (
          "required",
          properties.contains(where: \.isRequired)
            ? .array(properties.filter(\.isRequired).map { .string($0.name) }) : nil
        ),
      ])
    case .map(let value):
      // Keys that are data: any name, every value of one shape.
      return .obj([
        ("type", .string("object")),
        ("description", description.isEmpty ? nil : .string(description)),
        ("additionalProperties", self.schema(for: value, "")),
      ])
    default:
      return .obj([
        ("type", schema.typeName.map(OrderedJSON.string)),
        ("description", description.isEmpty ? nil : .string(description)),
        ("enum", allowed.map { .array($0.map(OrderedJSON.string)) }),
      ])
    }
  }
}
