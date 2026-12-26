//  ScheduledMessage+Serialization
//  The v1 scheduled-message routes' wire shape, in the domain layer that vends the record.
//
//  Not on the record in BBAppStore, which is storage: a projection there made the storage
//  module depend on the serialization layer for one date format. `ScheduleWriteShapeTests`
//  holds it to the recorded fixtures.

import BBAppStore
import BBCore
import BBSerialization
import Foundation

extension ScheduledMessage {
  /// ISO 8601 STRINGS for the three dates, not epoch milliseconds.
  ///
  /// Third place this has come up, and the rule that separates them is worth stating once:
  /// the contract's epoch-milliseconds rule governs the MESSAGE serializers, where the
  /// reference converts by hand with `.getTime()`. This route returns a TypeORM entity, and
  /// `scheduledFor`, `sentAt` and `created` are `Date` columns on it, so `JSON.stringify`
  /// renders them as ISO, exactly as it does for `alert.created` and for the dates inside a
  /// decoded `chat.properties` blob.
  ///
  /// Measured against a live Electron server: `"2026-08-30T16:24:00.000Z"` there against
  /// `1787869718000` here, on all three fields at once.
  package var json: JSONValue {
    var object = JSONObjectBuilder()
    object.set("id", .int64(id ?? 0))
    object.set("type", .string(type))
    object.set("payload", (try? JSONValue.parse(payload)) ?? .null)
    object.set("scheduledFor", .string(WireDate.iso(scheduledFor)))
    // NEVER null: the column is `nullable: false` on the reference and a one-shot carries
    // `{"type":"once", …}` just as a recurring one carries `{"type":"recurring", …}`.
    // Falling back to an object rather than null keeps a client from having to handle a
    // case the reference cannot produce.
    object.set(
      "schedule",
      schedule.flatMap { try? JSONValue.parse($0) } ?? .object(["type": .string("once")])
    )
    object.set("status", .string(status))
    object.setOrNull("error", error.map(JSONValue.string))
    object.setOrNull("sentAt", sentAt.map { .string(WireDate.iso($0)) })
    object.set("created", .string(WireDate.iso(createdAt)))
    return object.build()
  }
}
