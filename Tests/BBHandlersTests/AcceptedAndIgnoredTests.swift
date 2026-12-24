//  AcceptedAndIgnoredTests
//  Requests that must be refused rather than accepted and quietly not honored.
//
//  Each of these is a 200 over a silently altered request if it is let through: an element dropped,
//  a field coerced, an index that could not survive the trip taken as zero. The project's own
//  rule is apply it or refuse it, and a `compactMap` is how the third option gets written by
//  accident — it reads as tolerance and behaves as data loss.
//
//  Where the reference refuses the same input, its sentence is transcribed, because a client
//  has been reading it. Where the route is v2 and there is nothing to transcribe, the wording
//  is ours and the rule is the same.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import Foundation
import Testing

@Suite("Accepted and ignored")
struct AcceptedAndIgnoredTests {

  private func message(_ body: () throws -> Void) -> String? {
    do {
      try body()
      return nil
    } catch let error as any HTTPError {
      return error.errorMessage
    } catch {
      return String(describing: error)
    }
  }

  // MARK: Webhook events

  @Test("A webhook subscribing to events the server emits is created")
  func webhookEventsAccepted() throws {
    let events = try AdminInterface.webhookEventNames(
      v1:
        .array([.string("new-message"), .string("updated-message")]))
    #expect(events == ["new-message", "updated-message"])
    #expect(try AdminInterface.webhookEventNames(v1: .array([.string("*")])) == ["*"])
    // Absent means "leave it alone" on update and "everything" on create; both are the
    // caller's decision, not this function's.
    #expect(try AdminInterface.webhookEventNames(v1: nil) == nil)
    #expect(try AdminInterface.webhookEventNames(v1: .null) == nil)
  }

  /// Which names are allowed is the interface's rule (`WebhookRegistrationTests`); the route
  /// passes a well-formed list through for it to judge.
  @Test("The route reads the names; it does not judge them")
  func webhookEventNamesPassThrough() throws {
    #expect(
      try AdminInterface.webhookEventNames(v1: .array([.string("new-mesage")])) == ["new-mesage"])
  }

  @Test("A non-string event is refused rather than dropped")
  func webhookEventNotAString() {
    let text = message {
      _ = try AdminInterface.webhookEventNames(v1: .array([.string("new-message"), .int(7)]))
    }
    #expect(text == "Webhook events must be strings!")
  }

  // MARK: Contact addresses

  @Test("A list of addresses is a query; nothing is a listing")
  func addressesAccepted() throws {
    #expect(
      try ContactInterface.addresses(v1: .array([.string("a@example.com")])) == ["a@example.com"])
    #expect(try ContactInterface.addresses(v1: nil) == [])
    #expect(try ContactInterface.addresses(v1: .null) == [])
    #expect(try ContactInterface.addresses(v1: .array([])) == [])
  }

  /// A bare string read as an empty list means "list everyone", so a client asking about
  /// one contact would be answered with a page of all of them.
  @Test("A bare string where a list belongs is refused, in the reference's sentence")
  func addressesNotAList() {
    let text = message { _ = try ContactInterface.addresses(v1: .string("a@example.com")) }
    #expect(text == "Addresses must be an array of strings!")

    let mixed = message {
      _ = try ContactInterface.addresses(v1: .array([.string("a@example.com"), .int(2)]))
    }
    #expect(mixed == "Addresses must be an array of strings!")
  }

  // MARK: Poll options

  @Test("Poll options come through in order")
  func pollOptionsAccepted() throws {
    let options = try RequestValues(
      .object(["options": .array([.string("Red"), .string("Blue")])])
    ).strings("options")
    #expect(options == ["Red", "Blue"])
    #expect(try RequestValues(.object([:])).strings("options") == nil)
    // An empty `optionIds` is a vote retraction, which is a real request.
    #expect(try RequestValues(.object(["optionIds": .array([])])).strings("optionIds") == [])
  }

  /// `["a", 2, "b"]` must not become a two-option poll, answered 200.
  @Test("A mistyped option is refused, and the index says which")
  func pollOptionMistyped() {
    let text = message {
      _ = try RequestValues(
        .object(["options": .array([.string("Red"), .int(2), .string("Blue")])])
      ).strings("options")
    }
    #expect(text == "`options[1]` must be a string")
  }

  @Test("Options that are not a list at all are refused")
  func pollOptionsNotAList() {
    let text = message {
      _ = try RequestValues(.object(["options": .string("Red,Blue")])).strings("options")
    }
    #expect(text == "`options` must be an array of strings")
  }

  // MARK: partIndex

  private func values(_ object: [String: JSONValue]) -> RequestValues {
    RequestValues(.object(object))
  }

  @Test("An ordinary part index reads as itself, and an absent one as nothing")
  func partIndexAccepted() throws {
    #expect(try values(["partIndex": .int(0)]).wholeNumber("partIndex") == 0)
    #expect(try values(["partIndex": .int(3)]).wholeNumber("partIndex") == 3)
    #expect(try values([:]).wholeNumber("partIndex") == nil)
    #expect(try values(["partIndex": .null]).wholeNumber("partIndex") == nil)
  }

  /// The measured case: `9223372036854775807` reached the helper as the `Double` the wire
  /// carries, `WireJSON.intValue` answered nil, and the reaction was placed on part 0.
  @Test("An index that cannot survive the wire is refused rather than taken as zero")
  func partIndexOutOfRange() {
    let text = message {
      _ = try self.values(["partIndex": .int64(9_223_372_036_854_775_807)]).wholeNumber("partIndex")
    }
    #expect(text?.contains("`partIndex` must be a whole number") == true)
  }

  /// 2^53 is where a JSON number stops being able to carry consecutive integers, which is
  /// the real boundary; either side of it is checked so the rule is the round trip and not
  /// a magnitude somebody picked.
  @Test("The boundary is the round trip through a JSON number")
  func partIndexBoundary() throws {
    #expect(
      try values(["partIndex": .int64(9_007_199_254_740_992)]).wholeNumber("partIndex") != nil)
    #expect(
      message {
        _ = try self.values(["partIndex": .int64(9_007_199_254_740_993)]).wholeNumber("partIndex")
      } != nil)
  }

  /// The reference's `partIndex: "numeric|min:0"` is `Number()` coercion, and its routers
  /// forward what passed. Each of these was a 400 here on text, react, edit, unsend,
  /// multipart, sticker and send-later.
  @Test("A part index spelled as a numeric string or a whole double reads as its number")
  func partIndexSpellings() throws {
    let body = try JSONValue.parse(
      Data(#"{"double":1.0,"string":"1","padded":" 2 ","decimal":"3.0","blank":" "}"#.utf8))
    let values = RequestValues(body)
    #expect(try values.wholeNumber("double") == 1)
    #expect(try values.wholeNumber("string") == 1)
    #expect(try values.wholeNumber("padded") == 2)
    #expect(try values.wholeNumber("decimal") == 3)
    // validatorjs never runs a rule on a blank value, so it is absent: the caller's part 0.
    #expect(try values.wholeNumber("blank") == nil)
  }

  /// A fraction names no part, and the 2^53 round trip applies to a string as it does to a
  /// number: `"9007199254740993"` must not be rounded into 2^53 and accepted.
  @Test("A fractional or unreadable index is refused, however it is spelled")
  func partIndexUndeliverableSpellings() {
    for raw: JSONValue in [
      .double(1.5), .string("1.5"), .string("one"), .string("9007199254740993"), .bool(true),
    ] {
      #expect(
        message { _ = try self.values(["partIndex": raw]).wholeNumber("partIndex") } != nil,
        "\(raw) was accepted")
    }
  }

  /// A negative index is refused by the declarative layer before a handler sees it, so this
  /// accessor does not repeat the check; what it must not do is turn one into zero.
  @Test("A negative index is not silently floored")
  func partIndexNegative() throws {
    #expect(try values(["partIndex": .int(-1)]).wholeNumber("partIndex") == -1)
  }
}
