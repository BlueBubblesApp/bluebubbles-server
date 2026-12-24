//  SystemInfoProvider
//  Caches the machine facts `server/info` reports.
//
//  Every client calls `GET /api/v1/server/info` on connect and many poll it, so what this
//  route costs is paid constantly. Two of its fields are expensive in ways that are easy to
//  miss: `macos_time_sync` runs `sntp` against Apple's time server (a NETWORK round trip)
//  and `detected_imessage` queries chat.db. The current server does both per request, so a
//  slow or unreachable time server delays every connecting client.
//
//  None of these change on a human timescale. A hostname, an Apple ID and a clock offset are
//  stable for hours; the addresses change when the network does, which is the shortest-lived
//  of them and still not per-request. So they are cached with a TTL, and the cache is the
//  only reason a per-request `sntp` is acceptable at all.
//
//  See `docs/agents/imessage.md`.

import BBHostInfo
import BBIMessage
import Foundation
import Logging

/// What `server/info` reports about this machine.
package struct SystemInfoSnapshot: Sendable, Equatable {
  package let computerIdentifier: String
  package let icloudAccount: String?
  package let iMessageAccount: String?
  package let timeSync: Double?
  package let localIPv4: [String]
  package let localIPv6: [String]

  package init(
    computerIdentifier: String,
    icloudAccount: String? = nil,
    iMessageAccount: String? = nil,
    timeSync: Double? = nil,
    localIPv4: [String] = [],
    localIPv6: [String] = []
  ) {
    self.computerIdentifier = computerIdentifier
    self.icloudAccount = icloudAccount
    self.iMessageAccount = iMessageAccount
    self.timeSync = timeSync
    self.localIPv4 = localIPv4
    self.localIPv6 = localIPv6
  }
}

package actor SystemInfoProvider {

  /// Long enough that a burst of connecting clients costs one `sntp` run between them,
  /// short enough that plugging in an Ethernet cable is reflected before anyone notices.
  static let timeToLive: Duration = .seconds(300)

  /// Asked at each refresh rather than held: the read path can open after this was built,
  /// when Full Disk Access arrives while the server is running.
  private let chatReads: @Sendable () -> ChatReads?
  /// The Mac this server reports on; see `SystemInfo.Facts`.
  private let machine: @Sendable () async -> SystemInfo.Facts
  private let logger: Logger
  private var cached: SystemInfoSnapshot?
  private var cachedAt: ContinuousClock.Instant?
  /// The in-flight refresh, so a burst of simultaneous requests on a cold cache produces
  /// one `sntp` process rather than one per request. Same coalescing `GoogleTokenProvider`
  /// does, and for the same reason.
  private var refresh: Task<SystemInfoSnapshot, Never>?

  package init(
    chatReads: @escaping @Sendable () -> ChatReads?,
    machine: @escaping @Sendable () async -> SystemInfo.Facts,
    logger: Logger = Logger(label: "bluebubbles.systeminfo")
  ) {
    self.chatReads = chatReads
    self.machine = machine
    self.logger = logger
  }

  package func snapshot(now: ContinuousClock.Instant = .now) async -> SystemInfoSnapshot {
    if let cached, let cachedAt, now - cachedAt < Self.timeToLive { return cached }
    if let refresh { return await refresh.value }

    let reads = chatReads()
    let task = Task { [machine, logger] in
      await Self.gather(chatReads: reads, machine: machine, logger: logger)
    }
    refresh = task
    defer { refresh = nil }

    let snapshot = await task.value
    cached = snapshot
    cachedAt = now
    return snapshot
  }

  /// Drops the cache. Called when the network changes, so a new address is reported
  /// immediately rather than up to the TTL later.
  package func invalidate() {
    cached = nil
    cachedAt = nil
  }

  private static func gather(
    chatReads: ChatReads?,
    machine: @Sendable () async -> SystemInfo.Facts,
    logger: Logger
  ) async -> SystemInfoSnapshot {
    // No `Task.detached` here: `SystemInfo.timeSync` is async and waits on the
    // child's termination handler rather than blocking, so there is no cooperative-pool
    // thread left to protect; see `Subprocess`.
    async let facts = machine()

    var iMessageAccount: String?
    do {
      iMessageAccount = try await chatReads?.iMessageAccount()
    } catch {
      // A read failure here is not worth failing the route over; the field is
      // informational and every other field is still correct.
      logger.debug(
        "Could not read the iMessage account",
        metadata: [
          "error": .string(String(describing: error))
        ])
    }

    let mac = await facts
    return SystemInfoSnapshot(
      computerIdentifier: mac.computerIdentifier,
      icloudAccount: mac.icloudAccount,
      iMessageAccount: iMessageAccount,
      timeSync: mac.timeSync,
      localIPv4: mac.localIPv4,
      localIPv6: mac.localIPv6
    )
  }
}
