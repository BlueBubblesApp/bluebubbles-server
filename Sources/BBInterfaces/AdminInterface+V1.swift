//  AdminInterface+V1
//  What an alert or webhook request body asks for, read beside the operations it feeds.
//
//  Here rather than in the handlers for the reason `MessageSender+V1` gives: a body becomes
//  typed values next to the type that takes them, and the handler reads the request and
//  calls. Each refusal is `InterfaceError.invalidRequest` with the sentence the route has
//  always sent.

import BBCore
import BBEvents
import BBSerialization
import Foundation

extension AdminInterface {

  /// The ids in a mark-read request: the `ids` list as sent, then a single `id` appended.
  ///
  /// Ids may arrive as NUMBERS or as strings, and reading only strings was actively
  /// destructive rather than merely lossy. The reference's alert `id` is an autoincrement
  /// integer, so a client holding one sends `{"ids": [6]}`; reading only strings yielded
  /// nothing, nothing meant "all", and asking to mark one alert read marked EVERY alert read.
  ///
  /// The routes read both fields through their declarations (`ServerMarkAlertReadInput`)
  /// and hand them here.
  package static func alertIdentifiers(ids: [JSONValue]?, id: JSONValue?) -> [String] {
    func identifier(_ value: JSONValue) -> String? {
      value.stringValue ?? value.intValue.map(String.init)
    }
    var identifiers = ids?.compactMap(identifier) ?? []
    if let single = id.flatMap(identifier) { identifiers.append(single) }
    return identifiers
  }

  /// `alertIdentifiers(ids:id:)` over a whole body, for a caller holding one.
  package static func alertIdentifiers(v1 body: JSONValue) -> [String] {
    alertIdentifiers(ids: body["ids"]?.arrayValue, id: body["id"])
  }

  /// `alertIdentifiers(ids:id:)`, refused when it names none.
  ///
  /// Empty is a 400, matching the reference (`if (isEmpty(ids)) throw new BadRequest`).
  /// Treating empty as "all" is a behavior the reference does not have, and it is what would
  /// turn a parse failure into data loss. The app's "Mark All Read" does not come through
  /// here: it calls `AlertCenter.markAllRead` in process, so nothing depends on it.
  package static func requireAlertIdentifiers(ids: [JSONValue]?, id: JSONValue?) throws
    -> [String]
  {
    let identifiers = alertIdentifiers(ids: ids, id: id)
    guard !identifiers.isEmpty else {
      throw InterfaceError.invalidRequest("No alert IDs provided!")
    }
    return identifiers
  }

  /// `requireAlertIdentifiers(ids:id:)` over a whole body, for a caller holding one.
  package static func requireAlertIdentifiers(v1 body: JSONValue) throws -> [String] {
    try requireAlertIdentifiers(ids: body["ids"]?.arrayValue, id: body["id"])
  }

  /// What the caller asked to do to a webhook's signing secret, from the value it sent: the
  /// routes read it through their declarations (`WebhookCreateInput.signing_secret`).
  ///
  /// Absent leaves it, as an absent `followRedirects` leaves the redirect policy: absent
  /// must mean "leave it" rather than "turn it off", or a client re-registering its webhook
  /// after a reinstall would disarm what the operator had set. A non-empty string sets it;
  /// `null` or `""` removes it, which is how a client turns signing off without deleting the
  /// webhook. Anything else is refused rather than read as absent: a
  /// client that sent a secret and got an unsigned webhook back would find out only when its
  /// receiver accepted a forgery. `signing_secret` is the spelling the Electron server's
  /// proposal uses, and `signingSecret` is read as well.
  ///
  /// The response never carries the secret back, only `hasSigningSecret`: the caller already
  /// has it, and every response is one more place it would be logged.
  package static func webhookSigningSecret(
    sent raw: JSONValue?
  ) throws -> WebhookSigningSecretChange? {
    guard let raw else { return nil }
    if raw.isNull { return .remove }
    guard let secret = raw.stringValue else {
      throw InterfaceError.invalidRequest("Webhook signing_secret must be a string!")
    }
    return secret.isEmpty ? .remove : .set(secret)
  }

  /// `webhookSigningSecret(sent:)` over a whole body, for a caller holding one.
  package static func webhookSigningSecret(
    v1 values: RequestValues
  ) throws -> WebhookSigningSecretChange? {
    try webhookSigningSecret(sent: values["signing_secret"] ?? values["signingSecret"])
  }

  /// The event names in a webhook body, or nil when the client named none.
  ///
  /// The SHAPE only: an array of strings, refused otherwise in the reference's words, rather
  /// than `compactMap`ped into whatever survives. Which names a webhook may subscribe to is
  /// `webhookEvents`, checked by `createWebhook` and `updateWebhook` for every caller.
  package static func webhookEventNames(v1 raw: JSONValue?) throws -> [String]? {
    guard let raw, !raw.isNull else { return nil }
    guard let elements = raw.arrayValue else {
      throw InterfaceError.invalidRequest("Webhook events must be an array!")
    }
    return try elements.map { element in
      guard let name = element.stringValue else {
        throw InterfaceError.invalidRequest("Webhook events must be strings!")
      }
      return name
    }
  }
}
