//  ValidationRules
//  Which rules apply to which route. A transcription of the reference's validators, keyed by
//  handler.
//
//  DECLARED WITH THE FIELDS
//  A route's rules are the rules on the fields its `RouteInput` declares, in the declared
//  order, run against the part of the request `validates:` names (`RouteInput.validation`).
//  This table is read off the route table, so a rule and the field it checks are one
//  declaration and a rule cannot name a field no route reads under that name. There is no
//  hand-written remainder: every route the reference validates declares its input, and
//  `RouteInputCoverageTests` fails the build on one that does not.
//
//  KEYED BY HANDLER, NOT BY PATH
//  The reference attaches a validator per route in its route table, and routes that share a
//  controller share its validator: all four participant routes run one, both download routes
//  and blurhash share another's rules. Routes that share a handler share its input, so they
//  share its rule set, and `RouteInputTests` fails the build when two disagree.
//
//  ORDER IS THE CONTRACT
//  Only the first failure is reported, in declaration order, so a route's fields are listed
//  in the reference's own order and must not be sorted. `ValidationRuleParityTests` pins the
//  field names and their order against a fixture generated from the reference.
//
//  WHAT IS DELIBERATELY NOT HERE
//  The layer refuses what the reference refuses, and one field is knowingly left out because
//  reproducing it would mean reproducing a crash. `ValidationRuleParityTests` fails on any
//  divergence not declared in its `knowinglyDivergent` list, so the omission is checked
//  rather than trusted:
//
//    - The webhook listing declares `id: "number"`, and `number` is not a validatorjs rule.
//      An unregistered rule THROWS, so the reference answers 500 `Server Error` for any
//      request that actually sends `id` — and passes it through untouched when it does not,
//      because an absent value is never validatable. No working client sends it. Reproducing
//      the 500 would be transcribing a crash, so `id` carries no rule (`WebhookListInput.id`).
//    - The bespoke checks that are not rule sets: the upload and group-icon part checks, the
//      `parts` walk on a multipart send, the send-method implications on a text send, and
//      every contact-route check. Those are handler logic, they live in the handlers here
//      too, and several already reproduce the reference's message. This table covers the
//      DECLARATIVE layer only.
//    - `where.*.args: "present"` is transcribed, but note what it does: `present` is satisfied
//      by an explicit `null`, so it only refuses a `where` element that omits `args` entirely.
//    - Routes with no validator in the reference get no rule set: `validates: nil`. An absent
//      entry means "the reference validates nothing here", which is different from an empty
//      rule set; `ValidationRuleParityTests.everyValidatedRouteIsCovered` asserts the two
//      lists agree.

import BBRouteContract
import Foundation

package enum ValidationRules {

  /// Every reaction the reference accepts. Declared with the field it constrains:
  /// `MessageReactInput.reactions`.
  package static let reactions = MessageReactInput.reactions

  /// The emoji tapback and its removal, which this server sends and the reference does not:
  /// `MessageReactInput.additiveReactions`.
  package static let additiveReactions = MessageReactInput.additiveReactions

  /// The rule set for a handler, or nil when the reference validates nothing.
  package static func ruleSet(for handler: HandlerID) -> ValidationRuleSet? {
    table[handler]
  }

  /// Every rule set, keyed by handler, from each route's `RouteInput`.
  ///
  /// The first route found for a handler speaks for it; routes sharing a handler share its
  /// input (`RouteInputTests`).
  package static let table: [HandlerID: ValidationRuleSet] = {
    var derived: [HandlerID: ValidationRuleSet] = [:]
    for route in RouteTable.everyRoute {
      guard derived[route.handlerID] == nil, let set = route.input?.validation else { continue }
      derived[route.handlerID] = set
    }
    return derived
  }()
}
