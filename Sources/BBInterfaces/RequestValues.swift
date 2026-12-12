//  RequestValues
//  Reading a v1 or v2 body's fields once, the same way everywhere.
//
//  Here rather than beside the handlers because the request mappers are here: a body becomes
//  a typed request next to the type it becomes (`MessageSender.SendTextRequest.init(v1:)`),
//  and the mapper reads it through these accessors. The handler reads the request and calls.
//  A refusal is `InterfaceError.invalidRequest`, which renders as the same 400 envelope a
//  `BadRequest` with the same sentence did: `RequestMapperRefusalTests` holds that.
//
//  Reaching into the parsed body by hand (`body["key"]?.stringValue` plus a hand-written
//  guard per required field) leaves every call site re-deciding what to throw and what to
//  say, and every new mapper copying whichever neighbor it sits next to. These accessors
//  are the one place that decision is made.
//
//  **These accessors are lenient on purpose, and that is the reason this is not `Codable`.**
//  The obvious move is a decodable struct per request, and it would be wrong here: `Codable`
//  is strict about types, and this is a v1 surface shipped clients have been talking to for
//  years. A client sending `{"limit": "100"}` (a number as a string, which real clients do)
//  is read as the reference reads it, `parseInt`, by the route that pages; under `Codable`
//  it would throw, and a request that has worked for years would start failing. Leniency
//  is the compatibility contract, so the accessors preserve it and only the REQUIRED checks
//  are standardized.
//
//  See `.claude/docs/api.md`.

import BBCore
import BBRouteContract
import BBSerialization
import Foundation

/// A parsed request body with typed, lenient reads and one consistent required-field failure.
package struct RequestValues: Sendable {

  private let json: JSONValue
  /// Whether a numeric or boolean read accepts a STRING holding one.
  ///
  /// Off for JSON, where a wrong-typed field reads as absent so the route's default applies
  /// (`RequestValuesTests` holds that line). On for a multipart form, which has no types
  /// (`partIndex` arrives as `"0"` and `isAudioMessage` as `"true"`) and whose values the
  /// reference coerces with `isTruthyBool` and `parseInt`.
  private let coercingStrings: Bool

  package init(_ json: JSONValue, coercingStrings: Bool = false) {
    self.json = json
    self.coercingStrings = coercingStrings
  }

  /// The whole document, for the routes that hand the body onward rather than reading fields
  /// out of it: a contact to create, a backup to store, a capability set to parse.
  package var raw: JSONValue { json }

  /// One raw field, for the handful whose shape is genuinely irregular.
  package subscript(key: String) -> JSONValue? { json[key] }

  // MARK: - Optional reads
  //
  // `alias` is a second spelling, tried when the first reads as nothing. One field uses it:
  // a staged file, named as `filePath` or as `path` (`UploadedFileBody`). A declared field
  // says the same with `InputField.aliased(_:)`.

  package func string(_ key: String, or alias: String? = nil) -> String? {
    json[key]?.stringValue ?? alias.flatMap { json[$0]?.stringValue }
  }

  /// `IntegerReading.wholeJSON`, by name.
  package func int(_ key: String, or alias: String? = nil) -> Int? {
    integer(json[key]) ?? alias.flatMap { integer(json[$0]) }
  }

  /// A boolean field. **The one reader of a body boolean in a handler**: a raw
  /// `values["x"]?.boolValue` decides the type rule a second way and ignores a form's strings,
  /// and `RequestValuePolicyTests` refuses one.
  package func bool(_ key: String, or alias: String? = nil) -> Bool? {
    boolean(json[key]) ?? alias.flatMap { boolean(json[$0]) }
  }

  /// A body field the reference reads through `isTruthyBool`, which takes `true` and the
  /// strings `"1"`, `"true"` and `"True"`, so a string is read even in a JSON body. The
  /// string rule is `Bool(loose:)`, as everywhere else; anything else, absence included, is
  /// false.
  ///
  /// Only where the reference coerces. A field the reference leaves typed, or a route it does
  /// not have, reads with `bool(_:)`, where a JSON string is not a boolean.
  package func truthy(_ key: String) -> Bool {
    switch json[key] {
    case .bool(let flag)?: flag
    case .string(let text)?: Bool(loose: text) ?? false
    default: false
    }
  }

  /// A body field read with `Number.parseInt(x, 10)`, which is how the reference reads the
  /// paging fields of every listing: `"25"`, `25.0` and `25` are all 25. NOT `int(_:)`, which
  /// reads a quoted number as absent, and so served the default page to a request the
  /// validator had passed. See `JSONValue.parsedInteger`.
  package func parsedInteger(_ key: String) -> Int? {
    IntegerReading.parsed(json[key])
  }

  package func double(_ key: String, or alias: String? = nil) -> Double? {
    decimal(json[key]) ?? alias.flatMap { decimal(json[$0]) }
  }

  /// A whole JSON number, whichever case it was decoded into. `1.0` parses as a double and is
  /// the same value as `1` to the reference, which has one number type; a fraction is not a
  /// whole number and reads as absent.
  private func integer(_ value: JSONValue?) -> Int? {
    IntegerReading.whole(value, coercingStrings: coercingStrings)
  }

  private func decimal(_ value: JSONValue?) -> Double? {
    if let number = value?.numberValue { return number }
    guard coercingStrings, case .string(let text)? = value else { return nil }
    return Double(text.trimmingCharacters(in: .whitespaces))
  }

  /// A form boolean follows `isTruthyBool`: `"1"`, `"true"` and `"yes"` are true and
  /// anything else is false.
  private func boolean(_ value: JSONValue?) -> Bool? {
    switch value {
    case .bool(let flag)?: flag
    case .string(let text)? where coercingStrings:
      Bool(loose: text) ?? false
    default: nil
    }
  }

  package func array(_ key: String, or alias: String? = nil) -> [JSONValue]? {
    json[key]?.arrayValue ?? alias.flatMap { json[$0]?.arrayValue }
  }

  /// A list of strings, nil when the key is absent or null, and REFUSED when it is anything
  /// else: not lenient, unlike the accessors above, and that is the point of it.
  ///
  /// `arrayValue?.compactMap(\.stringValue)` read a mistyped value as absent and a mistyped
  /// element as missing, and both mean something on the routes that take a list: on
  /// `DELETE /facetime/link`, `{"urls": "https://…"}` became nil, and nil is "invalidate
  /// every link"; on a poll, `["a", 2, "b"]` was a two-option poll answered 200. For the v2
  /// routes, where there is no reference sentence to match, apply what was sent or refuse
  /// it.
  package func strings(_ key: String) throws -> [String]? {
    guard let raw = json[key], !raw.isNull else { return nil }
    guard let elements = raw.arrayValue else {
      throw InterfaceError.invalidRequest("`\(key)` must be an array of strings")
    }
    return try elements.enumerated().map { index, element in
      guard let text = element.stringValue else {
        throw InterfaceError.invalidRequest("`\(key)[\(index)]` must be a string")
      }
      return text
    }
  }

  // MARK: - Required reads

  /// A required string, rejected when absent OR empty.
  ///
  /// Empty counts as missing: an empty GUID reaches the database as a lookup that cannot
  /// match rather than as a request anybody meant to send.
  ///
  /// `message` overrides the standard sentence for the three fields whose refusal needs more
  /// context than the key name: "`chatGuid` is required on the final chunk" is the reference's
  /// own wording and clients have seen it.
  package func requireString(
    _ key: String, or alias: String? = nil, message: String? = nil
  ) throws -> String {
    guard let value = string(key, or: alias), !value.isEmpty else {
      throw InterfaceError.invalidRequest(message ?? Self.missing(key))
    }
    return value
  }

  /// A whole number, refused when it is present and cannot be delivered faithfully.
  ///
  /// **The one place this server is deliberately stricter than the reference.** The
  /// reference's rule is `numeric|min:0`, which `9223372036854775807` satisfies, and it then
  /// passes the value on. Here that number reaches the helper as the `Double` the wire
  /// carries, `WireJSON.intValue` answers nil rather than trapping (the fix that stopped it
  /// crashing the user's Messages), and the helper's request decoder refuses it as a
  /// protocol mismatch: a 500 that names no field, for a value the client could correct.
  ///
  /// "Apply it or refuse it" is the rule that governs, so this refuses. The test is not a
  /// magnitude but a round trip: a part index has to survive the JSON number it travels as,
  /// which is every integer up to 2^53 and no more. Nothing real is anywhere near that;
  /// a message has parts numbered in single digits.
  ///
  /// What is NOT refused is everything the reference's `numeric|min:0` rule passes that
  /// names a whole number: `1`, `1.0` and `"1"` alike. That rule is `Number()` coercion, so
  /// a numeric string passes it, and the reference's routers forward the value untouched; a
  /// 400 for any of them is a request the reference accepted. A blank string never reaches
  /// the rule there (validatorjs skips a value that fails `required`), so it reads as absent
  /// here. A FRACTION is refused, on the same ground as the overflow above: no message has a
  /// part 1.5, and there is no faithful delivery of one.
  ///
  /// An ABSENT value is still nil, so a caller's own default applies (part 0, for every
  /// site that reads `partIndex`). Only a present-and-undeliverable one is a 400.
  ///
  /// `IntegerReading.deliverable`, by name, for a value not declared as a field; a declared
  /// field reads it as `.integer(name, .deliverable)`.
  package func wholeNumber(_ key: String) throws -> Int? {
    do {
      return try IntegerReading.deliverable(json[key], name: key)
    } catch let refusal as InputRefusal {
      throw InterfaceError.invalidRequest(refusal.message)
    }
  }

  package func requireInt(_ key: String, or alias: String? = nil, message: String? = nil) throws
    -> Int
  {
    guard let value = int(key, or: alias) else {
      throw InterfaceError.invalidRequest(message ?? Self.missing(key))
    }
    return value
  }

  package func requireArray(
    _ key: String, or alias: String? = nil, message: String? = nil
  ) throws -> [JSONValue] {
    guard let value = array(key, or: alias) else {
      throw InterfaceError.invalidRequest(message ?? Self.missing(key))
    }
    return value
  }

  /// validatorjs's own sentence for a `required` rule, which is what the reference sends.
  ///
  /// The recorded corpus shows the format: `GET /message/count/updated` without `after`
  /// answers "The after field is required." Most of the reference's required-field refusals
  /// come from a declared `required` rule and are generated in exactly this format; the
  /// handful that are hand-written pass `message:` instead.
  /// Public rather than private: a mapper that does its own presence check (the send
  /// routes, whose emptiness rule depends on the backend) has to produce the same sentence,
  /// and two spellings of a refusal a client may match on is how they drift apart.
  package static func missing(_ key: String) -> String { "The \(key) field is required." }
}

// MARK: - Declared fields

extension RequestValues {

  /// A declared body field, read the way its declaration says (`InputField`). A field that
  /// cannot be read faithfully is refused with its own sentence, as an `invalidRequest`.
  package func read<Value>(_ field: InputField<Value>) throws -> Value? {
    do {
      return try field.read({ json[$0] }, source: coercingStrings ? .form : .json)
    } catch let refusal as InputRefusal {
      throw InterfaceError.invalidRequest(refusal.message)
    }
  }

  /// A declared body field that must be present, refused with the field's own sentence or
  /// the standard one. An empty string counts as missing: an empty GUID reaches the database
  /// as a lookup that cannot match rather than as a request anybody meant to send.
  package func require<Value>(_ field: InputField<Value>) throws -> Value {
    guard let value = try read(field), (value as? String)?.isEmpty != true else {
      throw InterfaceError.invalidRequest(field.descriptor.refusal ?? Self.missing(field.name))
    }
    return value
  }
}
