//  ResponseBodyTests
//  Every v2 route declares what it answers with, and no recording contradicts a declaration.
//
//  The schema of a v2 route's `data` is generated from the type it declares, so what is left
//  to rot is the set of routes that declare one, the prose, and the agreement between a
//  declaration and what was actually recorded off a live server. These make each of those a
//  build failure. That the handler sends the declared type is `ResponseDeclarationCheck`'s,
//  on every request a DEBUG build serves; that it sends the bytes it sent before it was a
//  type is `V2ResponsePinTests` and `V2RouteResponsePinTests`.

import BBHTTPAPI
import BBRouteContract
import Testing

@testable import BBOpenAPI

@Suite("Response bodies")
struct ResponseBodyTests {

  @Test("Every v2 route declares what it answers with")
  func v2ResponsesAreDeclared() {
    // The ratchet, at zero. A v2 route without `response:` would reach the document with a
    // schema inferred from one recording, or with none at all, and a handler free to send a
    // hand-built tree nothing checks, which is how sixty-one of them came to be.
    let undeclared = RouteCatalog.routes.filter {
      $0.path.hasPrefix("/api/v2/") && $0.route.response == nil
    }
    #expect(
      undeclared.isEmpty,
      "declare a `response:` on \(undeclared.map { "\($0.route.method.rawValue) \($0.path)" })")
  }

  @Test("No v1 route declares a shape")
  func v1DeclaresNothing() {
    // v1's payloads are the reference's, held by the parity harness against recordings.
    for entry in RouteCatalog.routes where entry.path.hasPrefix("/api/v1/") {
      #expect(
        entry.route.response?.shapes.isEmpty ?? true,
        "\(entry.route.handlerID.rawValue) is v1 and declares a ResponseShape")
    }
  }

  @Test("Every declared response is a handler that exists")
  func handlersExist() {
    let known = Set(RouteCatalog.routes.map(\.route.handlerID))
    for handler in ResponseBodies.byHandler.keys {
      #expect(known.contains(handler), "\(handler.rawValue) is documented but unrouted")
    }
  }

  /// Recordings taken before the route's answer changed, and how the change is covered
  /// instead. Each must still disagree: one that has been re-recorded leaves this list.
  static let staleRecordings: [String: String] = [
    "PUT /api/v2/webhook/:id":
      "recorded before `created` became the ISO string the v1 webhook routes send and before "
      + "`followRedirects` and `hasSigningSecret` were added; the route sends the v1 record, "
      + "which `V2RouteResponsePinTests.webhookMatchesV1` holds"
  ]

  @Test("A recording of a declared route agrees with the declaration")
  func recordingsAgree() {
    // The rule that keeps a declaration honest where evidence exists. A recording is one
    // answer this server gave; every key it carries has to be a field the declaration
    // describes, at the same type, and every field the declaration says is always sent has
    // to be in it. A shape that renamed a field, or a field nothing sends, fails here.
    var compared = 0
    for entry in RouteCatalog.routes {
      guard let body = ResponseBodies.byHandler[entry.route.handlerID], !body.variants.isEmpty,
        let recorded = FixtureSchemas.table[OpenAPIDocument.operationID(for: entry)]?.response
      else { continue }
      compared += 1
      let name = "\(entry.route.method.rawValue) \(entry.path)"
      let element: OrderedJSON
      if case .list = body.kind {
        guard let items = Self.member("items", of: recorded) else {
          Issue.record("\(name) declares a list and recorded \(recorded.serialized())")
          continue
        }
        element = items
      } else {
        element = recorded
      }
      // Any one of the shapes may be the one that was recorded.
      let mismatches = body.variants.map { Self.disagreements(element, $0.schema, at: "") }
      let agrees = mismatches.contains(where: \.isEmpty)
      if Self.staleRecordings[name] != nil {
        #expect(!agrees, "\(name) agrees with its declaration now: take it off `staleRecordings`")
        continue
      }
      guard !agrees else { continue }
      Issue.record("\(name) recorded an answer its declaration does not describe: \(mismatches)")
    }
    #expect(compared >= 20, "only \(compared) declared routes have a recording to compare")
  }

  /// Every way `recorded` (an inferred schema) is not something `declared` can send.
  static func disagreements(
    _ recorded: OrderedJSON, _ declared: InputSchema, at path: String
  ) -> [String] {
    let type = member("type", of: recorded).flatMap { value -> String? in
      if case .string(let text) = value { return text }
      return nil
    }
    switch declared {
    case .object(let properties):
      // `null` is what an optional object sends.
      guard type == nil || type == "object" || type == "null" else {
        return ["\(path) recorded as \(type ?? "?")"]
      }
      guard case .object(let fields)? = member("properties", of: recorded) else { return [] }
      var found: [String] = []
      let declaredNames = Set(properties.map(\.name))
      for field in fields where !declaredNames.contains(field.key) {
        found.append("\(path)\(field.key) is recorded and not declared")
      }
      for property in properties {
        let here = "\(path)\(property.name)"
        guard let field = fields.first(where: { $0.key == property.name }) else {
          if property.isRequired { found.append("\(here) is always sent and was not recorded") }
          continue
        }
        found += disagreements(field.value, property.schema, at: here + ".")
      }
      return found
    case .array(let element):
      guard type == nil || type == "array" || type == "null" else {
        return ["\(path) recorded as \(type ?? "?")"]
      }
      return member("items", of: recorded).map { disagreements($0, element, at: path) } ?? []
    case .map:
      return type == nil || type == "object" ? [] : ["\(path) recorded as \(type ?? "?")"]
    case .anything, .freeForm:
      return []
    case .string, .integer, .number, .boolean:
      // `null` is a value an optional sends; an integer is a number.
      guard let type, type != "null", type != declared.typeName else { return [] }
      if type == "integer", case .number = declared { return [] }
      return ["\(path) recorded as \(type), declared \(declared.typeName ?? "?")"]
    }
  }

  static func member(_ key: String, of schema: OrderedJSON) -> OrderedJSON? {
    guard case .object(let pairs) = schema else { return nil }
    return pairs.first { $0.key == key }?.value
  }

  @Test("A declared response is not also declared binary")
  func jsonAndBinaryAreExclusive() {
    for handler in ResponseBodies.byHandler.keys {
      #expect(
        NonJSONResponses.binary[handler] == nil,
        "\(handler.rawValue) declares both a JSON and a binary response")
    }
  }

  @Test("Every shape has fields, every field a sentence, and every route a summary")
  func fieldsAreSound() {
    for (handler, body) in ResponseBodies.byHandler {
      #expect(body.summary.count > 10, "\(handler.rawValue) has no useful summary")
      switch body.kind {
      case .empty, .entity, .entityList:
        #expect(body.variants.isEmpty, "\(handler.rawValue) declares fields it does not use")
      case .object, .list, .oneOf:
        #expect(!body.variants.isEmpty, "\(handler.rawValue) declares an empty response")
      }
      for variant in body.variants {
        // A shape whose keys are data (a map) has no fields of its own, and says so.
        if case .map = variant.schema { continue }
        #expect(
          !variant.properties.isEmpty, "\(handler.rawValue) declares a shape with no fields")
        for property in variant.properties {
          #expect(
            property.description.count > 10,
            "\(handler.rawValue).\(property.name) has no useful description")
        }
      }
      // A route with alternatives has to say what distinguishes them, or the `oneOf` is a
      // list a client cannot choose from.
      if case .oneOf = body.kind {
        #expect(
          body.variants.count > 1, "\(handler.rawValue) declares oneOf with a single shape")
        for variant in body.variants {
          #expect(
            variant.summary.count > 10,
            "\(handler.rawValue) has a shape that does not say when it applies")
        }
      }
    }
  }

  @Test("Every entity points at a v1 route whose response is actually recorded")
  func entitiesResolve() {
    // The failure this prevents is silent: an entity that resolves to nothing emits a bare
    // envelope, which would look like the route had simply never been declared.
    for entity in ResponseEntity.allCases {
      for list in [false, true] {
        let source = ResponseBodies.recordedSource(of: entity, list: list)
        #expect(
          OpenAPIDocument.recordedResponse(of: source) != nil,
          "\(entity) resolves to \(source.rawValue), which has no recorded response")
      }
    }
  }

  @Test("Every example matches the shape it is an example of")
  func examplesMatchTheirShape() {
    // The example is what a client author copies, so an array route's example has to be an
    // array and an object route's an object, and the object's keys have to be fields this
    // response actually declares.
    for (handler, body) in ResponseBodies.byHandler {
      for variant in body.variants where !variant.properties.isEmpty {
        guard case .object(let members) = variant.example else {
          Issue.record("\(handler.rawValue)'s example is not a JSON object")
          continue
        }
        let declared = Set(variant.properties.map(\.name))
        for key in Set(members.map(\.key)).subtracting(declared) {
          Issue.record("\(handler.rawValue)'s example carries undeclared `\(key)`")
        }
        // A required field missing from the example would teach a client it is optional.
        for property in variant.properties where property.isRequired {
          #expect(
            members.contains { $0.key == property.name },
            "\(handler.rawValue)'s example omits required `\(property.name)`")
        }
      }
      if case .list = body.kind {
        guard case .array(let elements)? = body.example, !elements.isEmpty else {
          Issue.record("\(handler.rawValue) is a list without an array example")
          continue
        }
      }
    }
  }

  @Test("Response bodies reach the emitted document")
  func responsesAreEmitted() throws {
    let document = try OpenAPIDocument.generate().serialized()
    // The field a client cannot work without, and the one most easily lost.
    #expect(document.contains("\"external_uri\""))
    #expect(document.contains("Emoji and Memoji"))
    // A map documents its keys as data, not as the example's.
    #expect(document.contains("\"additionalProperties\""))
    // And an example, so a client sees a real shape rather than a bare schema.
    #expect(document.contains("\"example\""))
  }
}
