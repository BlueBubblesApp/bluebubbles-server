//  WireJSON
//  The value type of the helper protocol, shared by both ends of the socket.
//
//  One type, in the contract both sides depend on. Two spellings of one wire format (one
//  per target) is a drift waiting to happen: the day one side starts treating a number as a
//  boolean and the other does not, the difference shows up as a helper "rejecting" a request
//  nobody can see anything wrong with.
//
//  NOT the same type as `BBCore.JSONValue`, and deliberately not merged with it.
//  That one carries `int` and `int64` separately because the numbers it renders are the
//  CLIENT-facing JSON, where `1` and `1.0` are different bytes and the parity harness holds
//  us to the ones shipped clients already parse. This type talks to our own helper, where a
//  double is all the wire has ever carried.

import Foundation

package enum WireJSON: Sendable, Equatable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([WireJSON])
  case object([String: WireJSON])

  package var stringValue: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  package var boolValue: Bool? {
    switch self {
    case .bool(let value): value
    // 0/1 reads as a boolean too, so a flag a codec writes as a number is never "absent".
    case .number(let value): value != 0
    default: nil
    }
  }

  /// A whole number, or nil when the value is not one this side can represent.
  ///
  /// `Int(exactly:)` and not `Int(_:)`, and the difference is a crash INSIDE MESSAGES.APP.
  /// The plain conversion traps on infinity, on NaN, and on any magnitude beyond `Int`, and
  /// this wire carries doubles: the encoder below only shortens whole numbers below 2^53,
  /// so a request body carrying `9223372036854775807` arrives here as a `Double` just past
  /// `Int.max` and takes the host process down with it. That host is the user's Messages,
  /// the crash report says Messages, and nothing in it names BlueBubbles.
  ///
  /// Returning nil instead puts the field on the path every absent field already takes:
  /// `WireReader` throws `protocolMismatch` for a required one, which the server turns into
  /// an error the client can read. Rejecting a nonsense number is also the server's job
  /// (a 400 says which field, and says it before any of this), but a boundary that cannot
  /// trap is what makes the server's checks a convenience rather than the only thing
  /// standing between a malformed request and somebody's Messages.
  package var intValue: Int? {
    guard case .number(let value) = self, value.isFinite else { return nil }
    return Int(exactly: value.rounded(.towardZero))
  }

  /// Needed because FindMy's payload is the first on this wire that is genuinely
  /// fractional. Reading a latitude through `intValue` truncates it to a whole degree,
  /// which is an error of up to seventy miles and looks like a plausible position.
  package var doubleValue: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  package var arrayValue: [WireJSON]? {
    if case .array(let values) = self { return values }
    return nil
  }

  package subscript(key: String) -> WireJSON? {
    guard case .object(let values) = self else { return nil }
    return values[key]
  }

  /// A field of an object, by its typed key. The string form above stays for the frame
  /// decoder and for tests that spell the wire out on purpose; production code on either
  /// side of the socket reads through this one; see `WireKey`.
  package subscript(key: WireKey) -> WireJSON? { self[key.rawValue] }

  /// Whether this is absent-or-empty in the sense the current server means by `isEmpty`,
  /// which is what decides `error` vs success and `data` vs the stripped remainder.
  package var isEmptyValue: Bool {
    switch self {
    case .null: true
    case .string(let value): value.isEmpty
    case .array(let values): values.isEmpty
    case .object(let values): values.isEmpty
    default: false
    }
  }
}

// MARK: - Coding

extension WireJSON: Codable {

  package init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Double.self) {
      self = .number(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([WireJSON].self) {
      self = .array(value)
    } else if let value = try? container.decode([String: WireJSON].self) {
      self = .object(value)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "unrepresentable JSON value"
      )
    }
  }

  package func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .null: try container.encodeNil()
    case .bool(let value): try container.encode(value)
    case .number(let value):
      // Whole numbers are written as integers, so `0` never arrives as `0.0` on a side that
      // reads it as text (`HelperEventDecoder.flatten` does).
      if value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
        try container.encode(Int64(value))
      } else {
        try container.encode(value)
      }
    case .string(let value): try container.encode(value)
    case .array(let values): try container.encode(values)
    case .object(let values): try container.encode(values)
    }
  }
}

// MARK: - Convenience construction

extension WireJSON: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral,
  ExpressibleByIntegerLiteral, ExpressibleByNilLiteral
{
  package init(stringLiteral value: String) { self = .string(value) }
  package init(booleanLiteral value: Bool) { self = .bool(value) }
  package init(integerLiteral value: Int) { self = .number(Double(value)) }
  package init(nilLiteral: ()) { self = .null }
}

extension WireJSON {
  /// An object keyed by `WireKey`: the form every request payload is built in.
  ///
  /// Overloads the case rather than taking a new name so a call site reads the same
  /// whichever it uses; the literal's key type is what picks between them, and a `.x`
  /// member cannot be a `String`, so `[.chatGuid: …]` can only mean this one.
  package static func object(_ pairs: [WireKey: WireJSON]) -> WireJSON {
    .object(Dictionary(uniqueKeysWithValues: pairs.map { ($0.key.rawValue, $0.value) }))
  }

  /// Builds an object, dropping nil values rather than writing nulls.
  ///
  /// The helper branches on key PRESENCE for several optional fields, so a null is not the
  /// same as an omission, the same distinction the client wire format makes.
  package static func object(dropping pairs: [WireKey: WireJSON?]) -> WireJSON {
    object(pairs.compactMapValues { $0 })
  }

  /// The string-keyed form of `object(dropping:)`, for tests that spell the wire out.
  package static func object(dropping pairs: [String: WireJSON?]) -> WireJSON {
    .object(pairs.compactMapValues { $0 })
  }

  /// `{}`: an action with no fields. Named because `.object([:])` is ambiguous now that
  /// two key types can build one.
  package static let emptyObject: WireJSON = .object([String: WireJSON]())
}
