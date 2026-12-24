//  HelperEventDecoder
//  Turns a helper's decoded event into the `PrivateAPIEvent` the server announces.
//
//  The frame is decoded by the contract (`HelperEvent`, beside the encoding the helper uses),
//  so nothing here reads a field: this is the projection from the wire's vocabulary onto the
//  server's, and the one place a decoded event can still be dropped for what it says.

import BBPrivateAPIContract
import Foundation

enum HelperEventDecoder {

  /// The event to announce, or nil for one there is nothing to announce for.
  ///
  /// Registration is the transport's to handle, because it needs the connection, so a
  /// `ping` reaching here answers nil.
  static func decode(_ event: HelperEvent) -> PrivateAPIEvent? {
    switch event {
    case .registration:
      return nil
    case .typing(let typing):
      return .typingChanged(chat: typing.chat, isTyping: typing.isTyping)
    case .aliasesRemoved(let removed):
      return .iMessageAliasesRemoved(aliases: removed.aliases)
    case .findMyLocation(let friend):
      // A friend with no handle is nothing the cache can key, and is dropped.
      guard !friend.handle.isEmpty else { return nil }
      return .findMyLocationUpdated(friend: friend)
    case .faceTimeCallStatus(let status):
      // The details the contract does not model ride along as strings, for the client event
      // that carries them.
      return .faceTimeCallChanged(call: status.call, payload: flatten(status.wire.fields))
    }
  }

  /// Flattens to `[String: String]`, which is the contract's payload shape.
  ///
  /// Scalars become their obvious string form; anything structured is re-encoded as JSON
  /// rather than dropped, so a payload the contract does not model yet still reaches the
  /// caller intact.
  static func flatten(_ payload: [String: WireJSON]) -> [String: String] {
    payload.compactMapValues { value in
      switch value {
      case .string(let string):
        string
      case .number(let number):
        // `Int64(exactly:)`, because `Int64(_:)` traps on a whole number past its range.
        Int64(exactly: number).map(String.init) ?? String(number)
      case .bool(let flag):
        String(flag)
      case .null:
        nil
      case .array, .object:
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) }
      }
    }
  }
}
