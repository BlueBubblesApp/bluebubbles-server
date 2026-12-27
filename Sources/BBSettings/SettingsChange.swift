//  SettingsChange
//  What a settings write announces: to the services that watch a key, the keys that moved
//  and who moved them; to the audit log, what each one was and is.
//
//  Deliberately not the whole settings object. Services react to what moved, and the
//  registry routes on the intersection with the keys each one watches.

import Foundation

/// What one `write` or `remove` did, for an audit log.
///
/// Values travel as the JSON the row holds (`"abc"`, `1234`, `true`) rather than as decoded
/// Swift values, so the store does not have to know every type a dynamic key can take. Nil
/// means unset, and a secret has nil for both: the record is that the key changed.
package struct SettingsWriteRecord: Sendable, Equatable {

  package struct Change: Sendable, Equatable {
    package let key: String
    package let isSecret: Bool
    package let previousJSON: Data?
    package let currentJSON: Data?

    package init(key: String, isSecret: Bool, previousJSON: Data?, currentJSON: Data?) {
      self.key = key
      self.isSecret = isSecret
      self.previousJSON = previousJSON
      self.currentJSON = currentJSON
    }
  }

  /// Keys whose stored value moved, with what it was and what it is.
  package let changes: [Change]
  package let removedKeys: [String]

  package init(changes: [Change], removedKeys: [String]) {
    self.changes = changes
    self.removedKeys = removedKeys
  }
}

/// Somewhere a settings change is reported. Synchronous and non-throwing on purpose: it is
/// called inside the store's write lane, with the caller's task-local actor still in scope,
/// and must hand the record on without waiting.
package protocol SettingsWriteObserving: Sendable {
  func settingsDidChange(_ record: SettingsWriteRecord)
}

/// Who made a write, when it was a service writing through its own scope.
///
/// The service's identifier, carried as a string because this module sits below the one that
/// declares `ServiceIdentifier`. `ScopedSettings` is the only thing that tags a write, so a
/// write with no writer was made by a person, a request, a migration or the composition root.
package struct SettingsWriter: Hashable, Sendable, CustomStringConvertible {
  package let rawValue: String
  package init(_ rawValue: String) { self.rawValue = rawValue }
  package var description: String { rawValue }
}

/// The set of keys that changed, and which service wrote each one it wrote.
///
/// The writer is what lets the registry hand a service's own write back to everybody EXCEPT
/// that service: a connection method storing a value in its own field (zrok saving the token
/// of the share it has just reserved) is not an edit, and restarting on it would restart the
/// tunnel mid-start. The writer is per KEY, so a person's edit of another key in the same
/// batch still reaches the service.
package struct SettingsChange: Sendable, Equatable {
  package let changedKeys: Set<String>
  /// The service that wrote each key, for the keys a service wrote. A key absent here was
  /// written by somebody else, and is an edit to every service that watches it.
  package let writers: [String: SettingsWriter]

  package init(changedKeys: Set<String>, writers: [String: SettingsWriter] = [:]) {
    self.changedKeys = changedKeys
    self.writers = writers.filter { changedKeys.contains($0.key) }
  }

  /// Every key written by `writer`.
  package init(changedKeys: Set<String>, writtenBy writer: SettingsWriter?) {
    self.init(
      changedKeys: changedKeys,
      writers: writer.map { writer in
        Dictionary(uniqueKeysWithValues: changedKeys.map { ($0, writer) })
      } ?? [:])
  }

  package func contains(_ key: String) -> Bool { changedKeys.contains(key) }
  package func intersects(_ keys: Set<String>) -> Bool { !changedKeys.isDisjoint(with: keys) }

  /// The service that wrote `key`, or nil when somebody else did.
  package func writer(of key: String) -> SettingsWriter? { writers[key] }

  /// This change as `writer` should see it: without the keys it wrote itself.
  package func excludingWrites(by writer: SettingsWriter) -> SettingsChange {
    let own = Set(writers.filter { $0.value == writer }.keys)
    guard !own.isEmpty else { return self }
    return SettingsChange(changedKeys: changedKeys.subtracting(own), writers: writers)
  }

  /// One change naming every key either names: how a follower that read late is told.
  ///
  /// A key keeps its writer only when both changes agree on it. A key one service wrote and
  /// somebody else also wrote before the follower read is an edit, because the follower can
  /// no longer tell which value it is looking at, and an edit restarts where a service's own
  /// write would not. The safe side of the merge is the restart.
  package func merged(with other: SettingsChange) -> SettingsChange {
    var writers: [String: SettingsWriter] = [:]
    for key in changedKeys.union(other.changedKeys) {
      switch (contains(key), other.contains(key)) {
      case (true, false): writers[key] = self.writers[key]
      case (false, true): writers[key] = other.writers[key]
      default:
        if let mine = self.writers[key], mine == other.writers[key] { writers[key] = mine }
      }
    }
    return SettingsChange(changedKeys: changedKeys.union(other.changedKeys), writers: writers)
  }
}
