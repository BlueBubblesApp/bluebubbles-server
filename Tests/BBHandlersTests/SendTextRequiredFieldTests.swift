//  SendTextRequiredFieldTests
//  What `POST /api/v1/message/text` requires, and what it deliberately does not.
//
//  The rule is the reference's, in two halves that are easy to collapse into one and wrong
//  if you do. `message: "present|string"` in the reference's message validator means the KEY
//  must exist and an empty string satisfies it. Whether the text may be empty is then decided
//  by the backend: AppleScript needs text because it has nothing else to send, and the
//  Private API needs text OR a subject because either one carries the message.
//
//  Requiring a non-empty `message` unconditionally makes a subject-only send a 400 where the
//  reference answers 200: a break against shipped clients, the one direction the compatibility
//  rule does not tolerate. So both halves are pinned here, through the two places they live:
//  the read of the body (`MessageSender.SendTextRequest.init(v1:)`) and the interface's rule
//  about content (`MessageSender.SendTextRequest.requireContent()`), which `sendText`
//  applies for every caller.

import BBCore
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import Foundation
import Testing

@Suite("Send text required fields")
struct SendTextRequiredFieldTests {

  /// The route's read of the body, then the interface's content rule: the two checks a
  /// `message/text` request meets before anything is sent.
  @discardableResult
  private func validate(
    _ body: [String: JSONValue]
  ) throws -> MessageSender.SendTextRequest {
    let request = try MessageSender.SendTextRequest(v1: RequestValues(.object(body)))
    try request.requireContent()
    return request
  }

  /// An empty send is refused by the interface, and the client sees exactly the response the
  /// route's own `BadRequest` gave: the status, `error.type` and both sentences, which are
  /// everything `ErrorRenderer` puts in the envelope for an `HTTPError`.
  @Test("An empty send is refused with the response the route always gave")
  func emptinessRefusalIsUnchangedOnTheWire() throws {
    let thrown = #expect(throws: InterfaceError.self) {
      try validate(["chatGuid": .string("iMessage;-;+15550000000"), "message": .string("")])
    }
    let refusal: any HTTPError = try #require(thrown)
    let expected = BadRequest("A 'message' is required when sending via AppleScript")
    #expect(refusal.status == 400)
    #expect(refusal.status == expected.status)
    #expect(refusal.errorType == expected.errorType)
    #expect(refusal.responseMessage == expected.responseMessage)
    #expect(refusal.errorMessage == expected.errorMessage)
    #expect(refusal.data == nil)
  }

  @Test("A subject-only send is accepted, as the reference accepts it")
  func subjectOnlyIsAllowed() throws {
    // The case that regressed. `message` is present and empty, and the subject carries the
    // send; the reference answers 200 and this answered 400.
    try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string(""),
      "subject": .string("Reminder"),
    ])
  }

  @Test("An empty message with no subject is refused on the AppleScript path")
  func emptyMessageAppleScript() {
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string(""),
      ])
    }
  }

  @Test("An empty message with an empty subject is refused on the Private API path")
  func emptyBothPrivateAPI() {
    // Both empty means nothing to send, whichever backend is chosen.
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string(""),
        "subject": .string(""),
      ])
    }
  }

  @Test("An absent message key is refused however it would be sent")
  func absentMessageKey() {
    // `present` is the half that still applies: the key has to be there.
    #expect(throws: InterfaceError.self) {
      try validate(["chatGuid": .string("iMessage;-;+15550000000")])
    }
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "subject": .string("Reminder"),
      ])
    }
  }

  @Test(
    "A Private-API-implying field moves the rule to the Private API's",
    arguments: ["effectId", "selectedMessageGuid", "ddScan", "attributedBody"]
  )
  func impliedPrivateAPI(field: String) throws {
    // In the reference's message validator any of these implies private-api because
    // AppleScript cannot carry them. With a subject present the send is then legal on an
    // empty message.
    try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string(""),
      "subject": .string("Reminder"),
      field: .string("x"),
    ])
  }

  @Test("Text formatting implies the Private API, and must be a well-formed array")
  func textFormattingImpliesPrivateAPI() throws {
    // Its own case rather than a sixth argument above, because `textFormatting` is the one
    // implying field that is STRUCTURED: the others imply by being present, this one by being
    // a non-empty array of ranges. A check that reads it as "present" accepts
    // `textFormatting: "x"`, a string the real validator rejects outright.
    let range = JSONValue.object([
      "start": .int(0), "length": .int(3), "styles": .array([.string("bold")]),
    ])
    let fields = try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string(""),
      "subject": .string("Reminder"),
      "textFormatting": .array([range]),
    ])
    #expect(fields.formatting.count == 1)

    // Not an array at all is a 400, whatever else the request carries.
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string("hello"),
        "textFormatting": .string("x"),
      ])
    }
  }

  /// `hasTextFormatting(null)` is false in the reference, so it sends a `textFormatting: null`
  /// body as plain text. It was a 400 here, because only a MISSING key read as no formatting.
  @Test("A null textFormatting is no formatting, not a refusal")
  func nullTextFormattingIsNone() throws {
    let fields = try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string("hello"),
      "textFormatting": .null,
    ])
    #expect(fields.formatting.isEmpty)

    // And it implies nothing: an empty message with no subject is still refused, as it is
    // on the AppleScript path the reference falls back to.
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string(""),
        "textFormatting": .null,
      ])
    }
  }

  @Test("An unknown send method is refused")
  func unknownMethodIsRefused() {
    // The other half the mirror did not have. `method` is how a client forces a backend, and
    // an unrecognized one has to be a 400 rather than silently defaulting to AppleScript.
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string("hello"),
        "method": .string("carrier-pigeon"),
      ])
    }
  }

  @Test("Forcing the Private API moves the emptiness rule with it")
  func forcedPrivateAPIIsHonored() throws {
    // `method: private-api` with a subject and an empty message is legal; the same request
    // without the subject is not, because neither half then carries the send.
    try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string(""),
      "subject": .string("Reminder"),
      "method": .string("private-api"),
    ])
    #expect(throws: InterfaceError.self) {
      try validate([
        "chatGuid": .string("iMessage;-;+15550000000"),
        "message": .string(""),
        "method": .string("private-api"),
      ])
    }
  }

  @Test("An ordinary text send is unaffected")
  func ordinarySend() throws {
    try validate([
      "chatGuid": .string("iMessage;-;+15550000000"),
      "message": .string("hello"),
    ])
  }

  @Test("A missing chatGuid is still refused")
  func missingChatGUID() {
    #expect(throws: InterfaceError.self) {
      try validate(["message": .string("hello")])
    }
  }
}
