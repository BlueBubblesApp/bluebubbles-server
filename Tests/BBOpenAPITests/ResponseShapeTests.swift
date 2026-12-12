//  ResponseShapeTests
//  Every v2 route that declares its `ResponseShape` documents exactly what the type sends.
//
//  The one generic check over every declared shape, replacing a shape test per route: the
//  schema in the document is read off the type, so what is left to get wrong is the prose and
//  the examples, and this holds both. Every key the type encodes has a sentence and no
//  sentence names a key it does not encode, at every depth; every field has a type the
//  examples show; every key is `snake_case`, or `camelCase` on a shape that declares it keeps
//  a v1 entity's casing; and the document emits the generated schema rather than a
//  hand-written one. That the route sends the declared type is `ResponseDeclarationCheck`'s,
//  on every request a DEBUG build serves; that it sends the same bytes it did before it was a
//  shape is `V2ResponsePinTests`'.

import BBCore
import BBHTTPAPI
import BBOpenAPI
import BBRouteContract
import Testing

@Suite("Response shapes")
struct ResponseShapeTests {

  /// Every declared shape, by route: one per `.object` or `.list`, one per variant of a
  /// `.oneOf`, none for `.bytes` or `.noContent`.
  static var declared: [(route: String, shape: any ResponseShape.Type)] {
    RouteCatalog.routes.flatMap { entry -> [(String, any ResponseShape.Type)] in
      let route = "\(entry.route.method.rawValue) \(entry.path)"
      return (entry.route.response?.shapes ?? []).map { (route, $0) }
    }
  }

  /// Every field at every depth, as `path: property`.
  static func walk(_ properties: [InputProperty], at path: String) -> [(String, InputProperty)] {
    properties.flatMap { property -> [(String, InputProperty)] in
      let here = path.isEmpty ? property.name : "\(path).\(property.name)"
      var nested: [(String, InputProperty)] = []
      if case .object(let children) = innermost(property.schema) {
        nested = walk(children, at: here)
      }
      return [(here, property)] + nested
    }
  }

  /// What an array or a map holds, however deep: the schema whose fields are described.
  static func innermost(_ schema: InputSchema) -> InputSchema {
    switch schema {
    case .array(let element), .map(let element): innermost(element)
    default: schema
    }
  }

  @Test("There are declared shapes to check")
  func floor() {
    #expect(Self.declared.count >= 5)
  }

  @Test("Every declared shape is on a v2 route")
  func onlyV2() {
    for (route, _) in Self.declared {
      #expect(route.contains("/api/v2/"), "\(route) is not v2; v1 payloads stay JSONValue")
    }
  }

  @Test("Every encoded key has a sentence, and every sentence a key, at every depth")
  func describedExactly() {
    for (route, shape) in Self.declared {
      for (path, property) in Self.walk(shape.properties, at: "") {
        #expect(
          property.description.count > 5, "\(route): `\(path)` has no useful description")
      }
      // The other direction, per type: a sentence for a key the type does not encode is a
      // field the document would describe and nothing sends.
      let encoded = Set(shape.properties.map(\.name))
      let described = Set(shape.fieldDescriptions.keys)
      #expect(
        described.subtracting(encoded).isEmpty,
        "\(route): sentences for keys never sent: \(described.subtracting(encoded).sorted())")
    }
  }

  @Test("Every field has a type the examples show")
  func everyFieldTyped() {
    for (route, shape) in Self.declared {
      for (path, property) in Self.walk(shape.properties, at: "") {
        // `.freeForm` is typed on purpose: somebody else's document, passed through whole.
        if case .anything = Self.innermost(property.schema) {
          Issue.record(
            "\(route): `\(path)` is null or empty in every example; add one in `otherExamples`")
        }
      }
    }
  }

  @Test("Every key is snake_case, or camelCase where the shape keeps a v1 entity's casing")
  func keyCasing() {
    for (route, shape) in Self.declared {
      for (path, property) in Self.walk(shape.properties, at: "") {
        switch shape.keyCasing {
        case .snakeCase:
          #expect(
            property.name.wholeMatch(of: /[a-z][a-z0-9_]*/) != nil,
            "\(route): `\(path)` is not snake_case")
        case .asDeclared:
          #expect(
            property.name.wholeMatch(of: /[a-z][A-Za-z0-9]*/) != nil,
            "\(route): `\(path)` is not camelCase")
        }
      }
    }
  }

  @Test("The document emits the generated schema, not a hand-written one")
  func documentIsGenerated() {
    for entry in RouteCatalog.routes {
      guard let declaration = entry.route.response else { continue }
      let handler = entry.route.handlerID
      let emitted = ResponseBodies.byHandler[handler]?.variants.map { $0.properties.map(\.name) }
      let expected = declaration.shapes.map { $0.properties.map(\.name) }
      // A declaration with no shape (`.empty`, `.entity`, `.bytes`) emits no fields.
      #expect((emitted ?? []) == expected, "\(handler.rawValue)")
    }
  }

  @Test("An omitted field is absent when nil, present when not, and never required")
  func omission() {
    let bare = FaceTimeLinkResponse(url: "u", groupUUID: nil, name: nil, expiration: nil)
    #expect(bare.json == .object(["url": .string("u")]))
    let full = FaceTimeLinkResponse(url: "u", groupUUID: "g", name: nil, expiration: 5)
    #expect(
      full.json
        == .object(["url": .string("u"), "group_uuid": .string("g"), "expiration": .int(5)]))
    let required = FaceTimeLinkResponse.properties.filter(\.isRequired).map(\.name)
    #expect(required == ["url"])
  }

  @Test("A map keeps its keys as given, in order, and documents them as data")
  func maps() {
    let status = FindMyStatusResponse(
      available: true, provisioned: true, restricted: false, sharingDisabled: false,
      backend: "none", activeDevice: nil,
      features: ResponseMap([
        "zzz_feature": FindMyFeatureResponse(enabled: false, summary: "s", reason: "r"),
        "aCamelKey": FindMyFeatureResponse(enabled: true, summary: "s", reason: "r"),
      ]))
    guard case .object(let fields) = status.json, case .object(let features)? = fields["features"]
    else {
      Issue.record("expected an object of features")
      return
    }
    // Never re-cased: a feature's id is data.
    #expect(Set(features.keys) == ["zzz_feature", "aCamelKey"])
    guard case .object(let members) = ResponseEncoding.encode(status).ordered,
      case .object(let ordered)? = members.first(where: { $0.key == "features" })?.value
    else {
      Issue.record("expected ordered features")
      return
    }
    #expect(ordered.map(\.key) == ["aCamelKey", "zzz_feature"])
    let schema = FindMyStatusResponse.properties.first { $0.name == "features" }?.schema
    guard case .map(.object(let value))? = schema else {
      Issue.record("features is not documented as a map of objects")
      return
    }
    #expect(value.map(\.name) == ["enabled", "summary", "reason"])
    // A map at the root has no fields, and documents as a map.
    guard case .map(.string) = FaceTimeDebugResponse.schema else {
      Issue.record("the debug state is not a map of strings")
      return
    }
    #expect(FaceTimeDebugResponse.properties.isEmpty)
  }

  @Test("Free-form JSON is sent as given and documented as any JSON, not as unknown")
  func freeForm() {
    let payload: JSONValue = .object(["move": .int(3), "board": .array([.null])])
    let message = AppMessageResponse(
      guid: "g", balloonBundleId: nil, appName: nil, appId: nil, sessionId: nil, summary: nil,
      caption: nil, url: nil, payloadJson: FreeFormJSON(payload), payloadFields: nil,
      gamePigeon: nil)
    #expect(message.json["payload_json"] == payload)
    #expect(message.json["game_pigeon"] == nil)
    let schema = AppMessageResponse.properties.first { $0.name == "payload_json" }?.schema
    guard case .freeForm? = schema else {
      Issue.record("payload_json is not documented as free-form")
      return
    }
  }

  @Test("A shape that keeps a v1 entity's casing keeps it at every depth it owns")
  func declaredCasing() {
    let entry = ContactAvatarStateResponse(
      id: "i", hasAvatar: false, avatarHash: nil, updatedAt: nil)
    #expect(
      entry.json
        == .object([
          "id": .string("i"), "hasAvatar": .bool(false), "avatarHash": .null, "updatedAt": .null,
        ]))
    // A `DocumentedNull` is `null` on the wire and typed in the document.
    let address = ContactAddressResponse(address: "a")
    #expect(address.json == .object(["address": .string("a"), "id": .null]))
    let id = ContactAddressResponse.properties.first { $0.name == "id" }
    #expect(id?.schema.typeName == "string")
  }

  @Test("The encoder writes the v2 rules: snake_case keys, nil as null, integers as integers")
  func encoderRules() {
    #expect(ResponseEncoding.snakeCase("byteCount") == "byte_count")
    #expect(ResponseEncoding.snakeCase("contactID") == "contact_id")
    #expect(ResponseEncoding.snakeCase("minimumMacos") == "minimum_macos")
    #expect(ResponseEncoding.snakeCase("data") == "data")
    let row = GenmojiLibraryRowResponse(
      identifier: "I", description: "d", language: nil, createdAt: 5, lastUsedAt: nil,
      shelves: [], stickerIdentifiers: [], sizes: [1])
    guard case .object(let fields) = row.json else {
      Issue.record("expected an object")
      return
    }
    #expect(fields["language"] == .null)
    #expect(fields["created_at"] == .int(5))
    #expect(fields["sizes"] == .array([.int(1)]))
    #expect(fields["sticker_identifiers"] == .array([]))
  }
}
