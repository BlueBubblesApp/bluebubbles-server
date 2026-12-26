//  RequestParameterParityTests
//  Every v1 parameter the reference reads is read here too.
//
//  **This is the generalization of a specific bug.** `where` on `POST /message/query` was
//  accepted by the route, parsed by nobody, and applied to neither the rows nor their total:
//  a client asking for a fifty-message delta was handed the newest thousand messages and a
//  count of the whole database, with a 200 on it. Auditing the rest of the surface for the
//  same shape turned up eleven more, on nine routes, ranging from a conversation sync that
//  imported no edits to a webhook filter that returned every webhook.
//
//  The audit that found them was mechanical: parse both route tables, extract the parameters
//  each Node router destructures and each handler here names, join on method and path, then
//  check every survivor by hand. This suite is the part of it that can run, and it is
//  deliberately a check on NAMES rather than on behavior. Behavior belongs with the code
//  that implements it (`MessageCountParityTests`, `MessageFilterSQLTests`,
//  `HandleQueryFilterTests`); what cannot live anywhere else is "this route is handed a
//  parameter and no line of this server mentions it", which is what every one of those bugs
//  looked like from the outside.
//
//  A new parameter therefore fails here first, before anyone has to notice it is missing.
//
//  A route with a `RouteInput` is held to its DECLARATION instead of to a string literal:
//  every parameter the reference reads must be a field the route declares, and every field it
//  declares must be read, by its Swift name, where the route is served
//  (`DeclaredInputReads`). A route not declared that way is asked of the registering file's
//  text instead, and `RouteInputCoverageTests` ratchets how many remain.

import BBHTTPAPI
import BBRouteContract
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBHandlers
@testable import BBInterfaces

@Suite("v1 request parameter parity")
struct RequestParameterParityTests {

  static let everyParameterRead = PolicyRule(
    rule: "Every v1 parameter the reference reads is named by the handler that serves the "
      + "route: a parameter accepted and dropped answers a different question with a 200.",
    fix: "Apply the parameter or refuse it; a deliberate exception goes in `knowinglyInert` "
      + "with the reason, and one read a layer down in `readOutsideTheHandler`.",
    home: "AGENTS.md, "
      + #""A request parameter the server accepts and ignores is worse than one it refuses""#)

  static let resolvableScope = PolicyRule(
    rule: "Every route the reference table names resolves to the file that registers its "
      + "handler, or the scan would check nothing for that route and still report green.",
    fix: "Register the handler with `registry.register(.id)` or in a registration loop, or fix "
      + "the route's key in `referenceParameters`.",
    home: "AGENTS.md, "
      + #""A request parameter the server accepts and ignores is worse than one it refuses""#)

  /// Every parameter the reference's v1 routers read, by route.
  ///
  /// Transcribed from the reference's v1 routers — the destructuring at the top of each
  /// controller, plus its validator's rules — and NOT derived from this server's code, which
  /// is what stops it being a tautology.
  ///
  /// Path parameters and `password` are excluded: the first is the route, the second is
  /// middleware. `with` is excluded because it is a relation list rather than a parameter
  /// and every route spells it differently; the relation names are asserted where they are
  /// read.
  static let referenceParameters: [String: [String]] = [
    "GET /attachment/:guid/download": ["original", "quality", "width", "height"],
    "GET /attachment/:guid/blurhash": ["quality", "width", "height"],
    "GET /chat/count": ["includeArchived"],
    "GET /chat/:guid/message": ["sort", "before", "after", "offset", "limit"],
    "GET /contact": ["extraProperties", "limit", "offset"],
    "GET /contact/external/:externalId": ["extraProperties"],
    "POST /contact/query": ["addresses", "extraProperties"],
    "POST /handle/query": ["address", "offset", "limit"],
    "GET /handle/availability/imessage": ["address"],
    "GET /handle/availability/facetime": ["address"],
    "GET /message/count": ["after", "before", "chatGuid", "minRowId", "maxRowId"],
    "GET /message/count/me": ["after", "before", "chatGuid", "minRowId", "maxRowId"],
    "GET /message/count/updated": ["after", "before", "chatGuid", "minRowId", "maxRowId"],
    "POST /message/query": [
      "chatGuid", "offset", "limit", "where", "sort", "after", "before", "convertAttachments",
    ],
    "POST /message/:guid/edit": ["editedMessage", "backwardsCompatibilityMessage", "partIndex"],
    "POST /message/:guid/unsend": ["partIndex"],
    "POST /message/react": ["chatGuid", "selectedMessageGuid", "reaction", "partIndex"],
    "GET /server/statistics/totals": ["only"],
    "GET /server/statistics/media": ["only"],
    "GET /server/statistics/media/chat": ["only"],
    "GET /server/logs": ["count"],
    "POST /server/update/install": ["wait"],
    "POST /server/alert/read": ["ids"],
    "GET /backup/theme": ["name"],
    "POST /backup/theme": ["name", "data"],
    "DELETE /backup/theme": ["name"],
    "GET /backup/settings": ["name"],
    "POST /backup/settings": ["name", "data"],
    "DELETE /backup/settings": ["name"],
    "GET /webhook": ["id", "url"],
    "POST /webhook": ["url", "events"],
    "GET /icloud/contact": ["address"],
    "POST /icloud/account/alias": ["alias"],
  ]

  /// Parameters this server deliberately does not act on, each with the reason.
  ///
  /// An entry here is a DECISION, not a waiver: the name must still appear in the sources,
  /// so somebody reading the code finds the explanation rather than an absence. Adding one
  /// means writing down why a client's instruction is being ignored.
  static let knowinglyInert: [String: String] = [
    "quality":
      "selects Electron's nativeImage resize filter, which has no counterpart in the Core "
      + "Graphics path used here; affects no field a client can read"
  ]

  /// Where a parameter is allowed to be read, when it is not read in the handler itself.
  ///
  /// **The scope is never three whole targets concatenated.** Asking whether the literal
  /// appears anywhere in `BBHandlers` + `BBInterfaces` + `BBIMessage` lets one route reading
  /// `limit` satisfy every route that takes a `limit`, so a parameter dropped on one route
  /// while handled on another passes — the exact bug class this suite is for. It would pass
  /// `wait` on `POST /server/update/install`, which no line of that route reads, because a
  /// DIFFERENT route's `?wait=` in `MediaHandlers` spells the same word.
  ///
  /// The scope is the file that registers the route's handler. A parameter legitimately
  /// read one layer down, by a route that does not declare its input, is declared here, by
  /// name, with where it is read. A route that declares its input needs no entry: the read
  /// is found by the field's name wherever it is (`DeclaredInputReads`): `where` and
  /// `convertAttachments` on `POST /message/query` are read in `MessageReader.Query.parse`.
  static let readOutsideTheHandler: [String: String] = [:]

  /// Handler id to the source of the file that registers it.
  ///
  /// Two hops, because the two sides spell a handler differently: a registration names the
  /// Swift PROPERTY (`registry.register(.contactList)`) and the route table carries the
  /// `HandlerID` whose raw value is the wire-ish id (`contact.list`). `HandlerIDs.swift` is
  /// the one file that relates them, and it is a flat list of
  /// `static let <name> = HandlerID("<raw>")`, so it is parsed rather than reflected.
  ///
  /// Registration is spelled two ways: `registry.register(.someID)` directly, and a
  /// `for (id, …) in [(.a, …), (.b, …)]` loop for the handful of routes that share a body.
  /// Both are matched, and `handlerFileIsResolvable` fails if a route's handler is found by
  /// neither, so the scoping cannot silently fall back to "no file, nothing to check".
  ///
  /// The text is each file's CODE, comments removed: a parameter named only in a comment
  /// explaining why it was dropped is not read, which is the failure this suite exists for.
  /// A tree that cannot be read traps here, as the floors below do: a static has no caller
  /// to throw to, and an empty map would pass every route.
  static let handlerSources: [String: String] = {
    // Property name to raw id.
    var rawValues: [String: String] = [:]
    let declaration = try! SourceScanner.regex(
      #"static let ([A-Za-z0-9_]+)\s*=\s*HandlerID\(\"([^\"]+)\"\)"#)
    let idsText = try! SourceScanner.file("Sources/BBHTTPAPI/HandlerIDs.swift").code
    for match in idsText.matches(of: declaration) {
      guard let name = match[1].substring.map(String.init),
        let raw = match[2].substring.map(String.init)
      else { continue }
      rawValues[name] = raw
    }
    precondition(rawValues.count > 100, "HandlerIDs.swift gave \(rawValues.count) ids")

    var byRawValue: [String: String] = [:]
    let direct = try! SourceScanner.regex(#"registry\.register\(\s*\.([A-Za-z0-9_]+)"#)
    // Both halves of a `(.theme, .backupGetTheme)` pair: the id is sometimes the first
    // element of the tuple and sometimes the second, and matching only one leaves the six
    // backup routes unresolved.
    let looped = try! SourceScanner.regex(#"\(\s*\.([a-z][A-Za-z0-9_]+)\s*,"#)
    let loopedSecond = try! SourceScanner.regex(#",\s*\.([a-z][A-Za-z0-9_]+)\s*[,)\]]"#)
    for file in try! SourceScanner.swiftFiles(under: "Sources/BBHandlers", minimum: 11) {
      let text = file.code
      for match in text.matches(of: direct) + text.matches(of: looped)
        + text.matches(of: loopedSecond)
      {
        guard let name = match[1].substring.map(String.init), let raw = rawValues[name] else {
          continue
        }
        byRawValue[raw, default: ""] += RequestMapperSources.withMappers(text)
      }
    }
    return byRawValue
  }()

  /// Route string to handler id, from the route table itself rather than a second parse of
  /// it. The keys match `referenceParameters`: method, space, `/api/v1`-prefixed path.
  static let routeHandlers: [String: HandlerID] = {
    var map: [String: HandlerID] = [:]
    // `groups` alone: the reference table is v1, and every v1 route is declared there.
    // `AdditiveRoutes` is surface the Node server does not have, so nothing in
    // `referenceParameters` can name one.
    for group in RouteTable.groups {
      for route in group.routes {
        // The reference table is keyed without the version prefix, because it was
        // transcribed from the Node routers, which mount under it. `path(of:in:)` is the
        // server's own derivation and includes it; stripping here keeps ONE derivation
        // rather than a second, subtly different one written for this test.
        let path = RouteTable.path(of: route, in: group)
          .replacingOccurrences(of: "/api/v\(group.apiVersion)", with: "")
        map["\(route.method.rawValue) \(path)"] = route.handlerID
      }
    }
    precondition(map.count > 80, "the route table gave \(map.count) routes")
    return map
  }()

  /// Each reference route's declared input, where it has one, keyed as `routeHandlers` is.
  static let routeInputs: [String: RouteInput] = {
    var map: [String: RouteInput] = [:]
    for group in RouteTable.groups {
      for route in group.routes {
        guard let input = route.input else { continue }
        let path = RouteTable.path(of: route, in: group)
          .replacingOccurrences(of: "/api/v\(group.apiVersion)", with: "")
        map["\(route.method.rawValue) \(path)"] = input
      }
    }
    return map
  }()

  /// Whether the route's own handler names the parameter as a STRING LITERAL, or, for a
  /// route with a declared input, whether the parameter is one of its fields.
  ///
  /// Quoted, so a name that survives only in a comment explaining why it was dropped does
  /// not count as reading it — which is the failure this suite exists to catch.
  static func isNamed(_ parameter: String, on route: String) -> Bool {
    if let input = routeInputs[route] {
      if input.entries.contains(where: { $0.isReadable && $0.name == parameter }) { return true }
      return readOutsideTheHandler[parameter] != nil || knowinglyInert[parameter] != nil
    }
    guard let handler = routeHandlers[route], let source = handlerSources[handler.rawValue]
    else { return false }
    if source.contains("\"\(parameter)\"") { return true }
    // A parameter read one layer down, or one declared inert. Both are decisions written
    // down elsewhere in this file; neither is an absence.
    return readOutsideTheHandler[parameter] != nil || knowinglyInert[parameter] != nil
  }

  /// The whole-tree question, for the two checks that are ABOUT a name existing somewhere
  /// rather than about a route reading it.
  static let sourceText: String = {
    let files = try! SourceScanner.swiftFiles(
      under: "Sources/BBHandlers", "Sources/BBInterfaces", "Sources/BBIMessage")
    let combined = files.map(\.code).joined()
    precondition(
      combined.count > 100_000,
      "the parameter scan read \(combined.count) characters; it is not reading the tree")
    return combined
  }()

  static func isNamedAnywhere(_ parameter: String) -> Bool {
    sourceText.contains("\"\(parameter)\"")
  }

  /// Every route the reference table names resolves to a handler file.
  ///
  /// The floor under the scoping above: a route this cannot resolve would silently check
  /// nothing, which is how a narrowed scan becomes a no-op that still reports green.
  @Test("every reference route resolves to the file that registers its handler")
  func handlerFileIsResolvable() {
    var unresolved: [String] = []
    for route in Self.referenceParameters.keys.sorted() {
      guard let handler = Self.routeHandlers[route] else {
        unresolved.append("\(route): not in the route table")
        continue
      }
      if Self.handlerSources[handler.rawValue] == nil {
        unresolved.append("\(route): \(handler.rawValue) is registered in no file this found")
      }
    }
    #expect(unresolved.isEmpty, Self.resolvableScope.comment(unresolved))
  }

  @Test("every parameter the reference reads is read by the route that takes it")
  func everyParameterIsKnown() {
    var missing: [String] = []
    for (route, parameters) in Self.referenceParameters.sorted(by: { $0.key < $1.key }) {
      for parameter in parameters where !Self.isNamed(parameter, on: route) {
        missing.append("\(route) → \(parameter)")
      }
    }
    #expect(missing.isEmpty, Self.everyParameterRead.comment(missing))
  }

  /// A field a route declares is read where the route is served: the other half of the
  /// question, which a declaration alone cannot answer.
  @Test("every field a v1 route declares is read by the code that serves it")
  func everyDeclaredFieldIsRead() {
    var unread: [String] = []
    for (route, input) in Self.routeInputs.sorted(by: { $0.key < $1.key }) {
      guard let handler = Self.routeHandlers[route],
        let source = Self.handlerSources[handler.rawValue]
      else {
        unread.append("\(route): its handler is registered in no file this found")
        continue
      }
      unread += DeclaredInputReads.unread(input, handlerCode: source).map { "\(route) → \($0)" }
    }
    #expect(unread.isEmpty, Self.everyParameterRead.comment(unread))
  }

  /// A declared exception has to name something real, or the list rots into a set of
  /// waivers for parameters that no longer exist.
  @Test("every declared exception names a parameter the reference actually sends")
  func declaredExceptionsAreLive() {
    let referenced = Set(Self.referenceParameters.values.flatMap { $0 })
    let declared = Set(Self.knowinglyInert.keys).union(Self.readOutsideTheHandler.keys)
    #expect(
      declared.subtracting(referenced).sorted() == [],
      "declared as an exception and not a parameter the reference reads")
  }

  @Test("a knowingly-inert parameter is still named, so the reason is findable")
  func inertParametersCarryTheirReason() {
    // A route that declares its input says so on the field (`InputField.inert(_:)`), which
    // is where a reader of the route meets it; any other route has to name it in its code.
    let declaredInert = Set(
      Self.routeInputs.values.flatMap(\.entries).filter { $0.inertReason != nil }.map(\.name))
    for (parameter, reason) in Self.knowinglyInert {
      #expect(
        declaredInert.contains(parameter) || Self.isNamedAnywhere(parameter),
        "\(parameter) is declared inert (\(reason)) but appears nowhere; the note has no home"
      )
    }
  }

  /// The one that started it, kept by name.
  @Test("the edit route reads the wire spelling of the backwards-compatibility text")
  func editReadsTheWireSpelling() {
    // `backwardsCompatMessage` is what the reference calls this INTERNALLY when it passes
    // the value on; `backwardsCompatibilityMessage` is what its router destructures, what
    // the Flutter client sends, and what this server's own OpenAPI schema documents. This
    // read the internal name, so every edit went out with the default fallback text instead
    // of the one the user typed.
    #expect(Self.isNamed("backwardsCompatibilityMessage", on: "POST /message/:guid/edit"))
  }
}

/// The filters that are a handful of lines each, asserted where they live.
///
/// `RequestParameterParityTests` proves these parameters are NAMED; this proves the naming
/// does something. Each was a handler that took `{ _ in }` and answered the unfiltered set.
@Suite("Small v1 filters")
struct SmallFilterParityTests {

  @Test("statistics totals omit a key `only` did not ask for")
  func statTotalsOmitUnwanted() {
    // The reference builds its result one `if` at a time, so a key it was not asked for is
    // ABSENT rather than zero — and zero would be a wrong answer rather than a missing one,
    // which a client would render as an empty server.
    let partial = AdminInterface.Totals(
      handles: nil, messages: 42, chats: nil, attachments: nil)
    guard case .object(let fields) = AdminInterface.serialize(partial) else {
      Issue.record("expected an object")
      return
    }
    #expect(fields == ["messages": .int(42)])

    let all = AdminInterface.Totals(handles: 1, messages: 2, chats: 3, attachments: 4)
    #expect(
      AdminInterface.serialize(all).objectKeys
        == ["handles", "messages", "chats", "attachments"])
  }

  @Test("`only` is normalized the way the reference normalizes it")
  func onlyNormalization() {
    // Comma-separated, lower-cased and de-pluralized, so `Chats` and `chat` are one ask.
    // Shared with the two media-statistics routes rather than copied, which is what stops
    // one route disagreeing with another about what the client said.
    #expect(MediaHandlers.requestedCategories("Chats, message") == ["chat", "message"])
    #expect(MediaHandlers.requestedCategories("attachment") == ["attachment"])
    // Absent means everything, which is the reference's default argument.
    #expect(MediaHandlers.requestedCategories(nil) == nil)
    #expect(MediaHandlers.requestedCategories("") == nil)
  }

  @Test("extraProperties is matched the way every other relation list is")
  func extraPropertiesParsing() {
    let pictures = ContactInterface.AvatarRequest(uploaded: true, addressBook: true)
    let none = ContactInterface.AvatarRequest(uploaded: false, addressBook: false)
    #expect(ContactInterface.avatarRequest("avatar") == pictures)
    #expect(ContactInterface.avatarRequest("Avatar") == pictures)
    #expect(ContactInterface.avatarRequest("something,avatar") == pictures)
    #expect(ContactInterface.avatarRequest("something") == none)
    // Absent is the default, and the default is NOT to load images: the ingest deliberately
    // holds none (`ContactsIngest.indexKeys`), so this is the one path that reads them and
    // it costs a Contacts fetch for each contact on the page that has a picture.
    #expect(ContactInterface.avatarRequest(nil) == none)
    #expect(ContactInterface.avatarRequest("") == none)
  }
}
