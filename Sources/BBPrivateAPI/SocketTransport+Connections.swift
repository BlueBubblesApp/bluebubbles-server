//  SocketTransport+Connections
//  The bookkeeping for verified helper connections, and the one way a live connection is
//  dropped. `HelperConnections` keeps the tables that have to move together, and
//  `drop` is the one place a live connection is forgotten, for a closed socket and a failed
//  write alike.
//
//  One slice of `SocketTransport`; the type, its stored state and the subscriber streams are
//  in `SocketTransport.swift`.

import BBPrivateAPIContract
import Foundation
import NIOCore

extension SocketTransport {

  /// The helper closed its socket. Called from the frame lane, behind every frame the
  /// connection delivered, so a reply that arrived before the close has already answered
  /// its request and only the unanswered are failed.
  func remove(client channel: any Channel) async {
    await fail(drop(ObjectIdentifier(channel)), with: PrivateAPIError.notConnected)
    if connections.isEmpty {
      await transactions.failAll(with: PrivateAPIError.notConnected)
    }
  }

  /// Forgets a connection that is gone, however that was found out, and hands back the
  /// transactions it was carrying, which can no longer be answered.
  ///
  /// The ONE place a connection is dropped, for a closed socket and a failed write alike,
  /// because a partial drop is wrong in both directions. Taking a registration away without
  /// announcing it leaves the runtime's state and the registry's health reporting a helper
  /// that is gone, and the close that follows finds nothing left to announce; keeping it
  /// leaves `connectedProcesses` naming a helper with no connection behind it.
  ///
  /// Failing the transactions is the caller's, because only the caller knows where it stands
  /// against the frame lane: a close is in it, a failed write is not and queues them there.
  func drop(_ key: ObjectIdentifier) -> Set<String> {
    let dropped = connections.remove(key)
    for process in dropped.processes {
      logger.info("Helper disconnected", metadata: ["process": .string(process.rawValue)])
      for continuation in subscribers.values {
        continuation.yield(.helperDisconnected(host: process))
      }
    }
    if !dropped.inFlight.isEmpty {
      logger.warning(
        "A helper connection dropped with requests in flight",
        metadata: ["requests": .stringConvertible(dropped.inFlight.count)])
    }
    return dropped.inFlight
  }
}

/// The transport's bookkeeping for its helper connections, as one value.
///
/// Five tables move together: the live connections, which helper registered on which
/// connection (and the protocol version and capabilities it reported), the app each
/// connection's socket serves, which transactions each one is carrying, and which have
/// stopped answering the liveness probe. Dropping a connection has to touch all of them, and one that misses a table reports a helper that is
/// gone, or forgets one that is not (see `SocketTransport.drop`). `remove` is the only way
/// out, and it hands back what the caller has to announce and fail.
///
/// Generic over the connection so the bookkeeping is testable without a socket.
struct HelperConnections<Connection> {

  struct Entry {
    let key: ObjectIdentifier
    let connection: Connection
  }

  /// What a dropped connection leaves for the caller: the helpers to report as gone and the
  /// transactions that can no longer be answered.
  struct Dropped: Equatable {
    var processes: [HelperHost] = []
    var inFlight: Set<String> = []
  }

  private var live: [ObjectIdentifier: Connection] = [:]
  /// The connection each helper registered on: the newest registration wins, so a helper
  /// that reconnected is reached on its new connection.
  private var registrations: [HelperHost: ObjectIdentifier] = [:]
  /// The protocol version each registered helper reported, by process.
  private var versions: [HelperHost: Int] = [:]
  /// What each registered helper reported resolving, by process.
  private var reports: [HelperHost: HelperCapabilityReport] = [:]
  /// The reads each registered helper reported meeting a selector its macOS lacks, by
  /// process: the latest report, which is cumulative for the helper's process.
  private var misses: [HelperHost: HelperMissingSelectorReport] = [:]
  /// Connections whose helper did not answer the last liveness probe in time. Routing skips
  /// them and `processes` leaves them out, until any reply arrives from one; see
  /// `SocketTransport+Liveness.swift`.
  private var unresponsive: Set<ObjectIdentifier> = []
  /// The app each connection's SOCKET serves, for the connections that arrived on one app's
  /// own socket. See `SocketTransport.Listener`.
  private var bound: [ObjectIdentifier: HelperHost] = [:]
  private var inFlight: [ObjectIdentifier: Set<String>] = [:]

  var isEmpty: Bool { live.isEmpty }
  var count: Int { live.count }
  var all: [Connection] { Array(live.values) }
  /// The helpers that REGISTERED and are answering, by process. A connection that has not
  /// sent its `ping`, whose `ping` was refused, or whose helper has stopped answering the
  /// liveness probe is in none of these: it is not a helper anything may count as connected.
  var processes: Set<HelperHost> {
    Set(registrations.filter { !unresponsive.contains($0.value) }.keys)
  }
  /// Every registered helper with a live connection, answering or not: what the liveness
  /// probe asks, so a helper that stopped answering is noticed when it starts again.
  var registered: [(process: HelperHost, key: ObjectIdentifier)] {
    registrations.filter { live[$0.value] != nil }.map { ($0.key, $0.value) }
      .sorted { $0.process < $1.process }
  }
  /// The protocol version each registered helper reported.
  var protocolVersions: [HelperHost: Int] { versions }

  /// Records a live connection.
  mutating func add(_ connection: Connection, as key: ObjectIdentifier) {
    live[key] = connection
  }

  /// Records which app the socket `key` arrived on serves; nil records nothing.
  mutating func bind(_ key: ObjectIdentifier, to host: HelperHost?) {
    if let host { bound[key] = host }
  }

  /// Records that `process` registered on the connection `key`, unless the connection's
  /// socket serves a different app.
  ///
  /// Not checked against `live`: a registration can be decoded before `accept` has recorded
  /// its connection, and refusing it would lose the helper's one announcement. Lookups check
  /// instead. It IS checked against the socket, because that is recorded first.
  /// - Returns: nil when registered; otherwise the app the socket serves, and nothing is
  ///   recorded.
  mutating func register(
    _ process: HelperHost, version: Int? = nil,
    capabilities: HelperCapabilityReport? = nil, on key: ObjectIdentifier
  ) -> HelperHost? {
    if let host = bound[key], host != process { return host }
    registrations[process] = key
    versions[process] = version
    reports[process] = capabilities
    misses[process] = nil
    return nil
  }

  /// What `process` reported resolving when it registered, or nil when it reported nothing.
  func capabilities(of process: HelperHost) -> HelperCapabilityReport? { reports[process] }

  /// Every registered helper's latest missing-selector report, omitting the empty ones.
  var missingSelectors: [HelperHost: HelperMissingSelectorReport] {
    misses.filter { registrations[$0.key] != nil && !$0.value.isEmpty }
  }

  /// Records `report` as what the helper on `key` has met so far, and answers the process
  /// and the entries it had not reported before, or nil when nothing is new or `key` carries
  /// no registered helper.
  mutating func noteMissing(
    _ report: HelperMissingSelectorReport, on key: ObjectIdentifier
  ) -> (process: HelperHost, added: [HelperMissingSelector])? {
    guard let process = registrations.first(where: { $0.value == key })?.key else { return nil }
    let known = Set(misses[process]?.selectors ?? [])
    misses[process] = report
    let added = report.selectors.filter { !known.contains($0) }
    return added.isEmpty ? nil : (process, added)
  }

  /// The live connection `process` registered on, or nil, including when its helper has
  /// stopped answering: a request sent there would wait out its whole budget.
  func connection(registeredAs process: HelperHost) -> Entry? {
    guard let key = registrations[process], !unresponsive.contains(key),
      let connection = live[key]
    else { return nil }
    return Entry(key: key, connection: connection)
  }

  /// The live connection `key`, answering or not: the liveness probe's own way in.
  func entry(for key: ObjectIdentifier) -> Entry? {
    live[key].map { Entry(key: key, connection: $0) }
  }

  /// Records whether the helper on `key` is answering, and answers the processes on it whose
  /// state this CHANGED, so a caller logs a transition once rather than every probe.
  mutating func setAnswering(_ answering: Bool, on key: ObjectIdentifier) -> [HelperHost] {
    let changed = answering ? unresponsive.remove(key) != nil : unresponsive.insert(key).inserted
    guard changed else { return [] }
    return registrations.filter { $0.value == key }.map(\.key).sorted()
  }

  mutating func carrying(_ transactionId: String, on key: ObjectIdentifier) {
    inFlight[key, default: []].insert(transactionId)
  }

  /// Forgets a finished transaction, wherever it was written.
  mutating func finished(_ transactionId: String) {
    for key in inFlight.keys { inFlight[key]?.remove(transactionId) }
  }

  /// Drops a connection and everything recorded against it.
  ///
  /// Idempotent: a write that fails and the close that follows it both arrive here, and the
  /// second finds nothing, so a helper is reported gone exactly once.
  mutating func remove(_ key: ObjectIdentifier) -> Dropped {
    live.removeValue(forKey: key)
    bound.removeValue(forKey: key)
    unresponsive.remove(key)
    var dropped = Dropped()
    for (process, identifier) in registrations where identifier == key {
      registrations.removeValue(forKey: process)
      versions.removeValue(forKey: process)
      reports.removeValue(forKey: process)
      misses.removeValue(forKey: process)
      dropped.processes.append(process)
    }
    dropped.processes.sort()
    dropped.inFlight = inFlight.removeValue(forKey: key) ?? []
    return dropped
  }

  mutating func removeAll() {
    live.removeAll()
    registrations.removeAll()
    versions.removeAll()
    reports.removeAll()
    misses.removeAll()
    unresponsive.removeAll()
    bound.removeAll()
    inFlight.removeAll()
  }
}
