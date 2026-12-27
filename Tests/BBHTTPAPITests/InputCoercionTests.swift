//  InputCoercionTests
//  Each named reading accepts what the accessor it replaced accepted, and refuses what that
//  refused, with the same sentence.
//
//  These are the inputs clients send and the ones that would trap, pinned per reading
//  rather than per route: a route chooses a reading, and what the reading means is decided
//  here once.

import BBCore
import BBRouteContract
import Foundation
import Testing

@Suite("Input coercions")
struct InputCoercionTests {

  /// Reads `field` from a body holding `value` under its name.
  static func body<Value>(
    _ field: InputField<Value>, _ value: JSONValue?, form: Bool = false
  ) throws -> Value? {
    try field.read({ $0 == field.name ? value : nil }, source: form ? .form : .json)
  }

  /// Reads a query or path field from the string the client sent.
  static func string<Value>(_ field: InputField<Value>, _ raw: String?) throws -> Value? {
    try field.read { $0 == field.name ? raw.map(JSONValue.string) : nil }
  }

  static func refusal<Value>(_ read: () throws -> Value?) -> String? {
    do {
      _ = try read()
      return nil
    } catch let refusal as InputRefusal {
      return refusal.message
    } catch {
      return "unexpected \(error)"
    }
  }

  @Test("parseInt reads the integer the reference's parseInt reads")
  func parseInt() throws {
    let limit = InputField.integer("limit", .parseInt, in: .query)
    #expect(try Self.string(limit, "25") == 25)
    #expect(try Self.string(limit, "25.0") == 25)
    #expect(try Self.string(limit, "25px") == 25)
    #expect(try Self.string(limit, "abc") == nil)
    #expect(try Self.string(limit, nil) == nil)
    let bodyLimit = InputField.integer("limit", .parseInt)
    #expect(try Self.body(bodyLimit, .string("100")) == 100)
    #expect(try Self.body(bodyLimit, .double(25.9)) == 25)
  }

  @Test("wholeJSON reads a JSON whole number, and a quoted one only in a form")
  func wholeJSON() throws {
    let index = InputField.integer("partIndex", .wholeJSON)
    #expect(try Self.body(index, .int(1)) == 1)
    #expect(try Self.body(index, .double(1.0)) == 1)
    #expect(try Self.body(index, .double(1.5)) == nil)
    #expect(try Self.body(index, .string("1")) == nil)
    #expect(try Self.body(index, .string(" 1 "), form: true) == 1)
  }

  @Test("deliverable refuses what cannot survive the trip, and only that")
  func deliverable() throws {
    let index = InputField.integer("partIndex", .deliverable)
    #expect(try Self.body(index, nil) == nil)
    #expect(try Self.body(index, .null) == nil)
    #expect(try Self.body(index, .string("  ")) == nil)
    #expect(try Self.body(index, .string(" 7 ")) == 7)
    #expect(try Self.body(index, .double(2)) == 2)
    let sentence = "`partIndex` must be a whole number this server can carry"
    #expect(Self.refusal { try Self.body(index, .double(1.5)) } == sentence)
    #expect(Self.refusal { try Self.body(index, .int(9_007_199_254_740_993)) } == sentence)
    #expect(Self.refusal { try Self.body(index, .string("one")) } == sentence)
  }

  @Test("positive applies both halves of numeric|min:1, with the reference's sentences")
  func positive() throws {
    let width = InputField.integer("width", .positive, in: .query)
    #expect(try Self.string(width, nil) == nil)
    #expect(try Self.string(width, "") == nil)
    #expect(try Self.string(width, "2.5") == 2)
    #expect(Self.refusal { try Self.string(width, "wide") } == "The width must be a number.")
    #expect(Self.refusal { try Self.string(width, "0") } == "The width must be at least 1.")
  }

  @Test("truthy follows isTruthyBool, and a bare query flag is true")
  func truthy() throws {
    let original = InputField.boolean("original", .truthy, in: .query)
    #expect(try Self.string(original, "") == true)
    #expect(try Self.string(original, "1") == true)
    #expect(try Self.string(original, "no") == false)
    #expect(try Self.string(original, nil) == nil)
    let flag = InputField.boolean("flag", .truthy)
    #expect(try Self.body(flag, .bool(true)) == true)
    #expect(try Self.body(flag, .string("true")) == true)
    #expect(try Self.body(flag, .int(1)) == false)
  }

  @Test("typed reads a JSON boolean, and a string only in a form")
  func typed() throws {
    let audio = InputField.boolean("isAudioMessage")
    #expect(try Self.body(audio, .bool(false)) == false)
    #expect(try Self.body(audio, .string("true")) == nil)
    #expect(try Self.body(audio, .string("true"), form: true) == true)
  }

  @Test("number refuses what would reach arithmetic that traps")
  func number() throws {
    let wait = InputField.number("wait", in: .query)
    #expect(try Self.string(wait, "1.5") == 1.5)
    #expect(try Self.string(wait, "inf") == nil)
    #expect(try Self.string(wait, "nan") == nil)
    let bodyWait = InputField.number("wait")
    #expect(try Self.body(bodyWait, .int(2)) == 2)
    #expect(try Self.body(bodyWait, .string("1.5")) == nil)
    #expect(try Self.body(bodyWait, .string("1.5"), form: true) == 1.5)
    #expect(try Self.body(bodyWait, .string("inf"), form: true) == nil)
    #expect(try Self.body(bodyWait, .string("nan"), form: true) == nil)
  }

  @Test("strings refuses a mistyped list or element, and reads null as absent")
  func strings() throws {
    let urls = InputField.strings("urls")
    #expect(try Self.body(urls, .null) == nil)
    #expect(try Self.body(urls, .array([.string("a")])) == ["a"])
    #expect(
      Self.refusal { try Self.body(urls, .string("a")) } == "`urls` must be an array of strings")
    #expect(
      Self.refusal { try Self.body(urls, .array([.string("a"), .int(2)])) }
        == "`urls[1]` must be a string")
  }

  @Test("choice refuses a value outside the set, and reads empty as absent")
  func choice() throws {
    let format = InputField.choice("format", ["png", "heic"], rejection: "no", in: .query)
    #expect(try Self.string(format, "") == nil)
    #expect(try Self.string(format, "png") == "png")
    #expect(Self.refusal { try Self.string(format, "gif") } == "no")
    #expect(format.descriptor.allowed == ["png", "heic"])
  }

  @Test("An alias is read when the name reads as nothing")
  func aliases() throws {
    let total = InputField.integer("totalChunks", .wholeJSON).aliased("total")
    let both: [String: JSONValue] = ["total": .int(3)]
    #expect(try total.read { both[$0] } == 3)
    let primary: [String: JSONValue] = ["totalChunks": .int(4), "total": .int(3)]
    #expect(try total.read { primary[$0] } == 4)
  }

  @Test("A date is epoch milliseconds, as a number or a numeric string")
  func date() throws {
    let after = InputField.date("after", in: .query)
    #expect(try Self.string(after, "1700000000000") == Date(epochMilliseconds: 1_700_000_000_000))
    #expect(try Self.string(after, "soon") == nil)
  }
}
