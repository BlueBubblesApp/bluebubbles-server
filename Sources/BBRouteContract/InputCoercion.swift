//  InputCoercion
//  The ways a field can be declared, and the one implementation of each reading.
//
//  Every rule here is the one the v1 wire is read with, kept rather than re-decided: what a
//  quoted number means, whether a bare `?flag` is true, when an out-of-range number is
//  refused. `InputCoercionTests` pins each against the inputs the reference sends and the
//  ones that trap an unchecked conversion.
//
//  A path or query value always arrives as a string, so it reaches a decoder as a
//  `JSONValue.string`; a body value arrives as whatever JSON it was.

import BBCore
import Foundation

extension InputField where Value == String {

  /// A string, as sent. In a body, any other JSON type reads as absent. In a query string
  /// `?name=` is the empty string: whether that counts is the route's decision, and a
  /// required read refuses it.
  package static func string(_ name: String, in location: InputLocation = .body) -> Self {
    Self(name, location, schema: .string) { raw, _ in raw?.stringValue }
  }
}

extension InputField where Value == Int {

  /// An integer, read the way `reading` says. See `IntegerReading` for what each accepts.
  package static func integer(
    _ name: String, _ reading: IntegerReading, in location: InputLocation = .body
  ) -> Self {
    Self(name, location, schema: .integer) { raw, source in
      try reading.read(raw, name: name, coercingStrings: source.isForm || location != .body)
    }
  }
}

extension InputField where Value == Double {

  /// A finite number. In a body, a JSON number, or in a form a numeric string; in a query,
  /// anything `Double.init` parses, `inf` and `nan` excepted: each of those reached
  /// arithmetic that trapped or compared false against everything.
  package static func number(_ name: String, in location: InputLocation = .body) -> Self {
    Self(name, location, schema: .number) { raw, source in
      switch (location, raw) {
      case (.body, _):
        if let number = raw?.numberValue { return number.isFinite ? number : nil }
        guard source.isForm, case .string(let text)? = raw,
          let parsed = Double(text.trimmingCharacters(in: .whitespaces)),
          parsed.isFinite
        else { return nil }
        return parsed
      case (_, .string(let text)?):
        guard let parsed = Double(text), parsed.isFinite else { return nil }
        return parsed
      default:
        return nil
      }
    }
  }
}

extension InputField where Value == Date {

  /// An instant in epoch MILLISECONDS, the wire's unit for every date: a number, or a
  /// string that parses as one. Anything else, and anything not finite, is absent.
  package static func date(_ name: String, in location: InputLocation = .body) -> Self {
    Self(name, location, schema: .integer) { raw, _ in Date(epochMilliseconds: raw) }
  }
}

extension InputField where Value == Bool {

  /// A boolean, read the way `reading` says. See `BooleanReading`.
  package static func boolean(
    _ name: String, _ reading: BooleanReading = .typed, in location: InputLocation = .body
  ) -> Self {
    Self(name, location, schema: .boolean) { raw, source in
      guard let raw else { return nil }
      switch (reading, location) {
      case (.truthy, .body):
        switch raw {
        case .bool(let flag): return flag
        case .string(let text): return Bool(loose: text) ?? false
        default: return false
        }
      case (.truthy, _):
        guard case .string(let text) = raw else { return false }
        // `?original` with no value is an assertion, not an absence.
        return text.isEmpty ? true : (Bool(loose: text) ?? false)
      case (.typed, .body):
        switch raw {
        case .bool(let flag): return flag
        case .string(let text) where source.isForm: return Bool(loose: text) ?? false
        default: return nil
        }
      case (.typed, _):
        guard case .string(let text) = raw else { return nil }
        return Bool(loose: text)
      }
    }
  }
}

extension InputField where Value == [JSONValue] {

  /// A JSON array, its elements as sent. Anything else reads as absent.
  package static func array(_ name: String, in location: InputLocation = .body) -> Self {
    Self(name, location, schema: .array(of: .anything)) { raw, _ in raw?.arrayValue }
  }
}

extension InputField where Value == [String] {

  /// A list of strings: absent when the key is absent or null, and REFUSED when it is
  /// anything else, element by element.
  ///
  /// Not lenient, and that is the point of it. Read leniently, a mistyped value became nil
  /// and a mistyped element went missing, and both mean something on the routes that take a
  /// list: on `DELETE /facetime/link`, `{"urls": "https://…"}` became nil, and nil is
  /// "invalidate every link"; on a poll, `["a", 2, "b"]` was a two-option poll answered
  /// 200. These are v2 routes, with no reference sentence to match.
  package static func strings(_ name: String) -> Self {
    Self(name, .body, schema: .array(of: .string)) { raw, _ in
      guard let raw, !raw.isNull else { return nil }
      guard let elements = raw.arrayValue else {
        throw InputRefusal("`\(name)` must be an array of strings")
      }
      return try elements.enumerated().map { index, element in
        guard let text = element.stringValue else {
          throw InputRefusal("`\(name)[\(index)]` must be a string")
        }
        return text
      }
    }
  }
}

extension InputField where Value == JSONValue {

  /// The value as sent, for a field whose shape the route takes apart itself: a payload
  /// handed on whole, a `where` list parsed by its own allowlist. `null` is a value here.
  package static func value(_ name: String, in location: InputLocation = .body) -> Self {
    Self(name, location, schema: .anything) { raw, _ in raw }
  }
}

extension InputField where Value == String {

  /// One of a closed set of strings, REFUSED with `rejection` when it is anything else.
  /// Absent and empty both read as absent, so the route's default applies: none of the
  /// reference's `in:` rules is also `required`.
  ///
  /// A string rather than the domain's own enum, which this module cannot see; the reader
  /// maps it with `init(rawValue:)`, which the refusal here guarantees succeeds.
  package static func choice(
    _ name: String, _ allowed: [String], rejection: String, in location: InputLocation = .body
  ) -> Self {
    Self(name, location, schema: .string) { raw, _ in
      guard let text = raw?.stringValue, !text.isEmpty else { return nil }
      guard allowed.contains(text) else { throw InputRefusal(rejection) }
      return text
    }
    .described("", allowed: allowed)
  }
}

/// The integer readings, in one place. A field reads through `read`; the by-name readers that
/// remain for a value not declared as a field (`RequestValues.int(_:)` and the rest) call the
/// same functions, so a reading has one implementation however it is reached.
extension IntegerReading {

  /// `.parseInt`: never refuses.
  package static func parsed(_ raw: JSONValue?) -> Int? { raw?.parsedInteger }

  /// `.wholeJSON`: never refuses.
  ///
  /// - Parameter coercingStrings: whether a numeric STRING is read: true for a form, and for
  ///   a path or query value, which is only ever a string.
  package static func whole(_ raw: JSONValue?, coercingStrings: Bool) -> Int? {
    switch raw {
    case .int?, .int64?: return raw?.intValue
    case .double(let number)?: return Int(exactly: number)
    case .string(let text)? where coercingStrings:
      return Int(text.trimmingCharacters(in: .whitespaces))
    default: return nil
    }
  }

  /// `.deliverable`: refuses a present value that cannot be carried faithfully.
  package static func deliverable(_ raw: JSONValue?, name: String) throws -> Int? {
    guard let raw, !raw.isNull else { return nil }
    // Read as an integer before a double wherever the value can be one, so that 2^53 + 1 is
    // seen as itself and refused rather than rounded to its neighbor and accepted.
    let parsed: Int?
    switch raw {
    case .int, .int64: parsed = raw.intValue
    case .double(let number): parsed = Int(exactly: number)
    case .string(let text):
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { return nil }
      parsed = Int(trimmed) ?? Double(trimmed).flatMap { Int(exactly: $0) }
    default: parsed = nil
    }
    guard let value = parsed, Int(exactly: Double(value)) == value else {
      throw InputRefusal("`\(name)` must be a whole number this server can carry")
    }
    return value
  }

  /// `.positive`: refuses a value that is not a number, or is below 1.
  package static func positive(_ raw: JSONValue?, name: String) throws -> Int? {
    guard let raw, raw.stringValue?.isEmpty != true else { return nil }
    guard let value = raw.parsedInteger else {
      throw InputRefusal("The \(name) must be a number.")
    }
    guard value >= 1 else { throw InputRefusal("The \(name) must be at least 1.") }
    return value
  }

  /// This reading of `raw`, the value of the field `name`.
  func read(_ raw: JSONValue?, name: String, coercingStrings: Bool) throws -> Int? {
    switch self {
    case .parseInt: Self.parsed(raw)
    case .wholeJSON: Self.whole(raw, coercingStrings: coercingStrings)
    case .deliverable: try Self.deliverable(raw, name: name)
    case .positive: try Self.positive(raw, name: name)
    }
  }
}
