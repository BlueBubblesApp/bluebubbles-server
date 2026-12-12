//  InputField
//  One field a route reads from its request, declared once: its name, where it arrives, how
//  its raw value becomes the value the route acts on, the reference's v1 rules for it in the
//  reference's order, and what the generated document says about it.
//
//  ONE DECLARATION, FOUR READERS
//  Described by hand, a field is described up to four times: the handler's string read, a
//  rule in `ValidationRules`, a property in `RequestBodies` and an entry in
//  `QueryParameters`, joined by nothing but their spelling. A field documented as an
//  integer can then be read as a string, a rule can name a field no handler reads, and the
//  only link is a text scan in one direction. So the handler (or the request mapper in
//  BBInterfaces) reads the value THROUGH the field, the v1 validation stage runs the field's
//  rules, and the document's query parameters and body properties are generated from it, so
//  the four cannot disagree. A route lists its fields in a `RouteInput`.
//
//  LENIENCY IS NAMED, NOT IMPLIED
//  A v1 surface shipped clients have talked to for years is lenient, and how lenient differs
//  by field: `limit` is read with `parseInt`, so `"25"` and `25.0` are 25; `partIndex` must
//  be a whole number that survives the trip to the helper, or it is refused; most numbers in
//  a JSON body read a quoted number as absent so the route's default applies. Each is an
//  `IntegerReading` case, chosen where the field is declared, with one implementation below,
//  rather than integer readers with different rules and similar names.
//
//  A refusal here is an `InputRefusal`, which the reader on each side translates: the
//  mappers' `RequestValues` into `InterfaceError.invalidRequest`, the request context into a
//  `BadRequest`. Both render as the same 400 for the same sentence.
//
//  See `.claude/docs/api.md` § Route inputs.

import BBCore
import Foundation

/// Which part of the request a field arrives in.
package enum InputLocation: String, Sendable, Equatable {
  case path
  case query
  case body
}

/// How a field's raw value is read as an integer, with its leniency stated.
package enum IntegerReading: Sendable, Equatable {
  /// `Number.parseInt(x, 10)`, as the reference reads every listing's paging and every
  /// query-string number: `25`, `25.0`, `"25"` and `"25px"` are all 25, and anything with
  /// no leading digits is absent. See `JSONValue.parsedInteger`.
  case parseInt
  /// A JSON whole number in either case it decodes into (`1` and `1.0`); a quoted number or
  /// a fraction reads as absent, so the route's default applies. In a multipart form, which
  /// has no types, a numeric string is read.
  case wholeJSON
  /// A whole number in any spelling the reference's `numeric` rule passes (`1`, `1.0`,
  /// `"1"`), REFUSED when it is present and is not one that survives the JSON double it
  /// travels to the helper as (every integer to 2^53). A blank string is absent.
  ///
  /// The one place this server is deliberately stricter than the reference: unrefused, a
  /// fraction or an overflowing part index reaches the helper and fails there as a protocol
  /// mismatch, a 500 naming no field, for a value the client could have corrected.
  case deliverable
  /// The reference's `numeric|min:1` on a query parameter, both halves applied: a value that
  /// is not a number is refused ("The width must be a number."), one below 1 likewise. Read
  /// with `parseInt` once it passes, so `width=2.5` is 2.
  case positive
}

/// How a field's raw value is read as a boolean.
package enum BooleanReading: Sendable, Equatable {
  /// A JSON boolean. A string is absent, except in a multipart form, where it is read
  /// loosely (`Bool(loose:)`).
  case typed
  /// The reference's `isTruthyBool`: `true`, and the strings `Bool(loose:)` accepts, even in
  /// a JSON body; anything else that is present is false. In a query string a bare `?flag`
  /// with no value is true, because that is an assertion rather than an absence.
  case truthy
}

/// A field's value could not be read faithfully, with the sentence the client is shown.
package struct InputRefusal: BBError, Equatable {
  package let message: String

  package init(_ message: String) { self.message = message }

  package var code: String { "request.invalid_field" }
  package var domain: Subsystem { .request }
  package var title: String { "Invalid request" }
  package var body: String { message }
}

/// What a reader knows about where a value came from beyond the field's own location.
package struct InputSource: Sendable {
  /// A multipart form, whose every value is a string: numbers and booleans are coerced from
  /// one, as the reference coerces them with `parseInt` and `isTruthyBool`.
  package let isForm: Bool

  package init(isForm: Bool = false) { self.isForm = isForm }

  package static let json = InputSource()
  package static let form = InputSource(isForm: true)
}

/// Everything about a field except how to decode it: what the document, the validation
/// stage and the parity checks read.
package struct InputDescriptor: Sendable {
  /// The wire name. Also the Swift name the field is declared under in its route's input,
  /// which is what lets a test find where it is read.
  package let name: String
  /// Other spellings in the wild, tried in order when `name` reads as nothing.
  package let aliases: [String]
  package let location: InputLocation
  /// The reference's v1 rules for this field, in the reference's order. Empty for a field it
  /// does not validate, and for every v2 field.
  package let rules: [ValidationRule]
  package let description: String
  /// What the document says this field looks like.
  package let schema: InputSchema
  /// A closed set of accepted values, when there is one.
  package let allowed: [String]?
  /// What the route uses when the field is absent, written as the document should show it.
  package let defaultValue: String?
  /// Documented as required, for a route the reference does not validate. Where it does,
  /// the rules decide instead.
  package let isRequired: Bool
  /// The sentence a required read refuses with, where the route has its own.
  package let refusal: String?
  /// False for a rule with no field behind it (`where.*.statement`), which is validated and
  /// never read or documented on its own.
  package let isReadable: Bool
  /// Why this server accepts the field and does nothing with it, for a field a client sends
  /// and the reference validates that changes nothing a client can observe here. Such a field
  /// is validated and documented, and the parity suites do not ask for it to be read: the
  /// reason is the decision, written where the field is.
  package let inertReason: String?

  /// A v1 rule on a path that is not one field: a wildcard over an array's elements.
  package static func rule(
    _ path: String, _ rules: [ValidationRule], in location: InputLocation = .body
  ) -> InputDescriptor {
    InputDescriptor(
      name: path, aliases: [], location: location, rules: rules, description: "",
      schema: .anything, allowed: nil, defaultValue: nil, isRequired: false, refusal: nil,
      isReadable: false, inertReason: nil)
  }
}

/// A field a route reads, typed by the value the route acts on.
package struct InputField<Value: Sendable>: Sendable {
  package private(set) var descriptor: InputDescriptor
  let decode: @Sendable (JSONValue?, InputSource) throws -> Value?

  init(
    _ name: String, _ location: InputLocation, schema: InputSchema,
    decode: @escaping @Sendable (JSONValue?, InputSource) throws -> Value?
  ) {
    self.descriptor = InputDescriptor(
      name: name, aliases: [], location: location, rules: [], description: "",
      schema: schema, allowed: nil, defaultValue: nil, isRequired: false, refusal: nil,
      isReadable: true, inertReason: nil)
    self.decode = decode
  }

  package var name: String { descriptor.name }

  /// The value, read from `raw` (the field's own entry, or nil when it is absent) and, when
  /// that reads as nothing, from each alias in turn.
  ///
  /// - Parameter lookup: the request's value under a key: the field's name, then its aliases.
  package func read(
    _ lookup: (String) -> JSONValue?, source: InputSource = .json
  ) throws -> Value? {
    if let value = try decode(lookup(descriptor.name), source) { return value }
    for alias in descriptor.aliases {
      if let value = try decode(lookup(alias), source) { return value }
    }
    return nil
  }

  // MARK: - Declaring

  /// The reference's v1 rules for this field, in its order.
  package func rules(_ rules: ValidationRule...) -> Self {
    with { $0.rules = rules }
  }

  /// What the document says: a description, and optionally the closed set of values and
  /// the default.
  package func described(
    _ description: String, allowed: [String]? = nil, default defaultValue: String? = nil
  ) -> Self {
    with {
      $0.description = description
      if let allowed { $0.allowed = allowed }
      if let defaultValue { $0.defaultValue = defaultValue }
    }
  }

  /// Documented as required, on a route whose reference rules do not decide it.
  package func required() -> Self { with { $0.isRequired = true } }

  /// The sentence a required read refuses with, in place of the standard one.
  package func refusing(_ sentence: String) -> Self { with { $0.refusal = sentence } }

  /// Accepted, validated and documented, and deliberately not applied, for `reason`. Only
  /// for a field that changes nothing a client can observe on this server; a field that
  /// should change something and does not is a defect, not an inert field.
  package func inert(_ reason: String) -> Self { with { $0.inertReason = reason } }

  /// Another spelling the field is accepted under.
  package func aliased(_ names: String...) -> Self { with { $0.aliases = names } }

  /// The documented shape, where the read's own type does not say enough: the element type
  /// of an array, the properties of an object.
  package func documented(as schema: InputSchema) -> Self { with { $0.schema = schema } }

  private func with(_ change: (inout InputDescriptor.Draft) -> Void) -> Self {
    var draft = InputDescriptor.Draft(descriptor)
    change(&draft)
    var copy = self
    copy.descriptor = draft.descriptor
    return copy
  }
}

extension InputDescriptor {
  /// The mutable half of a descriptor, so the declaring modifiers can each change one thing.
  struct Draft {
    var rules: [ValidationRule]
    var description: String
    var schema: InputSchema
    var allowed: [String]?
    var defaultValue: String?
    var isRequired: Bool
    var refusal: String?
    var inertReason: String?
    var aliases: [String]
    let base: InputDescriptor

    init(_ base: InputDescriptor) {
      self.base = base
      rules = base.rules
      description = base.description
      schema = base.schema
      allowed = base.allowed
      defaultValue = base.defaultValue
      isRequired = base.isRequired
      refusal = base.refusal
      inertReason = base.inertReason
      aliases = base.aliases
    }

    var descriptor: InputDescriptor {
      InputDescriptor(
        name: base.name, aliases: aliases, location: base.location, rules: rules,
        description: description, schema: schema, allowed: allowed,
        defaultValue: defaultValue, isRequired: isRequired, refusal: refusal,
        isReadable: base.isReadable, inertReason: inertReason)
    }
  }
}

/// A field or a rule, as a route lists them. The value type is erased: a route's list is
/// read for its descriptors, and each field is read by the code that holds it typed.
package protocol RouteInputEntry: Sendable {
  var descriptor: InputDescriptor { get }
}

extension InputField: RouteInputEntry {}
extension InputDescriptor: RouteInputEntry {
  package var descriptor: InputDescriptor { self }
}
