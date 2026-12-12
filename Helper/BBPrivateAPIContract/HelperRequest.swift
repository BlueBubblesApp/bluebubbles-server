//  BBPrivateAPIContract: HelperRequest
//  What one helper action is: its name, its budget, its fields and its reply, as one type.
//
//  An action spread over separate switches (its name, its budget, its request's encoding and
//  decoding) and a reply written by hand on each side of the socket is held together by
//  nothing but field names: each switch has to be remembered, and a reply field renamed on
//  one side compiles on both.
//
//  So each action is one type conforming to `HelperRequest`. The type carries the action's
//  name (`action`), how long the server waits for it (`budget`), its fields as a
//  `WireCodable` (encoding and decoding side by side) and the type of its reply, itself
//  `WireCodable`. The server sends a request value and gets `Reply` back
//  (`PrivateAPITransport.perform(_:)`); a helper decodes the request, makes the call, and
//  encodes what the call returned with the same codec the server decodes it with. Neither
//  side spells a field or picks a reply shape of its own.
//
//  The action enums stay: they are the vocabulary each helper's dispatch switches over
//  exhaustively, so a new action does not compile until its helper handles it, and the raw
//  values are the wire.
//
//  Foundation only: this is compiled into Messages.app and FaceTime.app.

import Foundation

/// One helper's command vocabulary: `MessagesHelperAction` or `FaceTimeHelperAction`.
package protocol HelperActionVocabulary:
  RawRepresentable, Hashable, Sendable, CaseIterable, CustomStringConvertible
where RawValue == String {
  /// The app whose helper understands these actions, which is where the transport sends
  /// them: a request's type names its helper, so no call site does.
  static var host: HelperHost { get }
}

extension MessagesHelperAction: HelperActionVocabulary {
  package static var host: HelperHost { .messages }
}

extension FaceTimeHelperAction: HelperActionVocabulary {
  package static var host: HelperHost { .faceTime }
}

/// One action a helper understands: its name, its budget, its fields and its reply.
///
/// `wire` is what the server writes and `init(wire:)` what a helper reads, both through
/// `WireCodec.swift`'s rules: a required field that is missing or of the wrong type is
/// `PrivateAPIError.protocolMismatch` naming the request and the field, and an optional one
/// is omitted rather than sent as null.
package protocol HelperRequest: WireCodable, Sendable, Equatable {
  associatedtype Action: HelperActionVocabulary
  /// What the helper answers with. `NoReply` for an action that answers nothing.
  associatedtype Reply: WireCodable, Sendable, Equatable

  /// The action this request is sent as.
  static var action: Action { get }

  /// How long the server waits for the reply. Declared on each request, so a new action
  /// does not compile until somebody decides which tier it is. See `HelperActionBudget`.
  static var budget: HelperActionBudget { get }
}

/// A request to the Messages helper.
package protocol MessagesHelperRequest: HelperRequest where Action == MessagesHelperAction {}

/// A request to the FaceTime helper.
package protocol FaceTimeHelperRequest: HelperRequest where Action == FaceTimeHelperAction {}

extension HelperRequest {
  /// Decodes a request a server sent, naming it in any error: "the edit-message request".
  package init(payload: [String: WireJSON]?) throws {
    try self.init(wire: WireReader(.object(payload ?? [:]), context: "the \(Self.action) request"))
  }

  /// Decodes this action's reply, naming it in any error: "the get-chat-mute reply".
  package static func reply(from payload: WireJSON?) throws -> Reply {
    try Reply(wire: WireReader(payload, context: "the \(action) reply"))
  }
}

/// The reply to an action that answers nothing but success.
///
/// Encoded as no fields, and decoded from anything, because there is nothing in it for a
/// helper and a server to disagree about: success is the reply arriving without an error.
package struct NoReply: WireCodable, Sendable, Equatable {
  package init() {}
  package var wire: WireObject { [:] }
  package init(wire: WireReader) throws {}
}
