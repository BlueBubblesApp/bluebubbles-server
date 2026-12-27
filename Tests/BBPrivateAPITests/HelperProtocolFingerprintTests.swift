//  HelperProtocolFingerprintTests
//  The helper protocol's shape, pinned to `HelperProtocol.version`.
//
//  The server refuses a helper reporting another version, and reads only the shapes of its
//  own: that is safe only if a shape never changes without the version changing with it.
//  Nothing else ties them together. A field renamed in a codec, a reply type swapped, a budget
//  moved or an event added all compile on both sides and pass every round trip, because both
//  sides are built from the same contract; a helper injected by the PREVIOUS build, still
//  running in Messages, then registers and is misread.
//
//  So the shape is reduced to one canonical text: every action's raw value, request type,
//  reply type and budget; the JSON shape (keys and value kinds, recursively) of every request
//  the round-trip cases send and of every reply the recording bridges answer, through the real
//  dispatch; every event's shape; every `WireKey`, event name and failure code; and both
//  envelopes. Its digest is pinned under the version it describes. Change the shape and this
//  fails; bump `HelperProtocol.version` and record the new digest under the new version, and
//  leave the old entries as they are. The failure prints the canonical text, so the change can
//  be read rather than inferred.

import BBPrivateAPIContract
import CryptoKit
import Foundation
import Testing

@testable import BBPrivateAPI
@testable import BlueBubblesFaceTimeHelper
@testable import BlueBubblesHelper
@testable import HelperShared

@Suite("Helper protocol fingerprint")
struct HelperProtocolFingerprintTests {

  /// One digest per protocol version, never edited once recorded.
  static let pinned: [Int: String] = [
    6: "165f49685f8bb2d267e7eeda9dc1bb8b82c8c22e29560fe26069de9265831714",
    7: "0d65b601ee9f48b9d450b8c4a63493cb6a00efbc5aba0b12f1a8ba498471a21e",
    8: "a377f55a896202d6996a6cb70032f222b28afaed0c1439803d4b0a66593c8d22",
    9: "67f1c88b679b8402703088f6cec1b98d77a27b636110893d7bb880f0617aff15",
  ]

  @Test("The protocol's shape is the one recorded for its version")
  @MainActor
  func shapeMatchesTheVersion() async throws {
    let text = try await Self.canonicalText()
    let digest = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    #expect(
      Self.pinned.keys.max() == HelperProtocol.version,
      "HelperProtocol.version is \(HelperProtocol.version); record its digest here")
    #expect(
      Self.pinned[HelperProtocol.version] == digest,
      """
      The helper protocol's shape changed without a version bump. Bump \
      `HelperProtocol.version`, say what changed in its comment, and record
      \(HelperProtocol.version + 1): "\(digest)"
      in `pinned` (leaving the existing entries alone). The shape is now:
      \(text)
      """)
  }

  /// Distinct versions describe distinct shapes, so an entry cannot be copied forward.
  @Test("No two versions record the same shape")
  func versionsAreDistinct() {
    #expect(Set(Self.pinned.values).count == Self.pinned.count)
  }

  // MARK: - The canonical text

  @MainActor
  static func canonicalText() async throws -> String {
    var lines: [String] = []

    lines.append("# keys")
    lines.append(WireKey.allCases.map(\.rawValue).sorted().joined(separator: " "))
    lines.append("# events")
    lines.append(HelperEventName.allCases.map(\.rawValue).sorted().joined(separator: " "))
    lines.append("# failure codes")
    lines.append(PrivateAPIError.WireCode.allCases.map(\.rawValue).sorted().joined(separator: " "))
    lines.append("# envelopes")
    lines.append(
      "request "
        + shape(
          try JSONDecoder().decode(
            WireJSON.self,
            from: JSONEncoder().encode(
              HelperProtocol.Request(action: "a", transactionId: "t", data: [:])))))
    lines.append(
      "success "
        + shape(
          try body(.reply(.success("t", data: [.path: "p"])))))
    lines.append(
      "failure "
        + shape(
          try body(
            .reply(
              .failure("t", .init(reason: "r", code: "c", method: "m", requires: "q"))))))

    lines.append("# actions")
    // A heartbeat answers from the process-wide record of missed selectors, which whatever
    // ran before has filled or not, so its shape is taken from a fixed report instead.
    let heartbeatShape = shape(
      HelperHeartbeat(
        missingSelectors: HelperMissingSelectorReport(selectors: [
          HelperMissingSelector(className: "C", selector: "s")
        ])
      ).wire.json)
    let file = "/tmp/fingerprint"
    var requests: [String: Set<String>] = [:]
    var replies: [String: Set<String>] = [:]
    var types: [String: String] = [:]
    let messagesBridge = RecordingMessagesBridge()
    for testCase in messagesCases(file: file) + [
      RoundTripCase(MessagesHelper.Heartbeat(), does: { _ in })
    ] {
      let request = testCase.expected
      let name = "messages \(request.actionName)"
      types[name] = request.typeDescription
      requests[name, default: []].insert(shape(request.wire.json))
      replies[name, default: []].insert(
        request is MessagesHelper.Heartbeat
          ? heartbeatShape
          : shape(
            try await HelperDispatch.perform(
              HelperProtocol.Request(
                action: request.actionName, transactionId: "t", data: request.wire.fields),
              on: messagesBridge
            ).json))
    }
    let faceTimeBridge = RecordingFaceTimeBridge()
    for testCase in faceTimeCases() + [RoundTripCase(FaceTimeHelper.Heartbeat(), does: { _ in })] {
      let request = testCase.expected
      let name = "facetime \(request.actionName)"
      types[name] = request.typeDescription
      requests[name, default: []].insert(shape(request.wire.json))
      replies[name, default: []].insert(
        request is FaceTimeHelper.Heartbeat
          ? heartbeatShape
          : shape(
            try await FaceTimeDispatch.perform(
              HelperProtocol.Request(
                action: request.actionName, transactionId: "t", data: request.wire.fields),
              on: faceTimeBridge
            ).json))
    }
    for name in types.keys.sorted() {
      lines.append("\(name) \(types[name] ?? "")")
      lines.append("  request \(requests[name, default: []].sorted().joined(separator: " | "))")
      lines.append("  reply \(replies[name, default: []].sorted().joined(separator: " | "))")
    }

    lines.append("# event shapes")
    let events: [HelperEvent] = [
      .registration(
        HelperRegistration(
          host: .messages, eventRung: "r", capabilities: ["c": true],
          missingSelectors: HelperMissingSelectorReport(selectors: [
            HelperMissingSelector(className: "C", selector: "s")
          ]))),
      .typing(TypingEvent(chat: Sample.chat, isTyping: true)),
      .typing(TypingEvent(chat: Sample.chat, isTyping: false)),
      .aliasesRemoved(AliasesRemovedEvent(aliases: ["a"])),
      .findMyLocation(Sample.friend),
      .faceTimeCallStatus(
        FaceTimeCallStatusEvent(
          call: Sample.call, endedError: "e", endedReason: "r", imageURL: "u", isOutgoing: true,
          isSendingAudio: true, isSendingVideo: false)),
    ]
    #expect(
      Set(events.map(\.name)) == Set(HelperEventName.allCases),
      "an event name has no shape in the fingerprint")
    for event in events {
      lines.append("\(event.name.rawValue) \(shape(try body(.announcing(event))))")
    }
    return lines.joined(separator: "\n")
  }

  private static func body(_ message: HelperProtocol.Frame) throws -> WireJSON {
    try JSONDecoder().decode(WireJSON.self, from: message.body())
  }

  /// Keys and the kind of each value, recursively, with no value in it.
  static func shape(_ value: WireJSON) -> String {
    switch value {
    case .null: "null"
    case .bool: "bool"
    case .number: "number"
    case .string: "string"
    case .array(let elements):
      "[" + Set(elements.map(shape)).sorted().joined(separator: "|") + "]"
    case .object(let fields):
      "{"
        + fields.keys.sorted().map { "\($0):\(shape(fields[$0] ?? .null))" }
        .joined(separator: ",") + "}"
    }
  }
}

extension HelperRequest {
  /// The request type, its reply type and its budget.
  var typeDescription: String {
    "\(String(describing: Self.self)) -> \(String(describing: Reply.self)) [\(Self.budget)]"
  }
}
