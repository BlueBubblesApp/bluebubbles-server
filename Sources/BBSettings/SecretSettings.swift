//  SecretSettings
//  The Keychain half of the settings store: reading a secret, and committing a batch's
//  secrets so that a failure of the database half puts every one of them back.
//
//  The Keychain cannot join a database transaction, so a write that touches both is two
//  phases: stage the secrets, recording what each replaced; run the transaction; and if it
//  fails, restore. The Keychain goes FIRST because it is the half that can still be undone
//  once the other has failed, and the caller then sees a write that did nothing rather than
//  one that half-happened. The protocol is one function here because each of its three ways
//  of going wrong is silent:
//
//  - a previous value read with `try?` records "nothing was here", and the rollback DELETES
//    a live credential instead of restoring it;
//  - a stage that fails partway leaves its earlier secrets written under rows that never
//    landed;
//  - an undo that throws replaces the error the caller needed with one about the undo.
//
//  It keeps no state about failures. Which keys are unreadable and which alerts are owed is
//  the store's, because every read shares that bookkeeping.

/// The settings store's view of the Keychain.
struct SecretSettings: Sendable {

  let store: any SecretStore

  struct Write: Sendable {
    let key: String
    let value: String
  }

  func read(_ key: String) throws -> String? { try store.get(key) }

  func contains(_ key: String) throws -> Bool { try store.contains(key) }

  /// Deletes `key` from the Keychain before running `persist`, restoring the previous
  /// credential if `persist` throws. Mirrors `commit` so a failed database delete cannot
  /// drop a live Keychain item and a failed Keychain delete leaves the database untouched.
  func remove(
    _ key: String,
    isolation: isolated (any Actor)? = #isolation,
    around persist: () async throws -> Void
  ) async throws {
    let previous = try store.get(key)
    try store.delete(key)
    do {
      try await persist()
    } catch {
      if let previous {
        // Discarded: the caller is being handed the database error that forced this undo.
        try? store.set(key, value: previous)
      }
      throw error
    }
  }

  /// Stages `writes`, runs `persist`, and puts the Keychain back as it was if either fails.
  ///
  /// Runs on the caller's actor, so staging happens synchronously on the store, inside its
  /// write lane.
  ///
  /// - Returns: the keys whose new value differs from what the Keychain held. A secret's row
  ///   carries no value to compare, so this is the only place that can say whether a secret
  ///   write moved anything, and announcing an unchanged one restarts whoever watches it.
  func commit(
    _ writes: [Write],
    isolation: isolated (any Actor)? = #isolation,
    around persist: () async throws -> Void
  ) async throws -> Set<String> {
    let restore = try stage(writes)

    // The FIRST previous value for a key, which is what the Keychain held before this batch.
    let previous = Dictionary(
      restore.map { ($0.key, $0.previous ?? "") }, uniquingKeysWith: { first, _ in first })
    let moved = Set(writes.filter { previous[$0.key] != $0.value }.map(\.key))

    do {
      try await persist()
    } catch {
      rollBack(restore)
      throw error
    }
    return moved
  }

  /// What one staged write replaced: nil when there was nothing there.
  private typealias Replaced = (key: String, previous: String?)

  /// Writes each secret and returns what it replaced. Its own failure rolls back what it had
  /// already written.
  private func stage(_ writes: [Write]) throws -> [Replaced] {
    var restore: [Replaced] = []
    do {
      for write in writes {
        // `try`, not `try?`. A swallowed read would record `nil` ("there was nothing here
        // before") and a rollback after an unreadable Keychain would then DELETE the existing
        // secret rather than restore it. Failing the write is also the right call on its own
        // terms: a Keychain we cannot read is not one we should be writing to.
        restore.append((write.key, try store.get(write.key)))
        try store.set(write.key, value: write.value)
      }
    } catch {
      rollBack(restore)
      throw error
    }
    return restore
  }

  /// Best-effort undo, newest first.
  ///
  /// Best-effort because a Keychain that just refused a write may refuse the undo too.
  /// Failing loudly here would replace one problem with a worse one: the caller already has
  /// an error to report, and the database is untouched either way.
  private func rollBack(_ restore: [Replaced]) {
    for entry in restore.reversed() {
      if let previous = entry.previous {
        // Discarded: the caller is being handed the error that made this undo necessary.
        try? store.set(entry.key, value: previous)
      } else {
        // Discarded: the caller is being handed the error that made this undo necessary.
        try? store.delete(entry.key)
      }
    }
  }
}
