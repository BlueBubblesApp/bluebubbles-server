//  V2ParameterParityTests
//  Every v2 input the API document promises is read by the handler that serves it.
//
//  `RequestParameterParityTests` cannot cover v2: it diffs against the Node routers, and v2
//  is the half of this server that has no counterpart there. That left the whole additive
//  surface — polls, Send Later, stickers, app balloons, FindMy, chat controls — with nothing
//  asking the question that found `where`, `addresses`, `extraProperties` and the rest:
//  "this route is handed a parameter and no line of the handler mentions it".
//
//  The second source is the OpenAPI document rather than a list written here, and that is
//  what keeps this from being a tautology. `RequestBodies` and `MultipartBodies` describe what
//  each v2 route ACCEPTS, read off its declared input, authored for client authors and
//  checked into `docs/api/openapi.json`; the handlers are written separately. A field that appears in one and not the other is a promise to
//  clients that nothing keeps — which is exactly what "accepted and ignored" looks like
//  from outside.
//
//  Failing here means one of two things, and both are worth a person's attention: the
//  handler stopped reading something the document offers, or the document offers something
//  that was never built.
//
//  A route with a `RouteInput` is documented FROM its declaration, so for it the question
//  moves to the declaration: every documented input is a declared field, and every declared
//  field is read, by its Swift name, by the code that serves the route (`DeclaredInputReads`).
//  The rest are asked of a string literal in the registering file, and
//  `RouteInputCoverageTests` ratchets how many remain.

import BBCore
import BBHTTPAPI
import BBHandlers
import BBOpenAPI
import BBRouteContract
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("v2 request parameter parity")
struct V2ParameterParityTests {

  static let everyInputRead = PolicyRule(
    rule: "Every v2 input the API document promises is named by the handler that serves the "
      + "route: either the handler stopped reading it, or the document offers something never "
      + "built.",
    fix: "Read the input in the handler, or remove it from docs/api/openapi.json; decide rather "
      + "than silence.",
    home: "CLAUDE.md, "
      + #""A request parameter the server accepts and ignores is worse than one it refuses""#)

  static let resolvableRoutes = PolicyRule(
    rule: "Every documented v2 route resolves to the file that registers its handler, or the "
      + "scan checks nothing for it.",
    fix: "Register the handler with `registry.register(.id)`, or fix the route's path in the "
      + "document.",
    home: "CLAUDE.md, "
      + #""A request parameter the server accepts and ignores is worse than one it refuses""#)

  /// Inputs that are not the handler's to read, with the reason.
  ///
  /// Each is read by a layer the scan does not scope to, or is not a field at all. An entry
  /// is a decision, the same as its v1 counterpart: the name has to be explained, not just
  /// absent.
  static let readElsewhere: Set<String> = [
    // Middleware, not a handler input.
    "password", "guid", "id",
    // Relation lists. Every route spells them differently and the names are asserted where
    // they are parsed (`ChatInterface.Query.parse`, `MessageReader.Query.parse`).
    "with",
    // The multipart file part itself, read by `UploadedFileBody` rather than by name.
    "attachment", "icon", "chunk",
  ]

  /// What the API document says each v2 operation accepts.
  ///
  /// Query parameters and top-level request-body properties, keyed the way the route table
  /// spells a route, so the two can be joined.
  static let documented: [String: Set<String>] = {
    // A document that cannot be read leaves this empty, and the floor in
    // `scanIsReadingSomething` reports it.
    guard let data = try? Data(contentsOf: Repository.url("docs/api/openapi.json")),
      let document = try? JSONValue.parse(data),
      case .object(let paths)? = document["paths"]
    else { return [:] }

    var result: [String: Set<String>] = [:]
    for (path, operations) in paths where path.hasPrefix("/api/v2/") {
      guard case .object(let byMethod) = operations else { continue }
      for (method, operation) in byMethod {
        guard ["get", "post", "put", "delete"].contains(method) else { continue }
        var names: Set<String> = []
        for parameter in operation["parameters"]?.arrayValue ?? []
        where
          parameter["in"]?.stringValue == "query"
        {
          if let name = parameter["name"]?.stringValue { names.insert(name) }
        }
        for (_, media) in (operation["requestBody"]?["content"]).flatMap({
          value -> [String: JSONValue]? in
          guard case .object(let object) = value else { return nil }
          return object
        }) ?? [:] {
          names.formUnion(media["schema"]?["properties"]?.objectKeys ?? [])
        }
        names.subtract(readElsewhere)
        guard !names.isEmpty else { continue }
        // `{guid}` in the document, `:guid` in the route table: one spelling, normalized
        // here rather than in both places.
        let normalized = path.replacing(/\{(\w+)\}/) { ":\($0.output.1)" }
        result["\(method.uppercased()) \(normalized)"] = names
      }
    }
    return result
  }()

  /// Route to the source of the file that registers its handler, the same two hops the v1
  /// suite makes: a route table entry carries a `HandlerID`, `HandlerIDs.swift` relates the
  /// raw id to the Swift property, and a file registers that property.
  ///
  /// Each file's code, comments removed, as the v1 suite reads it. A tree that cannot be read
  /// traps: a static has no caller to throw to, and an empty map would resolve nothing.
  static let handlerSources: [String: String] = {
    var propertyForID: [String: String] = [:]
    let ids = try! SourceScanner.file("Sources/BBHTTPAPI/HandlerIDs.swift").code
    for line in ids.split(separator: "\n") {
      guard let name = line.firstMatch(of: /static let (\w+) = HandlerID\("([^"]+)"\)/) else {
        continue
      }
      propertyForID[String(name.2)] = String(name.1)
    }

    var byProperty: [String: String] = [:]
    for file in try! SourceScanner.swiftFiles(under: "Sources/BBHandlers") {
      let text = file.code
      for match in text.matches(of: /registry\.register\(\.(\w+)\)/) {
        byProperty[String(match.1), default: ""] += RequestMapperSources.withMappers(text)
      }
      for match in text.matches(of: /\(\.(\w+),/) {
        byProperty[String(match.1), default: ""] += RequestMapperSources.withMappers(text)
      }
    }

    // `RouteCatalog.all` rather than `RouteTable.groups`: the v2 surface is the ADDITIVE
    // groups, which `groups` does not contain — it is the Node table and nothing else.
    var result: [String: String] = [:]
    for entry in RouteCatalog.all where entry.group.apiVersion == 2 {
      for route in entry.group.routes {
        let path = RouteTable.path(of: route, in: entry.group)
        guard let property = propertyForID[route.handlerID.rawValue],
          let source = byProperty[property]
        else { continue }
        result["\(route.method.rawValue) \(path)"] = source
      }
    }
    return result
  }()

  /// Each v2 route's declared input, keyed as `documented` is.
  static let inputs: [String: RouteInput] = {
    var result: [String: RouteInput] = [:]
    for entry in RouteCatalog.all where entry.group.apiVersion == 2 {
      for route in entry.group.routes {
        guard let input = route.input else { continue }
        result["\(route.method.rawValue) \(RouteTable.path(of: route, in: entry.group))"] = input
      }
    }
    return result
  }()

  /// The floor: a scan that resolves nothing passes everything.
  @Test("The v2 surface is found, and its handlers resolve")
  func scanIsReadingSomething() {
    #expect(
      Self.documented.count >= 25,
      "the document gave \(Self.documented.count) v2 operations with inputs")
    let unresolved = Self.documented.keys.filter { Self.handlerSources[$0] == nil }.sorted()
    #expect(unresolved.isEmpty, Self.resolvableRoutes.comment(unresolved))
  }

  @Test("Every documented v2 input is named by the handler that serves it")
  func everyDocumentedInputIsRead() {
    var missing: [String] = []
    for (route, names) in Self.documented.sorted(by: { $0.key < $1.key }) {
      guard let source = Self.handlerSources[route] else { continue }
      if let input = Self.inputs[route] {
        let declared = Set(input.entries.filter(\.isReadable).map(\.name))
        for name in names.subtracting(declared).sorted() {
          missing.append("\(route) → \(name) (documented, not declared)")
        }
        for field in DeclaredInputReads.unread(input, handlerCode: source) {
          missing.append("\(route) → \(field) (declared, not read)")
        }
        continue
      }
      for name in names.sorted() where !source.contains("\"\(name)\"") {
        missing.append("\(route) → \(name)")
      }
    }
    #expect(missing.isEmpty, Self.everyInputRead.comment(missing))
  }
}
