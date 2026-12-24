//  BBPrivateAPIContract: HelperProtocol
//  The socket protocol's constants, its envelopes and its framing, defined once for both ends.
//
//  The server and the injected helpers are separate builds that meet over a socket, and the
//  helper on the other end may come from a different build: it is injected into a running
//  Messages and survives a server restart. Two spellings of the frame limit or an envelope
//  (one per target) would let them drift with nothing to notice; one spelling here, in the
//  module both sides link, cannot.
//
//  `version` is what lets the server tell. The helper reports it in its registration `ping`,
//  and the server refuses a helper that reports any other value (or none) rather than
//  serving it and finding out from behavior: `SocketTransport` closes the connection without
//  registering it, so no route treats the helper as connected, and the runtime raises an
//  alert naming both versions. `HelperProtocolFingerprintTests` pins the version to every
//  action, key, request and reply shape, so a shape that changes without a bump fails there.

import Foundation

package enum HelperProtocol {

  /// Bumped when the frame format, an envelope, an action, a request's fields, or what a
  /// reply or event carries changes. The server reads only the current shapes, which is safe
  /// because it refuses any helper that does not report this version.
  ///
  /// Version 6: every reply and event payload is a contract type (`Replies.swift`,
  /// `HelperEvents.swift`), encoded with the same `WireJSON` model it is decoded with; a
  /// reply's payload is `data` and nothing else; a send answers `chatGuid` and `sentAt`
  /// beside `identifier`; a saved sticker's `byteCount` is a number; `ddScan` and
  /// `isAudioMessage` are booleans; a failure may be `notFound` or `invalidRequest`; there is
  /// no `typing` event alias and no `ft-members-changed` event.
  ///
  /// Version 7: the `deny-nickname` action.
  ///
  /// Version 8: a failure may be `unconfirmed`.
  ///
  /// Version 9: `edit-message` and `edit-scheduled-message` carry `textFormatting`.
  package static let version = 9

  /// The largest frame either end accepts. A length prefix above it closes the connection
  /// before the body is buffered, and a request above it is never written.
  package static let maximumFrameBytes = 64 * 1024 * 1024

  /// Why a helper reporting `reported` cannot serve this server, or nil when it can.
  ///
  /// A sentence for the log and the alert. A missing version is refused like a wrong one:
  /// every helper built from this contract sends it, so its absence means a helper from
  /// somewhere else.
  package static func refusal(ofReportedVersion reported: Int?) -> String? {
    guard let reported else {
      return "it reported no protocol version, and this server speaks version \(version)"
    }
    guard reported != version else { return nil }
    return "it speaks protocol version \(reported), and this server speaks version \(version)"
  }

  // MARK: - Envelopes

  /// What the server writes: `{"action": …, "data": {…}, "transactionId": …}`.
  ///
  /// `transactionId` is absent, not null, for a fire-and-forget action: the helper answers
  /// only a request that carries one.
  package struct Request: Codable, Sendable, Equatable {
    package let action: String
    package let transactionId: String?
    /// Left as raw JSON: dispatch decodes it per action, so an action this helper does
    /// not know cannot fail to decode before it can be reported as unimplemented.
    package let data: [String: WireJSON]?

    package init(action: String, transactionId: String?, data: [String: WireJSON]?) {
      self.action = action
      self.transactionId = transactionId
      self.data = data
    }
  }

  /// What a helper writes: a reply to one request, or an unsolicited event.
  ///
  /// Two disjoint shapes, told apart by their keys. A reply carries `transactionId`, and
  /// either `data` (success, possibly empty) or `error` with `errorCode` (failure). An event
  /// carries `event` and its fields beside it, at the top level, which is what keeps the
  /// registration's `protocolVersion` readable from a helper of any version.
  package enum Frame: Sendable, Equatable {
    case reply(Reply)
    case event(name: String, fields: [String: WireJSON])

    /// Decodes one frame's body. A body that is not a JSON object, or that carries neither a
    /// transaction id nor an event name, is `protocolMismatch`.
    package init(frame: Data) throws {
      let object: [String: WireJSON]
      do {
        object = try JSONDecoder().decode([String: WireJSON].self, from: frame)
      } catch {
        throw PrivateAPIError.protocolMismatch("a helper frame is not a JSON object")
      }
      if let transactionId = object[.transactionId]?.stringValue {
        self = .reply(try Reply(transactionId: transactionId, fields: object))
      } else if let name = object[.event]?.stringValue {
        self = .event(name: name, fields: object.filter { $0.key != WireKey.event.rawValue })
      } else {
        throw PrivateAPIError.protocolMismatch(
          "a helper frame carries neither a transaction id nor an event")
      }
    }

    /// The frame body a helper writes.
    ///
    /// A payload built through `WireObject` has already dropped what JSON cannot hold, so
    /// this throws only for a `WireJSON.number` someone built by hand from a NaN or an
    /// infinity. It throws a Swift error, which the caller can answer: `JSONSerialization`
    /// raised an Objective-C exception for the same value, which nothing in Swift can catch.
    package func body() throws -> Data {
      let fields: [String: WireJSON]
      switch self {
      case .reply(let reply):
        fields = reply.fields
      case .event(let name, let payload):
        fields = payload.merging([WireKey.event.rawValue: .string(name)]) { _, name in name }
      }
      return try JSONEncoder().encode(fields)
    }

    /// An event frame for `event`.
    package static func announcing(_ event: HelperEvent) -> Frame {
      .event(name: event.name.rawValue, fields: event.wire.fields)
    }
  }

  /// One reply, success or failure.
  package struct Reply: Sendable, Equatable {
    package let transactionId: String
    /// The payload of a success: the action's `Reply`, encoded. Nil for a failure.
    package let data: WireJSON?
    package let failure: Failure?

    /// What the helper reports for a failed request: the sentence, and the fields that let
    /// the server rebuild the case (`PrivateAPIError.WireCode`).
    package struct Failure: Sendable, Equatable {
      package let reason: String
      package let code: String?
      package let method: String?
      package let requires: String?

      package init(reason: String, code: String?, method: String? = nil, requires: String? = nil) {
        self.reason = reason
        self.code = code
        self.method = method
        self.requires = requires
      }

      /// The case the helper threw. See `PrivateAPIError.init(wireCode:reason:method:requires:)`.
      package var error: PrivateAPIError {
        PrivateAPIError(wireCode: code, reason: reason, method: method, requires: requires)
      }
    }

    package static func success(_ transactionId: String, data: WireObject) -> Reply {
      Reply(transactionId: transactionId, data: data.json, failure: nil)
    }

    package static func failure(_ transactionId: String, _ failure: Failure) -> Reply {
      Reply(transactionId: transactionId, data: nil, failure: failure)
    }

    private init(transactionId: String, data: WireJSON?, failure: Failure?) {
      self.transactionId = transactionId
      self.data = data
      self.failure = failure
    }

    /// Reads a reply frame. A non-empty `error` is a failure; anything else is a success
    /// whose payload is `data` alone, or nothing when it is absent.
    fileprivate init(transactionId: String, fields: [String: WireJSON]) throws {
      let reader = try WireReader(.object(fields), context: "a helper reply")
      if let reason = try reader.optionalString(.error), !reason.isEmpty {
        self.init(
          transactionId: transactionId, data: nil,
          failure: Failure(
            reason: reason, code: try reader.optionalString(.errorCode),
            method: try reader.optionalString(.errorMethod),
            requires: try reader.optionalString(.errorRequires)))
      } else {
        self.init(transactionId: transactionId, data: fields[.data], failure: nil)
      }
    }

    fileprivate var fields: [String: WireJSON] {
      var fields: [String: WireJSON] = [WireKey.transactionId.rawValue: .string(transactionId)]
      if let failure {
        fields[WireKey.error.rawValue] = .string(failure.reason)
        fields[WireKey.errorCode.rawValue] = failure.code.map(WireJSON.string)
        fields[WireKey.errorMethod.rawValue] = failure.method.map(WireJSON.string)
        fields[WireKey.errorRequires.rawValue] = failure.requires.map(WireJSON.string)
      } else if let data {
        fields[WireKey.data.rawValue] = data
      }
      return fields
    }
  }
}

// MARK: - Framing

/// The one framing on the helper socket: a 4-byte big-endian length, then that many bytes of
/// JSON, up to `HelperProtocol.maximumFrameBytes`.
///
/// Chosen over newline framing because both ends are ours: there is no delimiter for a payload
/// to contain, the length is known before the body is read, and an oversized frame is refused
/// before it is buffered. Written once, here, because the helper's hand-rolled socket and the
/// server's NIO handler both frame: two copies of the byte-shifting would be two places for
/// the limit or the byte order to drift.
package enum HelperFraming {

  /// A frame above the limit: one to send is refused, and a length prefix announcing one
  /// means the connection should be closed.
  package struct OversizedFrame: Error, Equatable, LocalizedError {
    package let length: Int
    package init(length: Int) { self.length = length }
    package var errorDescription: String? {
      "a frame of \(length) bytes exceeds the limit of \(HelperProtocol.maximumFrameBytes)"
    }
  }

  /// `body` with its length prefix, or `OversizedFrame` when it is too large to send.
  package static func frame(_ body: Data) throws -> Data {
    guard body.count <= HelperProtocol.maximumFrameBytes else {
      throw OversizedFrame(length: body.count)
    }
    let length = UInt32(body.count)
    var frame = Data(capacity: body.count + 4)
    frame.append(contentsOf: [
      UInt8(truncatingIfNeeded: length >> 24), UInt8(truncatingIfNeeded: length >> 16),
      UInt8(truncatingIfNeeded: length >> 8), UInt8(truncatingIfNeeded: length),
    ])
    frame.append(body)
    return frame
  }

  /// Accumulates bytes as they arrive and hands back each complete frame body.
  package struct Decoder: Sendable {
    private var buffer = Data()

    package init() {}

    /// Appends what was just read.
    package mutating func append<Bytes: Sequence>(_ bytes: Bytes) where Bytes.Element == UInt8 {
      buffer.append(contentsOf: bytes)
    }

    /// The next complete frame's body, nil until one has fully arrived, or `OversizedFrame`
    /// once a prefix announces one above the limit: nothing after it can be framed.
    package mutating func next() throws -> Data? {
      guard buffer.count >= 4 else { return nil }
      let start = buffer.startIndex
      let length = buffer[start..<(start + 4)].reduce(0) { ($0 << 8) | Int($1) }
      guard length <= HelperProtocol.maximumFrameBytes else {
        throw OversizedFrame(length: length)
      }
      guard buffer.count >= 4 + length else { return nil }
      let body = Data(buffer[(start + 4)..<(start + 4 + length)])
      buffer.removeSubrange(start..<(start + 4 + length))
      return body
    }
  }
}
