//  Webhook+Serialization
//  The v1 webhook routes' wire shape, in the domain layer that vends the record.
//
//  Not on the record in BBAppStore, which is storage: a projection there made the storage
//  module depend on the serialization layer, and through it on the chat.db readers, for one
//  date format. `EntityDateShapeTests` and the recorded webhook fixtures hold the bytes.

import BBAppStore
import BBCore
import BBSerialization
import Foundation

extension Webhook {
  /// The stored event names as the wire sends them. A stored list that is not JSON reads as
  /// none, which is what both versions have always sent for it: the row is still answered.
  var eventList: JSONValue { (try? JSONValue.parse(Data(events.utf8))) ?? .array([]) }

  package var json: JSONValue {
    .object([
      "id": .int64(id ?? 0),
      "url": .string(url),
      "events": eventList,
      // ISO, not epoch milliseconds. The reference returns the TypeORM ENTITY and nothing
      // converts this column, so `JSON.stringify` renders the `Date` as a string — the same
      // `@CreateDateColumn()` that produces an ISO `created` on a scheduled message, which a
      // node-recorded fixture shows directly. A client calling `DateTime.parse` on an
      // epoch-millisecond number throws. See `WireDate`.
      "created": .string(WireDate.iso(createdAt)),
      // ADDED to the v1 shape, and declared in `acceptedDifferences`. A client that does not
      // know the key ignores it; one that does can show the toggle the settings window shows.
      "followRedirects": .bool(followRedirects),
      // ADDED, like `followRedirects`. Whether a secret is set, and never the secret: it is
      // shown once, in the response that set it, and nowhere after. See `WebhookSigningKeyring`.
      "hasSigningSecret": .bool(hasSigningSecret),
    ])
  }
}
