//  RouteInputTests
//  A route's declared input and message are consistent with themselves and with the routes
//  that share its handler.
//
//  The tables these replace were keyed by handler, so routes sharing a handler shared one
//  entry by construction. Declared on the route, the sharing has to be asserted instead: the
//  four participant routes run one validator in the reference, and a copy of the input on one
//  of them that disagreed with another would validate the same request two ways.

import BBHTTPAPI
import BBRouteContract
import Testing

@Suite("Route inputs")
struct RouteInputTests {

  static var routes: [RouteDefinition] { RouteTable.everyRoute }

  @Test("Routes that share a handler declare the same input and the same message")
  func sharedHandlersAgree() {
    var inputs: [HandlerID: String?] = [:]
    var messages: [HandlerID: String?] = [:]
    for route in Self.routes {
      let owner = route.input?.owner
      if let seen = inputs[route.handlerID] {
        #expect(
          seen == owner,
          "\(route.handlerID.rawValue): one route declares \(seen ?? "no input"), another \(owner ?? "no input")"
        )
      } else {
        inputs[route.handlerID] = owner
      }
      if let seen = messages[route.handlerID] {
        #expect(
          seen == route.message,
          "\(route.handlerID.rawValue): routes sharing the handler say different things on success")
      } else {
        messages[route.handlerID] = route.message
      }
    }
  }

  /// `HandlerIDs.swift` and the `<Handler>Input` enums name each handler twice, as a constant
  /// and as a type, both from the raw value: `chat.addParticipant` is `.chatAddParticipant`
  /// and `ChatAddParticipantInput`. They are not one declaration, because a handler that reads
  /// nothing has no input to carry its id, and those are about a fifth of them. This holds the
  /// two names to each other instead, so the enum a reader looks for is the one the route has.
  /// Compared without case: an acronym is capitalized whole (`MCPEndpointInput`).
  @Test("A route's input is named for its handler")
  func inputIsNamedForItsHandler() {
    var checked = 0
    for route in Self.routes {
      guard let owner = route.input?.owner else { continue }
      let expected =
        route.handlerID.rawValue.split(separator: ".")
        .map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined() + "Input"
      #expect(
        owner.lowercased() == expected.lowercased(),
        "\(route.handlerID.rawValue) declares \(owner)")
      checked += 1
    }
    #expect(checked > 100, "only \(checked) routes declare an input")
  }

  @Test("A field with rules arrives where the route's validator reads")
  func rulesMatchTheirSource() {
    for route in Self.routes {
      guard let input = route.input else { continue }
      let ruled = input.entries.filter { !$0.rules.isEmpty }
      guard let source = input.validates else {
        #expect(
          ruled.isEmpty,
          "\(route.handlerID.rawValue) declares rules but no validator source; nothing would run them"
        )
        continue
      }
      let location: InputLocation =
        switch source {
        case .body: .body
        case .query: .query
        case .path: .path
        }
      for entry in ruled {
        #expect(
          entry.location == location,
          "\(route.handlerID.rawValue).\(entry.name) has rules but arrives in the \(entry.location)"
        )
      }
    }
  }

  @Test("No v2 route carries v1 rules")
  func v2HasNoReferenceRules() {
    // The rules are a transcription of the reference's validators, and v2 is the half of the
    // server the reference does not have: a rule there would be one nobody transcribed.
    for entry in (AdditiveRoutes.all.map(\.group)) where entry.apiVersion == 2 {
      for route in entry.routes {
        #expect(
          route.input?.validates == nil,
          "\(route.handlerID.rawValue) is v2 and declares a v1 rule set")
      }
    }
  }

  @Test("A route declares each field once per place it arrives")
  func namesAreUnique() {
    for route in Self.routes {
      guard let input = route.input else { continue }
      var seen = Set<String>()
      for entry in input.entries {
        let key = "\(entry.location):\(entry.name)"
        #expect(seen.insert(key).inserted, "\(route.handlerID.rawValue) declares \(key) twice")
      }
    }
  }

  @Test("Every readable field is described")
  func fieldsAreDescribed() {
    // A path field is documented by the route's path; every other field reaches the
    // document, where a field with no sentence is a name and a type and nothing else.
    for route in Self.routes {
      guard let input = route.input else { continue }
      for entry in input.entries where entry.isReadable && entry.location != .path {
        #expect(
          entry.description.count > 10,
          "\(route.handlerID.rawValue).\(entry.name) has no useful description")
      }
    }
  }
}
