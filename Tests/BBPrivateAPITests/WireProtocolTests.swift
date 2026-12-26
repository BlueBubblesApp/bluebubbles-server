//  WireProtocolTests
//  The helper protocol's frame rules.
//
//  A frame is a reply or an event, told apart by its keys, and a reply's payload is `data`
//  and nothing else. These pin both halves of each rule, because the server and the helper
//  build from the same contract and a rule that drifted would drift on both sides at once.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Testing

private func decode(_ json: String) throws -> HelperProtocol.Frame {
  try HelperProtocol.Frame(frame: Data(json.utf8))
}

private func reply(_ json: String) throws -> HelperProtocol.Reply {
  guard case .reply(let reply) = try decode(json) else {
    throw PrivateAPIError.protocolMismatch("not a reply: \(json)")
  }
  return reply
}

@Suite("Helper frame decoding")
struct HelperResponseTests {

  @Test("A reply's payload is its data")
  func dataIsTheResult() throws {
    let response = try reply(#"{"transactionId":"t1","data":{"path":"/tmp/a.png"}}"#)
    #expect(response.transactionId == "t1")
    #expect(response.data?["path"]?.stringValue == "/tmp/a.png")
    #expect(response.failure == nil)
  }

  /// Only `data` is the payload. A key beside it is not read as one: a reply in another
  /// shape is a helper from another build, and reading it as a payload is how a field ends
  /// up answered by something that only happens to share its name.
  @Test("Keys beside data are not the payload")
  func remainderIsNotTheResult() throws {
    let response = try reply(#"{"transactionId":"t1","typing":true}"#)
    #expect(response.data == nil)
  }

  /// An empty `error` is success. Only a non-empty one is a failure.
  @Test("An empty error string is success, not failure")
  func emptyErrorIsSuccess() throws {
    #expect(try reply(#"{"transactionId":"t1","error":""}"#).failure == nil)
    #expect(try reply(#"{"transactionId":"t1","error":"nope"}"#).failure?.reason == "nope")
    #expect(try reply(#"{"transactionId":"t1"}"#).failure == nil)
  }

  /// The failure's kind travels beside its sentence, and the server rebuilds the case the
  /// helper threw rather than reading every refusal as Messages saying no.
  @Test("A failure reply is rebuilt as the case it was sent as")
  func failureIsTyped() throws {
    let missing = try reply(
      #"{"transactionId":"t1","error":"x","errorCode":"unavailableOnThisOS","errorMethod":"send-message","errorRequires":"macOS 15"}"#
    )
    #expect(
      missing.failure?.error == .unavailableOnThisOS(method: "send-message", requires: "macOS 15"))
    #expect(missing.data == nil)
    #expect(
      try reply(#"{"transactionId":"t1","error":"no","errorCode":"protocolMismatch"}"#).failure?
        .error == .protocolMismatch("no"))
    #expect(
      try reply(#"{"transactionId":"t1","error":"nope","errorCode":"rejected"}"#).failure?.error
        == .rejectedByMessages(reason: "nope"))
    #expect(
      try reply(#"{"transactionId":"t1","error":"gone","errorCode":"notFound"}"#).failure?.error
        == .notFound("gone"))
    #expect(
      try reply(#"{"transactionId":"t1","error":"bad","errorCode":"invalidRequest"}"#).failure?
        .error == .invalidRequest("bad"))
    // Every helper the server registers sends a code, so a failure without one, or with one
    // this side does not know, is a helper that does not match: never a refusal by Messages,
    // which reads as "try again".
    #expect(
      try reply(#"{"transactionId":"t1","error":"nope"}"#).failure?.error
        == .protocolMismatch("a failure arrived with no errorCode: nope"))
    #expect(
      try reply(#"{"transactionId":"t1","error":"nope","errorCode":"later"}"#).failure?.error
        == .protocolMismatch("a failure arrived with an unknown errorCode: nope"))
  }

  /// A caller's error is never retried: asking again names the same missing chat.
  @Test("A caller's error is not transient")
  func callerErrorsAreNotTransient() {
    #expect(!PrivateAPIError.notFound("x").isTransient)
    #expect(!PrivateAPIError.invalidRequest("x").isTransient)
    #expect(PrivateAPIError.rejectedByMessages(reason: "x").isTransient)
    for code in PrivateAPIError.WireCode.allCases {
      let rebuilt = PrivateAPIError(
        wireCode: code.rawValue, reason: "r", method: "m", requires: "q")
      #expect(rebuilt.wireCode == code, "\(code) does not survive the wire")
    }
  }

  /// An event frame carries no transaction id; its fields sit beside its name.
  @Test("An event frame is distinguished by having no transaction id")
  func eventFrame() throws {
    guard
      case .event(let name, let fields) = try decode(
        #"{"event":"started-typing","chatGuid":"iMessage;-;someone@example.com"}"#)
    else {
      Issue.record("not an event")
      return
    }
    #expect(name == "started-typing")
    #expect(fields["chatGuid"]?.stringValue == "iMessage;-;someone@example.com")
    #expect(fields["event"] == nil)
  }

  @Test("A frame that is neither is refused")
  func neitherIsRefused() {
    #expect(throws: PrivateAPIError.self) { try decode(#"{"chatGuid":"x"}"#) }
    #expect(throws: PrivateAPIError.self) { try decode(#"[1,2]"#) }
  }

  /// What the helper writes is what the server reads, through one type.
  @Test("Replies and events survive the helper's encoder and the server's decoder")
  func framesRoundTrip() throws {
    let messages: [HelperProtocol.Frame] = [
      .reply(.success("t1", data: [.path: "/tmp/a", .partIndex: 0])),
      .reply(.success("t2", data: [:])),
      .reply(.failure("t3", .init(reason: "gone", code: "notFound"))),
      .announcing(
        .typing(TypingEvent(chat: ChatIdentifier("chat000000000000000001"), isTyping: true))),
    ]
    for message in messages {
      #expect(try HelperProtocol.Frame(frame: message.body()) == message)
    }
  }
}

@Suite("Helper framing")
struct HelperFramingTests {

  @Test("Frames split and joined anywhere come back whole")
  func framesSurviveArbitrarySplits() throws {
    let bodies = [Data("{}".utf8), Data(#"{"a":1}"#.utf8), Data(repeating: 0x20, count: 70_000)]
    let stream = try bodies.map(HelperFraming.frame).reduce(Data(), +)
    for chunk in [1, 3, 4096, stream.count] {
      var decoder = HelperFraming.Decoder()
      var out: [Data] = []
      var offset = 0
      while offset < stream.count {
        let end = min(offset + chunk, stream.count)
        decoder.append(stream[offset..<end])
        while let frame = try decoder.next() { out.append(frame) }
        offset = end
      }
      #expect(out == bodies, "split every \(chunk) bytes")
    }
  }

  @Test("An oversized frame is refused on both sides")
  func oversizedIsRefused() throws {
    #expect(throws: HelperFraming.OversizedFrame.self) {
      try HelperFraming.frame(Data(count: HelperProtocol.maximumFrameBytes + 1))
    }
    var decoder = HelperFraming.Decoder()
    let length = UInt32(HelperProtocol.maximumFrameBytes + 1)
    decoder.append([
      UInt8(length >> 24), UInt8((length >> 16) & 0xFF), UInt8((length >> 8) & 0xFF),
      UInt8(length & 0xFF),
    ])
    #expect(throws: HelperFraming.OversizedFrame.self) { try decoder.next() }
  }
}

@Suite("Wire JSON")
struct WireJSONTests {

  /// A boolean read accepts 0/1 as well as true/false, so a numeric flag is never read as
  /// absent.
  @Test("Numbers and booleans are both accepted as truth values")
  func numericBooleans() {
    #expect(WireJSON.bool(true).boolValue == true)
    #expect(WireJSON.number(1).boolValue == true)
    #expect(WireJSON.number(0).boolValue == false)
  }

  /// Whole numbers must not go out as `0.0`. This protocol has been bitten by that before:
  /// `partIndex` is compared as a string on the far side.
  @Test("Whole numbers encode as integers, not as decimals")
  func wholeNumbersEncodeAsIntegers() throws {
    let encoded = try JSONEncoder().encode(WireJSON.object(["partIndex": .number(0)]))
    let text = String(decoding: encoded, as: UTF8.self)
    #expect(text.contains("\"partIndex\":0"))
    #expect(!text.contains("0.0"))
  }

  @Test("Fractional numbers keep their fraction")
  func fractionsSurvive() throws {
    let encoded = try JSONEncoder().encode(WireJSON.object(["latitude": .number(37.5)]))
    #expect(String(decoding: encoded, as: UTF8.self).contains("37.5"))
  }

  /// The helper branches on key PRESENCE for several optional fields, so a nil must be
  /// omitted rather than written as null.
  @Test("Dropping construction omits nil keys rather than nulling them")
  func droppingOmitsNil() throws {
    let payload = WireJSON.object(dropping: [
      "chatGuid": .string("iMessage;-;someone@example.com"),
      "subject": nil,
      "effectId": nil,
    ])
    let text = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
    #expect(text.contains("chatGuid"))
    #expect(!text.contains("subject"))
    #expect(!text.contains("null"))
  }

  @Test("Round trips preserve structure")
  func roundTrip() throws {
    let original = WireJSON.object([
      "list": .array([.string("a"), .number(2), .bool(false), .null]),
      "nested": .object(["k": .string("v")]),
    ])
    let decoded = try JSONDecoder().decode(
      WireJSON.self, from: try JSONEncoder().encode(original)
    )
    #expect(decoded == original)
  }
}

@Suite("Missing-selector report")
struct MissingSelectorReportTests {

  /// The helper writes it and the server reads it through the same codec and the same bytes.
  @Test("The report survives the wire, and an absent class keeps its nil selector")
  func roundTrip() throws {
    let report = HelperMissingSelectorReport(selectors: [
      HelperMissingSelector(className: "IMFMFSession", selector: "restrictLocationSharing"),
      HelperMissingSelector(className: "IMBBAbsent", selector: nil),
      HelperMissingSelector(className: "IMFMFSession", selector: "restrictLocationSharing"),
    ])
    #expect(report.selectors.count == 2, "a duplicate was not folded")
    let heartbeat = HelperHeartbeat(missingSelectors: report)
    let data = try JSONEncoder().encode(heartbeat.wire.json)
    let decoded = try JSONDecoder().decode(WireJSON.self, from: data)
    #expect(try MessagesHelper.Heartbeat.reply(from: decoded) == heartbeat)
    #expect(!String(decoding: data, as: UTF8.self).contains("null"))
  }

  @Test("An empty report is omitted")
  func emptyIsOmitted() throws {
    #expect(HelperMissingSelectorReport(selectors: []).wire == nil)
    #expect(HelperHeartbeat(missingSelectors: .init(selectors: [])).wire.fields.isEmpty)
    #expect(try MessagesHelper.Heartbeat.reply(from: nil).missingSelectors.isEmpty)
  }
}

@Suite("Request encoding")
struct HelperRequestTests {

  /// `{"action":…,"data":{…},"transactionId":…}`: the envelope every helper decodes.
  @Test("A request carries action, data and transaction id")
  func envelopeShape() throws {
    let request = HelperProtocol.Request(
      action: "send-message",
      transactionId: "abc",
      data: ["chatGuid": .string("iMessage;-;someone@example.com")]
    )
    let object =
      try JSONSerialization.jsonObject(
        with: try JSONEncoder().encode(request)
      ) as? [String: Any]

    #expect(object?["action"] as? String == "send-message")
    #expect(object?["transactionId"] as? String == "abc")
    #expect(
      (object?["data"] as? [String: Any])?["chatGuid"] as? String
        == "iMessage;-;someone@example.com")
  }

  /// A fire-and-forget action has no transaction id at all: the key is absent rather than
  /// null, because the helper checks for its presence.
  @Test("A request without a transaction omits the key")
  func absentTransactionId() throws {
    let encoded = try JSONEncoder().encode(
      HelperProtocol.Request(action: "start-typing", transactionId: nil, data: [:])
    )
    #expect(!String(decoding: encoded, as: UTF8.self).contains("transactionId"))
  }

  /// One type on both ends: what the server encodes is what the helper decodes, field for
  /// field. Two spellings of the envelope is how a frame starts meaning different things.
  @Test("A request survives the server's encoder and the helper's decoder unchanged")
  func envelopeRoundTrips() throws {
    let request = HelperProtocol.Request(
      action: "send-reaction", transactionId: "t1",
      data: ["partIndex": .number(0), "chatGuid": .string("chat000000000000000001")])
    let decoded = try JSONDecoder().decode(
      HelperProtocol.Request.self, from: try JSONEncoder().encode(request))
    #expect(decoded == request)
  }
}

@Suite("Protocol version")
struct HelperProtocolVersionTests {

  @Test("Only this server's version is accepted")
  func onlyThisVersion() {
    #expect(HelperProtocol.refusal(ofReportedVersion: HelperProtocol.version) == nil)
    #expect(HelperProtocol.refusal(ofReportedVersion: HelperProtocol.version - 1) != nil)
    #expect(HelperProtocol.refusal(ofReportedVersion: HelperProtocol.version + 1) != nil)
  }

  /// Every helper built from the contract sends a version, so one that sends none is from
  /// somewhere else, and is refused like a wrong one rather than trusted.
  @Test("A helper that reports no version is refused")
  func missingVersionIsRefused() {
    #expect(HelperProtocol.refusal(ofReportedVersion: nil) != nil)
  }
}
