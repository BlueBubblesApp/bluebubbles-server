//  RequestValues
//  Reading a request's path, query and body once, the same way everywhere.
//
//  The body accessors themselves are `RequestValues` in BBInterfaces, beside the request
//  mappers that read them; this file is the request-context half: path parameters, query
//  parameters, and `values()`, which parses the body once into that type.
//
//  Reaching into the parsed body by hand (`body["key"]?.stringValue` plus a hand-written
//  guard per required field) leaves every call site re-deciding what to throw and what to
//  say, and every new handler copying whichever neighbor it sits next to. These accessors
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
import BBHTTPAPI
import BBInterfaces
import BBRouteContract
import BBSerialization
import Foundation

extension APIRequestContext {

  /// The request body, parsed once, ready to be read field by field.
  ///
  /// An absent or empty body is an empty object rather than an error: many routes take an
  /// entirely optional body, and the required-field checks below are what decide whether that
  /// is acceptable for any given one.
  func values() throws -> RequestValues {
    RequestValues(try jsonBody() ?? .object([:]))
  }

  func requirePathParameter(_ name: String) throws -> String {
    guard let value = pathParameter(name) else {
      throw BadRequest("missing path parameter `\(name)`")
    }
    return value
  }

  /// A path parameter, decoded, or nil when the matched route has no such segment.
  ///
  /// For the handlers shared by two routes where only one carries the segment
  /// (`PUT /contact` and `PUT /contact/:id`). Never read `pathParameters` directly: path
  /// parameters arrive percent-encoded, and an address with a `+` or an `@` in it, or a
  /// contact identifier with a `:`, is otherwise looked up in its encoded form and never
  /// found.
  func pathParameter(_ name: String) -> String? {
    guard let value = pathParameters[name], !value.isEmpty else { return nil }
    return value.removingPercentEncoding ?? value
  }

  func requireQueryParameter(_ name: String) throws -> String {
    guard let value = queryParameters[name], !value.isEmpty else {
      throw BadRequest("missing query parameter `\(name)`")
    }
    return value
  }

  /// The `:id` path parameter as a number.
  func identifier() throws -> Int64 {
    let raw = try requirePathParameter("id")
    guard let id = Int64(raw) else { throw BadRequest("`id` must be a number") }
    return id
  }

  // MARK: Query parameters
  //
  // Every one of these was being written slightly differently at each call site, and "did
  // this route accept `chatGuid` or `chat_guid`" is exactly the kind of drift the parity
  // harness cannot see. This is the one place.

  /// A query parameter as an integer, read as the reference reads one, `Number.parseInt(x,
  /// 10)`; nil when absent or when that is `NaN`.
  ///
  /// So `?limit=25.0` is 25, as it is there. `Int.init` read it as nil, which a route's
  /// validator had already passed, and the route served its default page with a 200. See
  /// `JSONValue.parsedInteger`. A value that is not a number at all still gets the route's
  /// default rather than a rejection, unless the route's rule table refuses it first.
  func integer(_ name: String) -> Int? {
    IntegerReading.parsed(queryParameters[name].map(JSONValue.string))
  }
  /// A query parameter as a date. Epoch MILLISECONDS, matching the wire format.
  func date(_ name: String) -> Date? {
    Date(epochMilliseconds: queryParameters[name].map(JSONValue.string))
  }

  func has(_ name: String) -> Bool {
    queryParameters[name] != nil
  }

  func decimal(_ name: String) -> Double? {
    // Finite only. `Double.init` accepts `inf`, `-inf` and `nan`, and every one of those
    // reaches arithmetic somewhere: `Int(inf * 100)` traps, and a `nan` bound silently
    // compares false against everything. A caller that wants to reject rather than ignore
    // should use one of the validating accessors below.
    guard let parsed = queryParameters[name].flatMap(Double.init), parsed.isFinite else {
      return nil
    }
    return parsed
  }

  // MARK: Validating accessors
  //
  // The lenient accessors above are the right default for v1: the reference mostly coerces
  // rather than rejects, and turning a coercion into a 400 is a wire change. These are for
  // the parameters the reference DOES validate (its `validators/` directory), and for
  // anything new, where matching that validation is what keeps a bad value from reaching
  // arithmetic that traps.
  //
  // Each one rejects with the reference's own status and wording where there is one.

  /// A query parameter constrained to a named set, rejected with a 400 when it is not.
  ///
  /// Absent stays absent: none of the reference's `in:` rules are also `required`, so an
  /// omitted parameter is the route's default rather than an error.
  func enumeration<Value: RawRepresentable>(
    _ name: String,
    as type: Value.Type,
    rejection: String
  ) throws -> Value? where Value.RawValue == String {
    guard let raw = queryParameters[name], !raw.isEmpty else { return nil }
    guard let value = Value(rawValue: raw) else { throw BadRequest(rejection) }
    return value
  }

  /// A query parameter that must be a whole number of at least one when it is present.
  ///
  /// The reference spells this `numeric|min:1`, and it means both halves: a non-numeric
  /// value is a 400 rather than a silent default, because a client sending `width=wide`
  /// has a bug it should be told about rather than an image served at the wrong size.
  ///
  /// What passes is then read with `parseInt`, so `width=2.5` is a width of 2 there.
  /// `Int.init` refused it, a 400 for a request the reference serves.
  func positiveInteger(_ name: String) throws -> Int? {
    do {
      return try IntegerReading.positive(queryParameters[name].map(JSONValue.string), name: name)
    } catch let refusal as InputRefusal {
      throw BadRequest(refusal.message)
    }
  }

  /// A boolean query parameter, matching `isTruthyBool` in the reference.
  ///
  /// Clients spell these several ways and have for years: `?original=1`, `?original=true`,
  /// and a bare `?original` with no value. Accepting only `"true"` would silently ignore
  /// two of the three and serve a converted file to a caller who asked for the original.
  func truthy(_ name: String) -> Bool {
    guard let raw = queryParameters[name] else { return false }
    // Present but empty is `?original`, which is an assertion, not an absence.
    if raw.isEmpty { return true }
    return Bool(loose: raw) ?? false
  }

  /// The `with` query parameter, parsed by the one parser every route shares. See
  /// `RequestedRelations` for the spellings and why matching is by substring.
  func relations() -> RequestedRelations {
    RequestedRelations(commaSeparated: queryParameters["with"])
  }

  /// Whether the `with` parameter asks for a relation.
  func wants(_ relation: String) -> Bool {
    relations().wants(relation)
  }
}

// MARK: - Declared fields

extension APIRequestContext {

  /// A declared field, from wherever it is declared to arrive, read the way its declaration
  /// says (`InputField`). A query or path value is the string the client sent, decoded; a
  /// body field is read through `values()`. A value that cannot be read faithfully is a 400
  /// with the field's own sentence.
  func read<Value>(_ field: InputField<Value>) throws -> Value? {
    switch field.descriptor.location {
    case .body:
      return try values().read(field)
    case .query:
      return try refusingAsBadRequest {
        try field.read { self.queryParameters[$0].map(JSONValue.string) }
      }
    case .path:
      return try refusingAsBadRequest {
        try field.read { self.pathParameter($0).map(JSONValue.string) }
      }
    }
  }

  /// A declared field that must be present: refused with the field's own sentence, or the
  /// standard one for where it arrives. An empty string counts as missing.
  func require<Value>(_ field: InputField<Value>) throws -> Value {
    if field.descriptor.location == .body { return try values().require(field) }
    guard let value = try read(field), (value as? String)?.isEmpty != true else {
      let place = field.descriptor.location == .query ? "query" : "path"
      throw BadRequest(field.descriptor.refusal ?? "missing \(place) parameter `\(field.name)`")
    }
    return value
  }

  private func refusingAsBadRequest<Value>(_ read: () throws -> Value) throws -> Value {
    do {
      return try read()
    } catch let refusal as InputRefusal {
      throw BadRequest(refusal.message)
    }
  }
}

extension RequestValues {

  /// A multipart form's text fields as values (`MultipartForm.textFields`).
  ///
  /// A form's numbers and booleans are strings, so the typed reads coerce them; and ONLY
  /// here. A JSON client's wrong-typed field still reads as absent.
  init(form: MultipartForm) {
    self.init(.object(form.textFields.mapValues(JSONValue.string)), coercingStrings: true)
  }
}
