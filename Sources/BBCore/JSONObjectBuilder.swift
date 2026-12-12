//  JSONObjectBuilder
//  Builds a JSON object while keeping absent keys absent.
//
//  A field absent from this macOS version is ABSENT from the JSON, not null, and clients
//  distinguish the two. Synthesized `Codable` and `encodeIfPresent` cannot say "absent because
//  this release lacks the column" as against "present and null", so every serializer of a
//  client response builds its objects through this instead.
//
//  In BBCore beside `JSONValue`, for the reason that file gives: a layer that only builds JSON
//  (the update checker, the `app.db` repositories) must not have to link the message
//  serializers, and through them the `chat.db` repositories, to do it. `AppcastTool`, the
//  release CLI, links the update checker and nothing else.

import Foundation

package struct JSONObjectBuilder {
  private var storage: [String: JSONValue] = [:]

  package init() {}

  /// Sets a key. Passing nil OMITS it.
  package mutating func set(_ key: String, _ value: JSONValue?) {
    guard let value else { return }
    storage[key] = value
  }

  /// Sets a key to a value or to explicit null: for fields that exist on this schema but
  /// have no value, such as an unread message's `dateRead`.
  package mutating func setOrNull(_ key: String, _ value: JSONValue?) {
    storage[key] = value ?? .null
  }

  /// Sets only when `condition` holds. This is how macOS-gated fields stay absent rather
  /// than becoming null on an older release.
  package mutating func setIf(
    _ condition: Bool, _ key: String, _ value: @autoclosure () -> JSONValue?
  ) {
    guard condition else { return }
    if let resolved = value() { storage[key] = resolved }
  }

  package mutating func setIfOrNull(
    _ condition: Bool, _ key: String, _ value: @autoclosure () -> JSONValue?
  ) {
    guard condition else { return }
    storage[key] = value() ?? .null
  }

  package func build() -> JSONValue { .object(storage) }
  package var keys: Set<String> { Set(storage.keys) }
}
