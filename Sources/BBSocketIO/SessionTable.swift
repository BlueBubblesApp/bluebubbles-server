//  SessionTable
//  Every Engine.IO session this server holds, which of them still owe a credential, and which
//  of them a broadcast reaches: one table behind one lock.
//
//  One table rather than a map per question, because the answers change together. A session
//  that leaves has to leave the session map, the deferred-auth pool and the broadcast set at
//  the same instant. Kept as three maps on two actors, every change was a run of awaits, and
//  whatever ran between them saw a session in one map and not another: a CONNECT whose
//  credential check was in flight when the reaper collected its session went on to register
//  it for broadcast, and nothing ever unregistered it.
//
//  `EngineIOServer` is the only writer. `SocketServer` reads it through `SessionDirectory`,
//  which has no mutating member, so a broadcast can neither add a connection nor drop one.

import BBCore

/// The sessions, and the two subsets of them that the engine and the broadcaster ask about.
///
/// A class around a `Locked` rather than state on either actor, so a read from the broadcaster
/// and a change from the engine are each one critical section with no await inside it.
final class SessionTable: Sendable {

  private struct State: Sendable {
    var sessions: [String: EngineIOSession] = [:]
    /// Sessions handshook but not yet authenticated. Always a subset of `sessions`.
    var awaitingAuth: Set<String> = []
    /// What a broadcast reaches. A session joins once it has authenticated and its
    /// namespace is open; a connection a test registers directly need not be a session.
    var targets: [SocketID: any SocketConnection] = [:]
  }

  private let state = Locked(State())

  init() {}

  /// The read-only face the broadcaster is given.
  var directory: SessionDirectory { SessionDirectory(table: self) }

  // MARK: - Reads

  func session(_ sid: String) -> EngineIOSession? {
    state.withLock { $0.sessions[sid] }
  }

  var sessionCount: Int { state.withLock { $0.sessions.count } }

  var awaitingAuthCount: Int { state.withLock { $0.awaitingAuth.count } }

  /// Whether this session still owes its credential. False for one that has left.
  func isAwaitingAuth(_ sid: String) -> Bool {
    state.withLock { $0.awaitingAuth.contains(sid) }
  }

  /// The sessions still owing a credential, with their sids.
  var sessionsAwaitingAuth: [(sid: String, session: EngineIOSession)] {
    state.withLock { held in
      held.awaitingAuth.compactMap { sid in held.sessions[sid].map { (sid, $0) } }
    }
  }

  /// Every session, with its sid. A snapshot: the table may change while the caller walks it.
  var allSessions: [(sid: String, session: EngineIOSession)] {
    state.withLock { $0.sessions.map { (sid: $0.key, session: $0.value) } }
  }

  var targets: [any SocketConnection] { state.withLock { Array($0.targets.values) } }

  var targetCount: Int { state.withLock { $0.targets.count } }

  // MARK: - Writes (`EngineIOServer` only)

  /// Adds an authenticated session. It is not a broadcast target until `admitToBroadcast`.
  func insert(_ session: EngineIOSession) {
    state.withLock { $0.sessions[session.id.rawValue] = session }
  }

  /// Adds a session that still owes its credential, if the pool has room.
  ///
  /// The count and the insert are one critical section, so two handshakes arriving together
  /// cannot both pass a check against the same count.
  func insertAwaitingAuth(_ session: EngineIOSession, limit: Int) -> Bool {
    state.withLock { held in
      guard held.awaitingAuth.count < limit else { return false }
      let sid = session.id.rawValue
      held.sessions[sid] = session
      held.awaitingAuth.insert(sid)
      return true
    }
  }

  /// Makes a session a broadcast target, and takes it out of the deferred-auth pool.
  ///
  /// False, and nothing changed, when the session has already left: a session collected while
  /// its CONNECT was being checked must not come back as a target nothing will remove.
  func admitToBroadcast(_ sid: String) -> Bool {
    state.withLock { held in
      guard let session = held.sessions[sid] else { return false }
      held.awaitingAuth.remove(sid)
      held.targets[session.id] = session
      return true
    }
  }

  /// Registers a connection that is not one of this table's sessions, as a broadcast target.
  ///
  /// For a test driving `SocketServer.broadcast` with recording connections. The engine
  /// itself only ever admits its own sessions, through `admitToBroadcast`.
  func addTarget(_ connection: any SocketConnection) {
    state.withLock { $0.targets[connection.id] = connection }
  }

  /// Stops broadcasting to a session that has disconnected its namespace but not yet left.
  func withdrawFromBroadcast(_ id: SocketID) {
    _ = state.withLock { $0.targets.removeValue(forKey: id) }
  }

  /// Takes a session out of every part of the table at once. The session, or nil when it
  /// had already gone.
  func remove(_ sid: String) -> EngineIOSession? {
    state.withLock { held in
      held.awaitingAuth.remove(sid)
      guard let session = held.sessions.removeValue(forKey: sid) else { return nil }
      held.targets.removeValue(forKey: session.id)
      return session
    }
  }

  /// Empties the table, and answers every session that was in it.
  func removeAll() -> [EngineIOSession] {
    state.withLock { held in
      let all = Array(held.sessions.values)
      held = State()
      return all
    }
  }
}

/// What a broadcast reaches, read-only.
///
/// The broadcaster's whole view of the session table. No member changes it: who is connected
/// is decided by the Engine.IO state machine, which is the one place that sees a handshake, a
/// CONNECT and a close.
package struct SessionDirectory: Sendable {

  let table: SessionTable

  /// The connections a broadcast is written to, as of now.
  var targets: [any SocketConnection] { table.targets }

  /// How many connections a broadcast reaches.
  package var targetCount: Int { table.targetCount }
}
