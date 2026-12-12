//  ValidationRule
//  The vocabulary the reference's v1 validators are transcribed in: one typed rule, one
//  field's rules in order, and the part of the request a rule set reads.
//
//  Here, below the transport, because a rule belongs to the field it checks and a field is
//  declared in this module (`InputField`). The check that runs a rule set, and the sentence
//  it refuses with, is `RequestValidator` in BBHTTPAPI; what each rule MEANS, measured from
//  validatorjs, is written at the top of that file.

import Foundation

/// One check, as a typed value rather than a parsed rule string.
package enum ValidationRule: Sendable, Equatable {
  /// Present, non-null, and not whitespace-only. Implicit: runs even on an absent value.
  case required
  /// Merely not absent. `null` satisfies it. Implicit, and the reason `message` on
  /// `POST /message/text` may be explicitly null but may not be omitted.
  case present
  case string
  /// Coerces, per JS `Number()`. Not a type check (`RequestValidator`, surprise 2).
  case numeric
  case boolean
  case array
  /// The reference's custom `json-object` rule: a non-null object.
  case jsonObject
  /// Membership. A falsy value passes (`RequestValidator`, surprise 3).
  case inList([String])
  case min(Double)
  case max(Double)

  /// Implicit rules run against an absent value; every other rule is skipped for one.
  package var isImplicit: Bool {
    switch self {
    case .required, .present: true
    default: false
    }
  }

  /// `validator.js:numericRules`. Drives both `getSize` and the min/max message template.
  package var isNumericRule: Bool {
    if case .numeric = self { return true }
    return false
  }
}

/// One field's rules, in the order the reference declares them.
package struct FieldValidation: Sendable, Equatable {
  package let field: String
  package let rules: [ValidationRule]

  package init(_ field: String, _ rules: [ValidationRule]) {
    self.field = field
    self.rules = rules
  }

  package var hasNumericRule: Bool { rules.contains(where: \.isNumericRule) }
}

/// Which part of the request a rule set reads.
///
/// The reference validates the body, the query string or the path parameters per route, and
/// the three are different shapes: a body is parsed JSON with real types, while
/// query and path values are always strings. That difference is load-bearing — `after=5` in a
/// query is the string `"5"`, which passes `numeric` by coercion and measures as the number 5
/// under `min` — so the source travels with the rule set rather than being inferred.
package enum ValidationSource: Sendable, Equatable {
  case body
  case query
  case path
}

package struct ValidationRuleSet: Sendable, Equatable {
  package let source: ValidationSource
  package let fields: [FieldValidation]

  package init(_ source: ValidationSource, _ fields: [FieldValidation]) {
    self.source = source
    self.fields = fields
  }
}
