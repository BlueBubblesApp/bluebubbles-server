//  FaceTimeLinkLedger
//  The links THIS SERVER minted, so cleanup can never touch the user's own.
//
//  WHY A LEDGER AND NOT A FLAG ON THE LINK. Invalidation needs to distinguish a link the
//  server created from one the user made in FaceTime.app, and TelephonyUtilities cannot:
//  `TUConversationLink.locallyCreated` is 1 for BOTH: it means "created on this Mac", not
//  "created by us". There is no other marker. So the only safe basis for deleting anything is
//  a record we keep ourselves, and cleanup acts on this list and nothing else.
//
//  Deleting a person's own FaceTime link is unrecoverable and invisible until they try to use
//  it, which is why the safety here is structural: a URL that was never recorded is never a
//  candidate, whatever else is going on.
//
//  Stored as JSON in the support directory rather than in the app database: it is a handful of
//  short-lived rows, it must survive a restart, and it must be readable by a human trying to
//  work out what the server deleted.

import BBCore
import Foundation
import Logging

package actor FaceTimeLinkLedger {

  package struct Entry: Codable, Sendable, Equatable {
    package let url: String
    package let groupUUID: String?
    package let createdAt: Date

    package init(url: String, groupUUID: String?, createdAt: Date = Date()) {
      self.url = url
      self.groupUUID = groupUUID
      self.createdAt = createdAt
    }
  }

  private let path: String
  private let logger = Logger(label: "bluebubbles.facetime.ledger")
  private var entries: [Entry]?

  /// How long an un-invalidated link stays in the ledger before cleanup retires it.
  ///
  /// Links the user deleted in FaceTime or that Apple expired never appear in FaceTime's
  /// active link snapshot again; without a ceiling they stay in the ledger forever and make
  /// every sweep report an un-invalidatable link. Seven days is far past any single call or
  /// restart cycle while still bounding the ledger's growth.
  package static let maximumRetention: TimeInterval = 7 * 24 * 60 * 60

  package static var defaultPath: String {
    ApplicationSupport.faceTimeLinks.path
  }

  package init(path: String = FaceTimeLinkLedger.defaultPath) {
    self.path = path
  }

  /// Records a link the server just minted.
  ///
  /// Best effort by design: failing to record a link must never fail the request that
  /// created it. The cost of a missed record is a stray link, which is recoverable; the cost
  /// of failing the request is a user who cannot start a call.
  package func record(url: String, groupUUID: String?, createdAt: Date = Date()) async {
    guard !url.isEmpty else { return }
    var current = await load()
    guard !current.contains(where: { $0.url == url }) else { return }
    current.append(Entry(url: url, groupUUID: groupUUID, createdAt: createdAt))
    await save(current)
  }

  package func all() async -> [Entry] {
    await load()
  }

  /// Entries older than `age`. The TTL sweep's candidates.
  package func expired(olderThan age: TimeInterval, now: Date = Date()) async -> [Entry] {
    await load().filter { now.timeIntervalSince($0.createdAt) > age }
  }

  /// Retires entries older than `maxAge` and returns their URLs.
  @discardableResult
  package func prune(
    olderThan maxAge: TimeInterval = FaceTimeLinkLedger.maximumRetention,
    now: Date = Date()
  ) async -> [String] {
    let current = await load()
    let stale = current.filter { now.timeIntervalSince($0.createdAt) > maxAge }
    guard !stale.isEmpty else { return [] }
    let removing = Set(stale.map(\.url))
    await save(current.filter { !removing.contains($0.url) })
    return stale.map(\.url)
  }

  /// Forgets these URLs; called once they have actually been invalidated, so a link that
  /// could NOT be invalidated stays on the list and is retried next time.
  package func forget(urls: [String]) async {
    guard !urls.isEmpty else { return }
    let removing = Set(urls)
    await save(await load().filter { !removing.contains($0.url) })
  }

  // MARK: - Storage

  private var file: JSONFile { JSONFile(URL(fileURLWithPath: path)) }

  private func load() async -> [Entry] {
    if let entries { return entries }
    // A corrupt ledger must not wedge the server, and it must not be treated as "no links
    // exist" silently; that would look like a clean slate while strays pile up. An
    // undecodable one is set aside before the next save can write over it, so the links it
    // named can still be found by a person and invalidated by hand.
    switch file.read([Entry].self) {
    case .value(let decoded):
      entries = decoded
      return decoded
    case .missing:
      break
    case .unreadable(let error):
      logger.warning(
        "The FaceTime link ledger could not be read",
        metadata: [
          "path": .string(Redaction.identifiers(in: path)),
          "error": .string(Redaction.error(error)),
        ])
    case .undecodable(_, let error, let keptAt):
      logger.warning(
        "The FaceTime link ledger could not be decoded; set it aside and started a new one",
        metadata: [
          "path": .string(Redaction.identifiers(in: path)),
          "error": .string(Redaction.error(error)),
          "setAside": .stringConvertible(keptAt != nil),
        ])
    }
    entries = []
    return []
  }

  private func save(_ list: [Entry]) async {
    entries = list
    do {
      try file.write(list, using: JSONFile.readableEncoder)
    } catch {
      logger.warning(
        "The FaceTime link ledger could not be written",
        metadata: [
          "path": .string(Redaction.identifiers(in: path)),
          "error": .string(Redaction.error(error)),
        ])
    }
  }
}
