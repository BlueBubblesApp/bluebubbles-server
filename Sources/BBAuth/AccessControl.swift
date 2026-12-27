//  AccessControl
//  Failure-only rate limiting, with an administered blocklist.
//
//  The dangerous part of access control is not the counting: it is deciding WHOSE failure it
//  is. Nearly every install sits behind Cloudflare, ngrok, or zrok, so the socket peer address
//  is the tunnel's egress, identical for every client. Counting against it means the first
//  brute-force attempt locks out the entire user base at once. That failure mode is worse
//  than the attack this defends against, so the resolution rules are the point and the
//  throttling is almost incidental:
//
//    - X-Forwarded-For is honored ONLY when the peer is a configured trusted proxy, and the
//      entry taken is the rightmost untrusted one: the leftmost is attacker-controlled. The
//      rules are `ProxyTrustPolicy`, in `ClientAddress.swift`.
//    - The active tunnel address is hard-allowlisted and can never be blocked, whatever the
//      counters say.
//    - When no per-client address can be established, we do NOT block, and we do not refuse
//      anyone either: `.throttled` raises an alert and counts, and a caller presenting a
//      correct credential is always let through. See `AccessDecision.refusesBeforeCredential`
//      for why that is the only answer available, and what it costs.
//
//  Successful requests are never counted. Some clients poll hard with valid credentials and
//  must never be throttled.
//
//  The durable half and the lane that writes it are `AccessControlPersistence.swift`; what
//  the operator is told is `AccessControlAlerts.swift`. The thresholds are
//  `AccessControlPolicy.swift`; the records and the decision are `AccessControlRecords.swift`.
//
//  See `docs/AUTH.md`.

import BBCore
import BBDiagnostics
import Foundation
import Logging

// MARK: - The service

/// The administered state as one value: who is blocked, who is exempt, and who is failing
/// without yet being either. Read together because they describe one subject from three
/// angles, and read as one so a page cannot show a fresh list beside a stale one.
package struct AccessControlSnapshot: Sendable {
  package let blocked: [BlockedClient]
  package let allowed: [AllowedClient]
  package let failures: [AuthFailureRecord]

  package init(blocked: [BlockedClient], allowed: [AllowedClient], failures: [AuthFailureRecord]) {
    self.blocked = blocked
    self.allowed = allowed
    self.failures = failures
  }
}

package actor AccessControlService {

  // Internal rather than private where the persistence lane, in its own file, reads them.
  var policy: AccessControlPolicy
  private let clock: any BBClock
  let alerts: (any AlertRaising)?
  let persistence: (any AccessControlPersistence)?
  /// Told about every block, unblock and allowlist edit. Optional for the reason `alerts` is:
  /// a test builds this with nothing behind it, and production wires the audit log.
  private let auditor: (any AccessControlAuditing)?
  let logger = Logger(label: "bluebubbles.access-control")

  var blocked: [String: BlockedClient] = [:]
  var allowlist: [AllowedClient] = []
  private var trust: ProxyTrustPolicy
  var recentFailures: [AuthFailureRecord] = []

  /// Sliding failure timestamps per address, and one bucket for unresolved clients.
  private var failureTimes: [String: [Date]] = [:]
  private var unresolvedFailureTimes: [Date] = []
  /// When the current unresolved-throttle alert window lapses, so throttling is announced
  /// once per window rather than on every failed request past `globalThreshold`.
  private var throttleAlertWindowEnd: Date?

  /// Per trusted-proxy peer: which forwarded addresses have FAILED, and when last.
  ///
  /// Recorded on failure rather than on every request, so a busy install with real traffic
  /// never accumulates anything here. See `AccessControlPolicy.forwardedChurnLimit`.
  private var forwardedChurn: [String: [String: Date]] = [:]
  /// Peers whose header we have stopped believing, and when that lapses.
  private var churnTripped: [String: Date] = [:]

  /// Survives a block expiring, so a repeat offender escalates rather than restarting at
  /// the base lockout each time.
  private var offenseHistory: [String: Int] = [:]

  /// The address `setActiveTunnelAddress` last granted, so the grant can be WITHDRAWN when
  /// the tunnel moves. Without it each new tunnel egress adds a permanently trusted
  /// address that is never removed, and a stale one keeps both its unblockable status and
  /// (worse) its authority to set `X-Forwarded-For`, which is the header the whole
  /// client-attribution model rests on.
  private var tunnelGrant: String?

  /// Whoever is following the administered state; see `changes()`.
  ///
  /// The newest snapshot only: each one is the whole state, so a follower that fell behind
  /// needs the last and nothing before it.
  private let observers = Broadcaster<AccessControlSnapshot>(.latest)
  /// Wakes at the earliest automatic expiry so a follower sees the block leave. Only ever
  /// scheduled while someone is following; nothing else needs the wake-up. A follower that
  /// leaves does not cancel it: the one wake-up already scheduled finds nobody and stops.
  private let expiryTask = OwnedTask()

  /// What still needs writing, and the one task writing it. See `AccessControlWriteLane`.
  var lane: AccessControlWriteLane

  package init(
    policy: AccessControlPolicy = AccessControlPolicy(),
    trust: ProxyTrustPolicy = ProxyTrustPolicy(),
    clock: any BBClock = SystemClock(),
    alerts: (any AlertRaising)? = nil,
    persistence: (any AccessControlPersistence)? = nil,
    auditor: (any AccessControlAuditing)? = nil,
    writeClock: any Clock<Duration> = ContinuousClock()
  ) {
    self.lane = AccessControlWriteLane(clock: writeClock)
    self.policy = policy
    self.trust = trust
    self.clock = clock
    self.alerts = alerts
    self.persistence = persistence
    self.auditor = auditor
  }

  // MARK: Configuration

  package func update(policy: AccessControlPolicy) {
    self.policy = policy
  }

  /// Replaces the trust rules, preserving the live tunnel grant.
  ///
  /// The grant is re-applied rather than carried over wholesale: an operator editing
  /// `trusted_proxies` must not silently revoke the running tunnel's privilege, and must
  /// not inherit a stale one either.
  package func update(trust newTrust: ProxyTrustPolicy) {
    let grant = tunnelGrant
    trust = newTrust
    tunnelGrant = nil
    if let grant { setActiveTunnelAddress(grant) }
  }

  /// Privileges a tunnel's EGRESS address: the address its traffic arrives FROM.
  ///
  /// **Nothing in the server calls this, and it is not "the guard that makes the whole
  /// feature safe to ship".** What actually keeps
  /// a shared tunnel from being locked out is the default trust policy: every bundled
  /// connection method runs as a child process on this Mac and reaches the listener over
  /// loopback, and `127.0.0.1` is both permanently allowlisted and a trusted proxy by
  /// default, so the forwarding header is believed and failures land on the real client
  /// behind it rather than on the tunnel. `SocketAccessControlTests.tunnelIsNotBlocked`
  /// pins that end to end.
  ///
  /// It is kept, rather than wired or deleted, and the reason is worth stating because the
  /// obvious wiring is a trap. The proxy coordinator's `onAddressChanged` carries the
  /// PUBLIC URL clients connect TO (`https://…trycloudflare.com`, `http://192.168.1.20:1234`),
  /// and this set is compared against a peer address by `isAlwaysAllowed`. Passing one to
  /// the other inserts a URL into a set of IPs: it matches nothing, so the grant stays dead
  /// while looking connected, which is worse than leaving it visibly unused.
  ///
  /// The deployment it is for is a REMOTE reverse proxy in front of this server, where a
  /// single egress IP genuinely exists and must never be blocked. This server has no
  /// connection method with that shape; an operator in it configures `trusted_proxies`,
  /// which is the documented mechanism and reaches the same two sets through
  /// `update(trust:)`. Wire this the day a connection method learns a real egress address.
  package func setActiveTunnelAddress(_ address: String?) {
    let normalized = address.map(ProxyTrustPolicy.normalize)
    guard normalized != tunnelGrant else { return }

    // Withdraw the previous grant first. A tunnel address is only privileged for as long
    // as it IS the tunnel; leaving the last one in place accumulates trusted addresses
    // across every reconnect and every provider switch.
    if let previous = tunnelGrant {
      trust.permanentAllowlist.remove(previous)
      trust.trustedProxies.remove(previous)
    }
    tunnelGrant = nil

    guard let normalized, !normalized.isEmpty else { return }
    trust.permanentAllowlist.insert(normalized)
    trust.trustedProxies.insert(normalized)
    blocked.removeValue(forKey: normalized)
    tunnelGrant = normalized
  }

  /// The address privileged as the tunnel egress, if any.
  package var activeTunnelAddress: String? { tunnelGrant }

  /// The private ranges the "trust my local network" switch manages.
  ///
  /// **This is that switch's IDENTITY, and the note is only its label.** Deciding whether
  /// the switch is on by comparing each allowlist entry's `note` against a copy of the words
  /// "Local network" matches a display string across a module boundary with nothing keeping
  /// the two in step: rewording either side makes the switch read OFF for a rule that is
  /// on, and flipping it then appends a second copy of every range. The project's rule is
  /// that identity is never a display string; this is the shared value that makes it true
  /// here.
  package static let localNetworkRanges: Set<String> = [
    "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "fc00::/7",
  ]

  /// What a person reads beside those ranges. A label, free to change.
  package static let localNetworkNote = "Local network"

  /// Whether an allowlist entry is one of the local-network ranges.
  ///
  /// Exposed so the UI asks rather than re-deriving it: a second implementation of this
  /// predicate is how the two came apart in the first place.
  package static func isLocalNetworkRange(_ cidr: String) -> Bool {
    localNetworkRanges.contains(cidr)
  }

  package func trustLocalNetwork(_ enabled: Bool) {
    // Private ranges are not trusted by default: a LAN is not automatically friendly.
    // But a LAN-only user gains little from blocking and loses a lot to a false
    // positive, so this is one toggle away.
    let ranges = Self.localNetworkRanges
    if enabled {
      let existing = Set(allowlist.map(\.cidr))
      for range in ranges where !existing.contains(range) {
        allowlist.append(
          AllowedClient(cidr: range, note: Self.localNetworkNote, createdAt: clock.now)
        )
      }
    } else {
      allowlist.removeAll { ranges.contains($0.cidr) }
    }
    persist(.allowlist)
    publish()
  }

  package func restore(
    blocked: [BlockedClient], allowlist: [AllowedClient], failures: [AuthFailureRecord] = []
  ) {
    for entry in blocked {
      self.blocked[entry.address] = entry
      offenseHistory[entry.address] = entry.offenseCount
    }
    self.allowlist = allowlist
    // **EVIDENCE, not enforcement, and the distinction is the whole reason this is not just
    // another restored collection.** `failureTimes` is the sliding window that decides
    // whether an address is blocked, and it is deliberately NOT seeded from these rows.
    //
    // Feeding them back in would mean a server restart could block somebody on the strength
    // of failures from days ago: ten stale rows for one address are ten rows, not ten
    // failures inside the current window, and `perClientThreshold` cannot tell the
    // difference. An administrator restarting the server while investigating an attack is
    // the most likely moment for that to fire, which is the worst possible moment.
    //
    // Blocks themselves DO survive, because they carry their own expiry and were already
    // decided. These are what was seen; the blocklist is what was done about it.
    self.recentFailures = failures.suffix(policy.failureHistoryLimit)
    publish()
  }

  /// Replaces both administered lists with a restored copy, and writes them.
  ///
  /// **Through this actor, never beneath it.** Each write lane pass rewrites a whole table
  /// from memory, so lists written to the tables with SQL while this service runs are
  /// overwritten by its next change: a client blocked automatically in the second it takes
  /// to write the rest of an import would put the previous lists back, undoing the restore
  /// with nobody told. Here memory is replaced BEFORE the first suspension, so a block
  /// arriving at any later point is added to the restored lists rather than to the
  /// replaced ones, and the
  /// tables are written by the lane, whose last pass always carries the newest state.
  ///
  /// REPLACES where `restore` merges. `restore` runs once, into an empty service, where the
  /// two are the same; here they are not. A block the restored list does not hold leaves
  /// memory too, and the escalation memory is reset to what the restored blocks carry,
  /// which is what a restart would read. The failure history is kept: it is what reached
  /// THIS server, and an archive does not carry it.
  ///
  /// Returns once the tables hold the restored lists, and throws when the last write of
  /// either one failed. The lists are in force either way; a failure means they are not
  /// yet durable, and the lane goes on retrying them (`AccessControlWriteLane.retryBackoff`).
  package func replaceAdministeredLists(
    blocked restoredBlocks: [BlockedClient], allowlist restoredAllowlist: [AllowedClient]
  ) async throws {
    blocked = [:]
    offenseHistory = [:]
    restore(blocked: restoredBlocks, allowlist: restoredAllowlist, failures: recentFailures)
    guard persistence != nil else { return }
    persist([.blocked, .allowlist])
    await lane.writer.flush()
    if let failure = lane.blockedWriteFailure ?? lane.allowlistWriteFailure {
      throw failure
    }
  }

  // MARK: Evaluation

  package func identity(peerAddress: String?, forwardedFor: String?) -> ClientIdentity {
    // A peer that has shown forwarded-address churn has its header IGNORED for the rest of
    // the window, which drops its traffic onto the `.unresolved` path.
    //
    // Deliberately a degrade to an existing route rather than new enforcement. `.unresolved`
    // is already the designed answer to "no way to tell these clients apart": global
    // throttling at a much higher threshold, and NO blocking, because the only address to
    // blame would be the proxy every client shares. So the attacker loses the fresh bucket
    // per request and lands under the global ceiling, while a real client behind that
    // tunnel is never blocked and — since success is never counted — is unaffected until
    // the global threshold is genuinely reached.
    if let peerAddress, !peerAddress.isEmpty {
      let peer = ProxyTrustPolicy.normalize(peerAddress)
      if let until = churnTripped[peer] {
        if until > clock.now { return .unresolved }
        churnTripped.removeValue(forKey: peer)
      }
    }
    return trust.resolve(peerAddress: peerAddress, forwardedFor: forwardedFor)
  }

  /// Records that `address`, reached through `peer`, has failed — and trips the peer when
  /// too many DISTINCT addresses behind it have.
  ///
  /// Only for an address we were told about by a trusted proxy. A direct peer cannot vary
  /// its own address without actually having those addresses, which is the thing this is
  /// not trying to defend against.
  private func noteForwardedFailure(peer: String?, address: String, at now: Date) async {
    guard let peer, !peer.isEmpty else { return }
    let normalizedPeer = ProxyTrustPolicy.normalize(peer)
    guard trust.isTrustedProxy(normalizedPeer), normalizedPeer != address else { return }

    forwardedChurn[normalizedPeer, default: [:]][address] = now
    let distinct = forwardedChurn[normalizedPeer]?.count ?? 0
    guard distinct >= policy.forwardedChurnLimit, churnTripped[normalizedPeer] == nil
    else { return }

    churnTripped[normalizedPeer] = now.addingTimeInterval(policy.window.seconds)
    forwardedChurn.removeValue(forKey: normalizedPeer)
    await raiseChurnAlert(distinct: distinct)
  }

  /// Called before authentication runs.
  ///
  /// `isEnabled` governs the AUTOMATIC half: counting failures, blocking on a threshold,
  /// and global throttling. It deliberately does not lift a block an administrator set by
  /// hand: turning off automatic rate limiting says "stop deciding this for me", not
  /// "unblock the address I explicitly blocked". Those two are silently the same switch
  /// otherwise, and the abusive client an operator banned comes straight back.
  package func evaluate(_ identity: ClientIdentity) -> AccessDecision {
    switch identity {
    case .unresolved:
      guard policy.isEnabled else { return .allow }
      prune()
      return unresolvedFailureTimes.count >= policy.globalThreshold ? .throttled : .allow

    case .address(let address):
      if isAlwaysAllowed(address) { return .allow }
      guard let entry = blocked[address] else { return .allow }
      guard entry.isActive(at: clock.now) else {
        blocked.removeValue(forKey: address)
        return .allow
      }
      // Automatic blocks expire and are the ones the toggle governs; a permanent block
      // is an administrator's standing decision and outlives it.
      guard policy.isEnabled || entry.isPermanent else { return .allow }
      return .blocked(until: entry.expiresAt)
    }
  }

  /// Called on an authentication failure that is genuinely the client's fault. A server
  /// misconfiguration must not reach here; see `AuthenticationFailure.countsAsAttempt`.
  @discardableResult
  package func recordFailure(
    _ identity: ClientIdentity,
    path: String,
    reason: String,
    peerAddress: String? = nil
  ) async -> AccessDecision {
    guard policy.isEnabled else { return .allow }
    let now = clock.now
    prune()
    // Every branch below appends to the history a follower shows, and one of them blocks.
    defer { publish() }

    switch identity {
    case .unresolved:
      unresolvedFailureTimes.append(now)
      if unresolvedFailureTimes.count > policy.globalThreshold {
        unresolvedFailureTimes.removeFirst(unresolvedFailureTimes.count - policy.globalThreshold)
      }
      appendHistory(address: nil, path: path, reason: reason, at: now)
      // Deliberately no block. There is nobody to block but the proxy.
      guard unresolvedFailureTimes.count >= policy.globalThreshold else { return .allow }
      if throttleAlertWindowEnd == nil {
        throttleAlertWindowEnd = now.addingTimeInterval(policy.window.seconds)
        await raiseThrottleAlert(failureCount: unresolvedFailureTimes.count)
      }
      return .throttled

    case .address(let address):
      appendHistory(address: address, path: path, reason: reason, at: now)
      // BEFORE the allowlist check. An allowlisted address is never blocked, so counting
      // its churn is the only thing standing between "forge a header naming an allowlisted
      // address" and an unlimited budget — which is exactly what `trust_local_network`
      // hands out when it is on.
      await noteForwardedFailure(peer: peerAddress, address: address, at: now)
      guard !isAlwaysAllowed(address) else { return .allow }

      failureTimes[address, default: []].append(now)
      let count = failureTimes[address]?.count ?? 0
      guard count >= policy.perClientThreshold else { return .allow }

      return await block(address: address, reason: reason, failureCount: count, at: now)
    }
  }

  /// Clears a client's counter. Called on success so an intermittently-wrong client that
  /// gets it right does not creep toward a block over hours.
  package func recordSuccess(_ identity: ClientIdentity) {
    guard case .address(let address) = identity else { return }
    failureTimes.removeValue(forKey: address)
  }

  /// Announced once per window, not once per request.
  ///
  /// Throttling means the server is under sustained attack from behind a proxy that gives
  /// us no way to tell clients apart, so there is no address to name and nothing to
  /// unblock, but the operator still needs to know it is happening. Deduped on a fixed key
  /// so an attack cannot turn the notification drawer into its own denial of service.
  /// Announced because it means someone local is forging forwarding headers, and that is
  /// not a condition an operator can infer from anything else the server shows.
  ///
  /// No address in the body or the log: the only one we have is the PEER, which on the
  /// default policy is loopback and names nothing, and the forwarded addresses are the
  /// attacker's invention. `Redaction` would pass a fabricated address through unchanged
  /// and it would read as a real accusation.
  private func raiseChurnAlert(distinct: Int) async {
    logger.warning(
      "Ignoring forwarded client addresses from a proxy after excessive churn",
      metadata: ["addressCount": .stringConvertible(distinct)])
    await alerts?.raise(AccessControlAlert.forwardedChurn(distinctAddresses: distinct))
  }

  private func raiseThrottleAlert(failureCount: Int) async {
    logger.warning(
      "Throttling failed logins from an unidentified source",
      metadata: ["failures": .stringConvertible(failureCount)])
    auditor?.record(.loginsThrottled(failureCount: failureCount))
    await alerts?.raise(AccessControlAlert.throttled(failureCount: failureCount))
  }

  private func block(
    address: String,
    reason: String,
    failureCount: Int,
    at now: Date
  ) async -> AccessDecision {
    let offenses = (offenseHistory[address] ?? 0) + 1
    offenseHistory[address] = offenses

    // Doubling per offense, capped. Never permanent automatically.
    let multiplier = Double(1 << min(offenses - 1, 10))
    let seconds = min(policy.baseLockout.seconds * multiplier, policy.maximumLockout.seconds)
    let expiry = now.addingTimeInterval(seconds)

    let existing = blocked[address]
    blocked[address] = BlockedClient(
      address: address,
      reason: reason,
      failureCount: failureCount,
      firstSeen: existing?.firstSeen ?? now,
      lastSeen: now,
      blockedAt: now,
      expiresAt: expiry,
      offenseCount: offenses
    )
    failureTimes.removeValue(forKey: address)
    // Enforced HERE as well as in `prune()`, because prune runs at the top of
    // `recordFailure` and this insert happens after it: without this the set settles one
    // above the ceiling forever, which is a small lie in exactly the place that justifies a
    // full-table rewrite on the set being bounded.
    capBlocked()
    persist(.blocked)
    auditor?.record(
      .clientBlocked(
        address: address, reason: reason, failureCount: failureCount, offenseCount: offenses,
        expiresAt: expiry))

    // What the alert says, for the log. The client is an IP and is named: it is what the
    // person unblocks.
    logger.warning(
      "Blocked a client after repeated failed logins",
      metadata: [
        "client": .string(address),
        "failures": .stringConvertible(failureCount),
        "offenses": .stringConvertible(offenses),
        "until": .string(AccessControlAlert.formatter.string(from: expiry)),
      ])

    // The alert carries the remedy: an .unblock action, so a false positive is one click
    // in the notification rather than a hunt through Settings.
    await alerts?.raise(
      AccessControlAlert.blocked(
        address: address, failureCount: failureCount, offenseCount: offenses, until: expiry))

    return .blocked(until: expiry)
  }

  // MARK: Observation

  /// The three lists as one value, as the Security page shows them.
  package func snapshot() -> AccessControlSnapshot {
    AccessControlSnapshot(
      blocked: blockedClients(), allowed: allowedClients(), failures: failures()
    )
  }

  /// Every change to the administered state, for a page that shows it.
  ///
  /// Yields on a block, an unblock, an allowlist edit, a recorded failure, and (the case
  /// nothing else covers) an automatic block EXPIRING. Expiry is a moment on the clock and
  /// not a call, so while anyone is following, a task sleeps until the earliest one and
  /// prunes; without this a page showed "expires in 4 minutes" until something else
  /// happened to touch the service, and offered Unblock on an entry that was already gone.
  /// Same shape as `ToolManager.stream()`.
  package func changes() -> AsyncStream<AccessControlSnapshot> {
    let stream = observers.stream()
    scheduleExpiry()
    return stream
  }

  private func publish() {
    guard observers.hasFollowers else { return }
    observers.send(snapshot())
    scheduleExpiry()
  }

  /// Sleeps until the earliest automatic block lapses, then drops it and tells followers.
  ///
  /// Re-armed on every publish, because every publish may have changed which block is
  /// earliest. Measured against `clock.now` rather than the wall clock, so a test's manual
  /// clock and the real one agree on how long "until it expires" is.
  private func scheduleExpiry() {
    expiryTask.cancel()
    guard observers.hasFollowers else { return }
    let now = clock.now
    guard let earliest = blocked.values.compactMap(\.expiresAt).filter({ $0 > now }).min()
    else { return }
    // A hair after, so `isActive` is false when the prune runs rather than equal.
    let delay = earliest.timeIntervalSince(now) + 0.05
    expiryTask.run { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      await self?.expire()
    }
  }

  private func expire() {
    prune()
    publish()
  }

  // MARK: Administration

  package func blockedClients() -> [BlockedClient] {
    let now = clock.now
    return blocked.values.filter { $0.isActive(at: now) }.sorted { $0.blockedAt > $1.blockedAt }
  }

  package func allowedClients() -> [AllowedClient] { allowlist }

  package func failures(limit: Int = 100) -> [AuthFailureRecord] {
    Array(recentFailures.suffix(limit).reversed())
  }

  package func unblock(address: String) {
    let normalized = ProxyTrustPolicy.normalize(address)
    if blocked.removeValue(forKey: normalized) != nil {
      logger.info("Unblocked a client", metadata: ["client": .string(normalized)])
      // Only a block that existed: `allow` calls this for every literal address it
      // allowlists, and "unblocked" a client that was never blocked would be a record of
      // nothing.
      auditor?.record(.clientUnblocked(address: normalized))
    }
    failureTimes.removeValue(forKey: normalized)
    persist(.blocked)
    // The offense count is cleared too: an admin unblocking is saying this was a false
    // positive, so the next block should start from the base lockout rather than
    // escalating on top of a mistake.
    offenseHistory.removeValue(forKey: normalized)
    publish()
  }

  /// - Returns: false when no blocked entry has `id`, so the caller can say so rather than
  ///   report an unblock that did not happen.
  @discardableResult
  package func unblock(id: UUID) -> Bool {
    guard let entry = blocked.values.first(where: { $0.id == id }) else { return false }
    unblock(address: entry.address)
    return true
  }

  package func clearAllBlocks() {
    logger.info(
      "Cleared every block", metadata: ["blocked": .stringConvertible(blocked.count)])
    auditor?.record(.blocksCleared(count: blocked.count))
    blocked.removeAll()
    failureTimes.removeAll()
    unresolvedFailureTimes.removeAll()
    forwardedChurn.removeAll()
    churnTripped.removeAll()
    offenseHistory.removeAll()
    persist(.blocked)
    publish()
  }

  /// Adds an address or CIDR block to the allowlist, or refuses a pattern that can never
  /// match.
  ///
  /// **The validation is HERE, not at the call sites, and that is the fix.** `isValidPattern`
  /// was written for this and then called from exactly one of the two callers: the Security
  /// page checked, and `POST /api/v1/server/security/allow` did not, so a mistyped range sent
  /// over the API was appended, echoed back with a 201-looking body, and listed on the
  /// Security page looking active while `matches` never matched it. That is the precise bug
  /// `isValidPattern`'s own header says it exists to prevent, re-entering through the door
  /// nobody guarded. A rule enforced at one of two call sites is not enforced.
  ///
  /// - Returns: The stored entry, or nil when `cidr` is not an address or a CIDR block. Nil
  ///   rather than a throw because BBAuth has no error vocabulary the HTTP layer maps, and a
  ///   refusal the caller MUST unwrap is what the silent append lacked; the handler turns it
  ///   into a 400 and the page into the message beside the field.
  @discardableResult
  package func allow(cidr: String, note: String? = nil) -> AllowedClient? {
    let entry = cidr.trimmingCharacters(in: .whitespaces)
    guard CIDR.isValidPattern(entry) else {
      logger.warning(
        "Refused an allowlist entry that could never match",
        metadata: ["client": .string(entry)])
      return nil
    }
    let stored = AllowedClient(cidr: entry, note: note, createdAt: clock.now)
    // REPLACES an entry for the same range rather than adding a second: the range is the
    // entry's identity (`AccessControlEntryID`) and is unique in `allowed_client`, so a
    // duplicate would share an id and fail the whole table's next save.
    allowlist.removeAll { $0.cidr == entry }
    allowlist.append(stored)
    logger.info("Allowlisted a client", metadata: ["client": .string(entry)])
    auditor?.record(.clientAllowlisted(cidr: entry, note: note))
    // Allowlisting implies unblocking, which is what "Unblock and allowlist" needs.
    if !entry.contains("/") { unblock(address: entry) }
    persist(.allowlist)
    publish()
    return stored
  }

  /// - Returns: false when no allowlist entry has `id`, for the reason `unblock(id:)` gives.
  @discardableResult
  package func disallow(id: UUID) -> Bool {
    guard let entry = allowlist.first(where: { $0.id == id }) else { return false }
    logger.info("Removed a client from the allowlist", metadata: ["client": .string(entry.cidr)])
    auditor?.record(.allowlistEntryRemoved(cidr: entry.cidr))
    allowlist.removeAll { $0.id == id }
    persist(.allowlist)
    publish()
    return true
  }

  package func blockPermanently(address: String, reason: String) {
    let normalized = ProxyTrustPolicy.normalize(address)
    guard !isAlwaysAllowed(normalized) else { return }
    logger.info(
      "Blocked a client permanently",
      metadata: ["client": .string(normalized), "reason": .string(reason)])
    auditor?.record(.clientBlockedPermanently(address: normalized, reason: reason))
    let now = clock.now
    let existing = blocked[normalized]
    blocked[normalized] = BlockedClient(
      address: normalized,
      reason: reason,
      failureCount: existing?.failureCount ?? 0,
      firstSeen: existing?.firstSeen ?? now,
      lastSeen: now,
      blockedAt: now,
      expiresAt: nil,
      offenseCount: existing?.offenseCount ?? 1
    )
    persist(.blocked)
    publish()
  }

  // MARK: Internals

  private func isAlwaysAllowed(_ address: String) -> Bool {
    if trust.permanentAllowlist.contains(address) { return true }
    return allowlist.contains { CIDR.matches(address: address, pattern: $0.cidr) }
  }

  private func prune() {
    let now = clock.now
    let cutoff = now.addingTimeInterval(-policy.window.seconds)
    for (address, times) in failureTimes {
      let kept = times.filter { $0 > cutoff }
      if kept.isEmpty {
        failureTimes.removeValue(forKey: address)
      } else {
        failureTimes[address] = kept
      }
    }
    unresolvedFailureTimes = unresolvedFailureTimes.filter { $0 > cutoff }
    if let until = throttleAlertWindowEnd, until <= now { throttleAlertWindowEnd = nil }

    for (peer, addresses) in forwardedChurn {
      let kept = addresses.filter { $0.value > cutoff }
      if kept.isEmpty {
        forwardedChurn.removeValue(forKey: peer)
      } else {
        forwardedChurn[peer] = kept
      }
    }
    for (peer, until) in churnTripped where until <= now { churnTripped.removeValue(forKey: peer) }

    // Expired automatic blocks were only ever dropped when that exact address was seen
    // again, so an attacker rotating addresses left one dead entry behind per attempt.
    for (address, entry) in blocked where !entry.isActive(at: now) {
      blocked.removeValue(forKey: address)
    }

    // `failureTimes` and `blocked` are capped too, and the ceiling above is why.
    //
    // The comment on `addressMemoryLimit` says every map keyed by client address needs one.
    // It was applied to `offenseHistory` alone: `failureTimes` was pruned only by TTL and
    // `blocked` only by expiry, so an attacker with a supply of IPv6 addresses grew both
    // without limit inside one window. Driving ten thousand distinct addresses through
    // `recordFailure` produced a blocked set ABOVE this limit, which is also what
    // `AccessControlStore.saveBlocked` justifies its full-table rewrite on the assumption
    // of being small.
    //
    // Evicting a block is a real loss, so the order matters: temporary before permanent,
    // oldest before newest, and a permanent block is never evicted at all. An attacker who
    // can push ten thousand addresses through the window can already force whatever they
    // like out of a bounded cache; what they must not be able to do is exhaust memory or
    // drop a manual ban.
    if failureTimes.count > policy.addressMemoryLimit {
      let excess = failureTimes.count - policy.addressMemoryLimit
      let oldestFirst =
        failureTimes
        .filter { blocked[$0.key] == nil }
        .sorted { ($0.value.max() ?? .distantPast) < ($1.value.max() ?? .distantPast) }
      for (address, _) in oldestFirst.prefix(excess) {
        failureTimes.removeValue(forKey: address)
      }
    }

    capBlocked()

    // The escalation history has no natural expiry (that is the point of it) so it is
    // capped instead. Oldest-blocked first, and never an address that is still blocked:
    // forgetting one of those would reset a live offender to the base lockout.
    if offenseHistory.count > policy.addressMemoryLimit {
      let evictable = offenseHistory.keys.filter { blocked[$0] == nil }
      let excess = offenseHistory.count - policy.addressMemoryLimit
      for address in evictable.prefix(excess) {
        offenseHistory.removeValue(forKey: address)
      }
    }
  }

  /// Holds `blocked` at the ceiling, evicting temporary blocks oldest-first.
  ///
  /// A permanent block is never evicted: it is a decision somebody made by hand, and an
  /// attacker who can push ten thousand addresses through the window must not be able to
  /// flush one out by making noise. If every remaining block is permanent the ceiling is
  /// reported rather than silently broken.
  private func capBlocked() {
    guard blocked.count > policy.addressMemoryLimit else { return }
    let evictable = blocked.filter { !$0.value.isPermanent }
      .sorted { $0.value.blockedAt < $1.value.blockedAt }
    for (address, _) in evictable.prefix(blocked.count - policy.addressMemoryLimit) {
      blocked.removeValue(forKey: address)
    }
    if blocked.count > policy.addressMemoryLimit {
      logger.warning(
        "More permanent blocks than the address memory limit; none were evicted",
        metadata: [
          "blocked": .stringConvertible(blocked.count),
          "limit": .stringConvertible(policy.addressMemoryLimit),
        ])
    }
  }

  private func appendHistory(address: String?, path: String, reason: String, at now: Date) {
    recentFailures.append(
      AuthFailureRecord(id: UUID(), address: address, at: now, path: path, reason: reason)
    )
    if recentFailures.count > policy.failureHistoryLimit {
      recentFailures.removeFirst(recentFailures.count - policy.failureHistoryLimit)
    }
    // Debounced, never a write per failure: the arrival rate here belongs to the attacker.
    // See `AccessControlWriteLane.failureDebounce`.
    persistFailuresSoon()
  }
}
