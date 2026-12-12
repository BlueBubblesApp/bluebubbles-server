//  ServerComposition+ReadPath
//  Opening `chat.db`, or reporting that it could not be opened.
//
//  Optional as a whole, because without Full Disk Access there is no database and the
//  server must still start, or the user cannot reach the page that would fix it. The
//  search index is the one member that is not optional: switching the feature off has to
//  be able to delete it whether or not `chat.db` opened.

import BBCore
import BBIMessage
import BBPersistence
import BBSerialization
import BBSettings
import Foundation
import Logging

extension ServerComposition {

  // MARK: - chat.db

  /// Everything the read path needs, or nothing at all.
  ///
  /// Optional as a set rather than one field at a time: without Full Disk Access there is
  /// no database, and with no database there is no profile, no `ChatDatabase` and no
  /// serializer either. Four independent optionals could express states that cannot happen.
  struct ReadPath: Sendable {
    var database: ReadOnlyDatabase?
    var profile: SchemaProfile?
    var chatDatabase: ChatDatabase?
    var serializer: MessageSerializer?
    /// The search index, shared between the message reads that READ it and the service that
    /// writes it. One instance, because they have to mean the same file: the service opens
    /// and fills it, the reads consult whatever is open.
    ///
    /// NOT optional and not conditional on `chat.db`. The index has to be reachable even
    /// when the read path failed, because switching the feature off has to be able to delete
    /// it, and "this Mac has no Full Disk Access" is not a reason to leave a word list on
    /// disk.
    ///
    /// No default, so every construction names the instance: a default built a second store
    /// whenever a caller forgot, which is a search reading one file while the indexer
    /// fills another.
    var searchIndex: SearchIndexStore
  }

  /// Opens `chat.db`, or reports that it could not.
  ///
  /// Optional, and that is the point. Without Full Disk Access there is no database to
  /// open, and the server must still start, or the user cannot reach the permissions
  /// page that would fix it.
  static func openReadPath(
    settings: SettingsStore, logger: Logger, searchIndex: SearchIndexStore
  ) async -> ReadPath {
    do {
      // Read before the open, because it decides which KIND of connection to make. One is
      // the default and the shape this has always had; see `Settings.chatDatabaseReaders`
      // and the benchmark it points at.
      // The one database a change detector ticks against, so the one that opens the watch
      // connection.
      let database = try ReadOnlyDatabase(
        path: ChatDatabaseLocation.defaultPath,
        maximumReaders: await settings.get(Settings.chatDatabaseReaders),
        watchesForChanges: true)
      let profile = try await SchemaProfile.detect(
        in: database, osMajorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion
      )
      logger.info(
        "Opened chat.db",
        metadata: [
          "dateUnit": .string(String(describing: profile.dateUnit)),
          // What it OPENED with, not what was asked for: a pool that could not open falls
          // back to one connection, and a setting that silently did nothing is worse than
          // one that did nothing loudly.
          "readers": .stringConvertible(database.readerCount),
        ])
      return ReadPath(
        database: database,
        profile: profile,
        // The index is handed to the database HERE, and this line is the whole of the
        // read half of message search. Without it the indexer fills a file nothing ever
        // consults, which is exactly what happened: the parameter defaulted to nil, every
        // unit test injected its own store, and the first run against a real database
        // returned identical totals with the feature on and off.
        chatDatabase: ChatDatabase(
          database: database, profile: profile, searchIndex: searchIndex),
        serializer: MessageSerializer(),
        searchIndex: searchIndex
      )
    } catch {
      // Reported, not fatal.
      logger.warning(
        "chat.db is not readable; the read path is unavailable",
        metadata: [
          "error": .string(String(describing: error))
        ])
      return ReadPath(searchIndex: searchIndex)
    }
  }
}

/// The read path a running server holds: what composition opened, and the one later chance
/// to open it.
///
/// A lock rather than actor isolation, because the capability that reads it is synchronous
/// and is read per request. Empty until Full Disk Access arrives, and written at most once
/// after that; see `openIfNeeded()`. Fixed at composition, "no access" would last for the life
/// of the process: a grant that macOS applied at once would leave a server whose gate said yes
/// and whose every service threw "chat.db is not readable".
///
/// A value, and copies share the one lock (`Locked`), so the container and the interface
/// factory read the same answer.
struct LateReadPath: Sendable {

  private let current: Locked<ServerComposition.ReadPath>
  /// How to open it, for the moment it can be opened. Injected so a test can open a fixture
  /// rather than the real `chat.db`.
  private let open: @Sendable () async -> ServerComposition.ReadPath

  init(
    _ initial: ServerComposition.ReadPath,
    open: @escaping @Sendable () async -> ServerComposition.ReadPath
  ) {
    self.current = Locked(initial)
    self.open = open
  }

  var database: ReadOnlyDatabase? { current.withLock(\.database) }
  var profile: SchemaProfile? { current.withLock(\.profile) }
  var chatDatabase: ChatDatabase? { current.withLock(\.chatDatabase) }
  var serializer: MessageSerializer? { current.withLock(\.serializer) }

  /// Opens `chat.db` if this server came up without it and it can be opened now. True only
  /// for the call that installed it.
  ///
  /// Two gates can reach this at once. Each opens its own handle and the second to finish is
  /// dropped, which costs a connection for a moment and needs no machinery. One that fails
  /// is reported by `open` and tried again at the next gate.
  func openIfNeeded() async -> Bool {
    guard chatDatabase == nil else { return false }
    let opened = await open()
    guard opened.chatDatabase != nil else { return false }
    return current.withLock { held in
      guard held.chatDatabase == nil else { return false }
      held = opened
      return true
    }
  }
}
