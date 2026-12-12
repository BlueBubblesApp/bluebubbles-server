//  OpenAPIDocumentTests
//  What has to stay true about the generated document as the route table grows.
//
//  These assert PROPERTIES, not the document's contents. Pinning the output verbatim would
//  make every route addition fail a test that then gets re-baselined without being read,
//  which is a check that costs work and catches nothing. The committed document plus
//  `bb-openapi emit --check` already covers "did the output change"; what needs asserting
//  here is that the output stays VALID as it changes.

import BBHTTPAPI
import BBOpenAPI
import BBRouteContract
import BBTestCore
import Foundation
import Testing

@Suite("OpenAPI document")
struct OpenAPIDocumentTests {

  @Test("Operation IDs are unique across every route")
  func operationIDsAreUnique() throws {
    // The reason this is not obviously true: handler IDs are deliberately NOT unique, so
    // the naive derivation collides on `chat.addParticipant` and `contact.update`. And v1
    // and v2 both serve `GET /server/alert`, so dropping the version collides too.
    var seen: [String: String] = [:]
    for entry in RouteCatalog.routes {
      let id = OpenAPIDocument.operationID(for: entry)
      let signature = "\(entry.route.method.rawValue) \(entry.path)"
      #expect(seen[id] == nil, "operationId '\(id)': \(seen[id] ?? "") and \(signature)")
      seen[id] = signature
    }
  }

  @Test("Generation succeeds for the whole catalog")
  func generatesWithoutThrowing() throws {
    _ = try OpenAPIDocument.generate()
  }

  @Test("Every tag an operation references is declared, and every parent exists")
  func tagHierarchyIsWellFormed() throws {
    // 3.2 requires a `parent` to name a tag that exists in the document. Nothing enforces
    // that at generation time, and a viewer given a dangling parent either drops the section
    // or renders it detached: visible only by opening the rendered page, which nobody does
    // on a routine change.
    let document = try OpenAPIDocument.generate()
    guard case .object(let root) = document else {
      Issue.record("document root is not an object")
      return
    }

    var declared: Set<String> = []
    var parents: [String] = []
    if case .array(let tags)? = root.first(where: { $0.key == "tags" })?.value {
      for tag in tags {
        guard case .object(let fields) = tag else { continue }
        if case .string(let name)? = fields.first(where: { $0.key == "name" })?.value {
          declared.insert(name)
        }
        if case .string(let parent)? = fields.first(where: { $0.key == "parent" })?.value {
          parents.append(parent)
        }
      }
    }

    for parent in parents {
      #expect(declared.contains(parent), "tag parent '\(parent)' is not declared")
    }
    #expect(declared.contains("v1"))
    #expect(declared.contains("v2"))
  }

  @Test("Tag names are unique per group and version")
  func tagNamesAreUnique() {
    // The name is an identifier, not a label: `Chat` exists in v1 and v2 and they are
    // different endpoint sets, so a collision would merge two sections in every viewer.
    var byName: [String: String] = [:]
    for entry in RouteCatalog.routes {
      let key = "\(entry.group.name)|v\(entry.group.apiVersion)"
      let slug = entry.group.name
        .lowercased()
        .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        .joined(separator: "-")
      let name = entry.group.mountsAtRoot ? slug : "\(slug)-v\(entry.group.apiVersion)"
      if let existing = byName[name] {
        #expect(existing == key, "tag name '\(name)' is shared by \(existing) and \(key)")
      }
      byName[name] = key
    }
  }

  @Test("Output is byte-stable across runs")
  func outputIsDeterministic() throws {
    // The whole reason `OrderedJSON` exists. `JSONValue` would fail this: its object case
    // is a Dictionary, so key order varies between runs and the committed document would
    // report a diff for a table nobody touched.
    let first = try OpenAPIDocument.generate().serialized()
    let second = try OpenAPIDocument.generate().serialized()
    #expect(first == second)
  }

  @Test("The document says nothing about how it is built")
  func noBuildProvenanceLeaks() throws {
    // This document is read by API CONSUMERS: `APIDocsView` renders it inside the app, and
    // whatever viewer someone points at the committed file renders it everywhere else. How
    // it is produced is a contributor's concern; `docs/api/README.md` is where that belongs.
    //
    // It leaked twice before this test existed: an `info.description` opening with "**This
    // document is generated** … by `swift run bb-openapi emit`", and a per-schema note that
    // named the recorded corpus, repeated onto 83 schemas. Both read to an outsider as an
    // admission rather than as the useful caveat they were meant to be.
    //
    // Caveats about what a schema GUARANTEES are still wanted and still there: the rule is
    // to say what the reader can rely on, never the machinery that decided it.
    let serialized = try OpenAPIDocument.generate().serialized().lowercased()
    for term in [
      "swift run", "sources/", "bb-openapi", "regenerate", "do not edit",
      "recorded", "recording", "corpus", "fixture", "inferred", "inference",
      "this document is generated",
    ] {
      #expect(
        !serialized.contains(term),
        "the emitted document contains \"\(term)\": build provenance belongs in docs/api/README.md, not in a published API description"
      )
    }
  }

  @Test("The document claims no authorization model this server cannot enforce")
  func noScopeRequirementIsAdvertised() throws {
    // No operation opens with "Requires the `messages:read` scope" or carries an
    // `x-required-scope`, because the server has no such rule to enforce.
    // `AuthenticationStage.authorize` IS called from the dispatch path, so the check is
    // live rather than dead — but nothing can produce a principal that lacks a
    // scope: the password scheme hard-codes `Scope.all`, and the only other producer reads
    // a device row whose scopes are written once, by the single caller of
    // `DeviceRegistry.register`, which never narrows them. The refusing branch is therefore
    // unreachable under every `auth_mode`, and documenting it would tell a client author to
    // obtain something that can be neither granted nor withheld.
    //
    // This is a RATCHET, not a rule for all time. When a credential can really be issued
    // with fewer scopes than another, the description and the extension should come back —
    // and this test should be deleted in the same change rather than worked around, which
    // is why it names what has to become true first.
    let document = try OpenAPIDocument.generate()
    guard case .object(let root) = document,
      case .object(let paths)? = root.first(where: { $0.key == "paths" })?.value
    else {
      Issue.record("the document has no paths")
      return
    }
    for (path, item) in paths {
      guard case .object(let methods) = item else { continue }
      for (method, operation) in methods {
        guard case .object(let fields) = operation,
          fields.contains(where: { $0.key == "operationId" })
        else { continue }
        let route = "\(method.uppercased()) \(path)"

        let declaresScope = fields.contains { $0.key == "x-required-scope" }
        #expect(
          !declaresScope,
          "\(route) carries x-required-scope, which asserts a rule nothing can enforce")

        guard
          case .string(let description)? = fields.first(where: { $0.key == "description" })?.value
        else { continue }
        #expect(
          !description.lowercased().contains("scope"),
          """
          \(route) describes a scope requirement. Nothing in this server can refuse a \
          request for want of a scope, so the sentence tells a client author to obtain \
          something that cannot be granted or withheld.
          """)
      }
    }
  }

  @Test("Every path parameter is templated into OpenAPI form")
  func pathParametersAreTemplated() throws {
    for entry in RouteCatalog.routes {
      let templated = OpenAPIDocument.templatize(entry.path).path
      #expect(!templated.contains(":"), "\(entry.path) still carries an Express parameter")
    }
  }

  @Test("Templating reports the parameters it substituted")
  func templatizeReportsParameters() {
    let result = OpenAPIDocument.templatize("/api/v1/chat/:guid/:messageGuid")
    #expect(result.path == "/api/v1/chat/{guid}/{messageGuid}")
    #expect(result.parameters == ["guid", "messageGuid"])
  }

  @Test("Duplicate handler IDs still produce distinct operations")
  func duplicateHandlersAreDistinctOperations() throws {
    // `POST :guid/participant` and `POST :guid/participant/add` share a handler on
    // purpose. Both must appear: a client on the older path needs to find it documented.
    let ids = RouteCatalog.routes
      .filter { $0.route.handlerID == .chatAddParticipant }
      .map { OpenAPIDocument.operationID(for: $0) }
    #expect(ids.count == 2)
    #expect(Set(ids).count == 2)
  }
}

@Suite("Route catalog")
struct RouteCatalogTests {

  static let everyGroupListed = PolicyRule(
    rule: "Every group declared on `AdditiveRoutes`, in any `AdditiveRoutes+*.swift` file, is "
      + "in `AdditiveRoutes.all`, the one list the router mounts and the document describes.",
    fix: "Add the group to `AdditiveRoutes.all` in `RouteMounting.swift`, with the "
      + "`MountCondition` that decides whether it is mounted.",
    home: ".claude/docs/api.md, \"`groups` vs `alwaysMounted` vs `AdditiveRoutes`\"")

  /// The catalog documents `AdditiveRoutes.all`, the list the router mounts from, so the
  /// one way to leave a group undocumented is to declare it and leave it out of that list,
  /// which also leaves it unmounted. Counted from the declarations, because a group is a
  /// static property and there is nothing to enumerate them by.
  @Test("Every additive group is in the list the router and the catalog both read")
  func additiveGroupsAreListed() throws {
    // The base file and every family split out of it, so a group declared in a new family
    // file is counted without this test naming the file.
    let family = try SourceScanner.family("Sources/BBHTTPAPI/AdditiveRoutes.swift")
    #expect(family.count > 1, "the additive family files were not found")
    let declared = family.flatMap { $0.text.components(separatedBy: "\n") }.filter {
      $0.hasPrefix("  package static let ") && $0.hasSuffix(" = RouteGroup(")
        || $0.hasPrefix("  package static var ") && $0.hasSuffix(": RouteGroup {")
    }
    #expect(declared.count >= 20, "the group declarations were not found")
    #expect(
      declared.count == AdditiveRoutes.all.count,
      Self.everyGroupListed.comment([
        "\(declared.count) groups are declared on AdditiveRoutes and "
          + "\(AdditiveRoutes.all.count) are listed in AdditiveRoutes.all"
      ]))
    let names = AdditiveRoutes.all.map { "\($0.group.name)|\($0.group.apiVersion)" }
    #expect(Set(names).count == names.count, "a group is listed twice")
  }

  @Test("Availability is derived from the mount condition, then the setting gates")
  func availabilityIsDerived() {
    func availability(of group: RouteGroup) -> String? {
      RouteCatalog.all.first { $0.group.name == group.name }?.availability.id
    }
    #expect(availability(of: AdditiveRoutes.alerts) == Availability.always.id)
    // A capability gate (this Mac's Send Later) is not something to turn on.
    #expect(availability(of: AdditiveRoutes.sendLater) == Availability.always.id)
    #expect(availability(of: AdditiveRoutes.faceTime) == Availability.faceTimeSetting.id)
    #expect(
      availability(of: AdditiveRoutes.faceTimeIncoming) == Availability.faceTimeIncoming.id)
    #expect(availability(of: AdditiveRoutes.findMy) == Availability.findMy.id)
    #expect(availability(of: AdditiveRoutes.findMySharing) == Availability.findMySharing.id)
    #expect(availability(of: AdditiveRoutes.auth) == Availability.tokenAuth.id)
    #expect(availability(of: AdditiveRoutes.hydration) == Availability.nonLegacyCodec.id)
  }

  @Test("The catalog carries the whole v1 table")
  func v1IsComplete() {
    // Filtered by VERSION, not by availability: v2 is mounted for everyone, so `always`
    // covers both tables and only `apiVersion` says which one a route belongs to.
    let cataloged = RouteCatalog.routes.filter {
      $0.group.apiVersion == 1 && !$0.group.mountsAtRoot
    }
    #expect(cataloged.count == RouteTable.mountedRoutes().count)
  }

  @Test("Catalog paths agree with the router's own derivation")
  func pathsMatchRouteTable() {
    for resolved in RouteTable.mountedRoutes() {
      #expect(RouteTable.path(of: resolved.route, in: resolved.group) == resolved.path)
    }
  }
}

@Suite("Ordered JSON")
struct OrderedJSONTests {

  @Test("Key order is preserved")
  func preservesKeyOrder() {
    let value = OrderedJSON.object([
      (key: "zebra", value: .int(1)),
      (key: "apple", value: .int(2)),
    ])
    // Serialized in insertion order, NOT sorted: a sorted writer would also be stable,
    // but the document reads best in the order the emitter builds it.
    #expect(value.serialized() == "{\n  \"zebra\": 1,\n  \"apple\": 2\n}\n")
  }

  @Test("obj drops nil values")
  func objDropsNil() {
    let value = OrderedJSON.obj([("a", .int(1)), ("b", nil), ("c", .int(3))])
    #expect(value.serialized() == "{\n  \"a\": 1,\n  \"c\": 3\n}\n")
  }

  @Test("Strings are escaped per RFC 8259")
  func escapesStrings() {
    #expect(OrderedJSON.quote("a\"b") == "\"a\\\"b\"")
    #expect(OrderedJSON.quote("a\\b") == "\"a\\\\b\"")
    #expect(OrderedJSON.quote("a\nb") == "\"a\\nb\"")
    #expect(OrderedJSON.quote("a\u{01}b") == "\"a\\u0001b\"")
    // Non-ASCII stays raw: valid JSON, and readable in review.
    #expect(OrderedJSON.quote("café") == "\"café\"")
  }

  @Test("Empty containers stay on one line")
  func emptyContainers() {
    #expect(OrderedJSON.array([]).serialized() == "[]\n")
    #expect(OrderedJSON.object([]).serialized() == "{}\n")
  }
}
