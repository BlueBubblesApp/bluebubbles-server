//  ChangeDetectionService
//  Watches chat.db and turns writes into events.
//
//  Two signals: a kqueue watcher on chat.db and its WAL is the primary, low-latency one; a
//  `PRAGMA data_version` check every 30 seconds is the backup, and queries only when SQLite
//  says something was committed that the watcher did not report. See `ChangeDetector`.
//
//  Two kinds of event come out of it: the message events, and `chat-read-status-changed`
//  when a chat's last-read time moves forward. That is every `read: true`, the mark-read
//  route's included; the helper observes no read state, so nothing emits it twice. The one
//  `read: false` is `ChatInterface.markUnread`'s, because going unread does not move it.

import BBBuiltIns
import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBInterfaces
import BBPersistence
import BBSerialization
import BBServiceKit
import BBSettings
import Logging

/// Watches chat.db and turns writes into events.
actor ChangeDetectionService: Service, ConfigurableService {
  static let manifest = BuiltInManifests.changeDetection
  static let restartPolicy = RestartPolicy.backoff(
    base: .seconds(5), max: .seconds(60), attempts: 5
  )

  /// What this service touches, rather than the container that holds it.
  typealias Host = any ScopedSettingsProviding & LoggerProviding & EventPublishing
    & MessageSourceProviding & MessageReindexerProviding

  /// Which of these changes altered what a message SAYS.
  ///
  /// Static and named rather than a closure in the pump, for the same reason
  /// `ChangeAnnouncements` is a type of its own: it is a rule with cases, and a rule buried in
  /// a `for` loop is one nobody can assert without standing up a detector and a database.
  ///
  /// `.edited` and `.retracted` are the whole list. Every other field the watcher reports —
  /// delivered, read, played, notified, error — is a receipt or a status, and none of them
  /// changes a word. A message that was DELETED is absent here on purpose: its row is gone,
  /// so the index's row id resolves to nothing and the join drops it without being told.
  static func rowIDsNeedingReindex(_ changes: [MessageChange]) -> [Int64] {
    changes
      .filter {
        $0.changedFields.contains(.edited) || $0.changedFields.contains(.retracted)
      }
      .map(\.message.rowID)
  }

  private let scoped: ScopedSettings
  private let events: EventBus
  private let logger: Logger
  /// Where chat.db and the serializer are read from, per start.
  ///
  /// The SOURCE rather than the values: a start that threw because `chat.db` would not open is
  /// retried on this same instance, and values captured when it was made would still be nil
  /// when the database opens.
  private let messageSource: any MessageSourceProviding
  /// Held so it can be stopped. The detector is captured by the body alone, so it goes when
  /// the body ends, and takes its poll with it.
  private let pump = OwnedTask()

  init(host: Host) {
    self.scoped = host.scopedSettings(for: Self.manifest)
    self.events = host.events
    self.logger = host.logger
    self.messageSource = host
    self.reindexerSource = host
  }

  /// Where the search index's hook is read from, per batch.
  ///
  /// The SOURCE rather than the hook: the indexer publishes and withdraws as the feature is
  /// switched on and off, so a reference captured once would go on writing to a store that
  /// had been closed, or to one the user had just deleted.
  private let reindexerSource: any MessageReindexerProviding

  func start() async throws {
    guard let database = messageSource.chatDatabase else {
      throw ServiceStartupError.unavailable("chat.db is not readable")
    }

    var configuration = ChangeDetectorConfiguration()
    // Clamped here as well as validated on write: an install that stored a sub-30s value
    // under the old meaning of the key must not come up polling.
    configuration.backupInterval = .milliseconds(
      max(30_000, try await scoped.get(Settings.dbPollInterval))
    )

    let detector = ChangeDetector(feed: database.changeFeed, configuration: configuration)
    let events = self.events
    let serializer = messageSource.serializer
    let logger = self.logger
    // Captured like the rest, so the pump holds no reference to this service. It is the
    // SOURCE, not the hook, so each batch still reads whatever is published at that moment.
    let reindexerSource = self.reindexerSource

    // Once, here, rather than once per change: without a serializer every change below
    // is dropped, and a line per drop would say the same thing a thousand times.
    if serializer == nil {
      logger.warning("No message serializer; detected changes will not be announced")
    }

    // Started before `start()` returns, so a change written while the rest of the
    // services are still coming up is not missed.
    // Everything the loop reads is captured above as a local, so the pump holds no reference
    // to this service.
    pump.run {
      // Outlives the batches, unlike the hydrator: what it caches is a finished
      // transfer's file, which cannot go stale.
      let files = AttachmentMetadataReader()
      for await batch in await detector.changes(watching: ChatDatabaseLocation.defaultPath) {
        let changes = batch.messages
        // One hydrator per batch: long enough to collapse a burst in a single chat into
        // one participants query, short enough that a roster change cannot go stale. See
        // `EventHydrator`.
        var hydrator = EventHydrator(chatDatabase: database, files: files, logger: logger)

        // The search index, before the events. What a message SAYS has changed, and the
        // index built by walking ROWIDs upward never looks back — so this is the only thing
        // that tells it. Done per batch rather than per change so a conversation where
        // several messages were edited at once is one write.
        //
        // `.edited` and `.retracted` only: everything else the watcher reports is a receipt
        // or a status, and none of them changes a word. A DELETED message needs nothing —
        // its row is gone, so the index's row id resolves to nothing and the join drops it.
        let rewritten = Self.rowIDsNeedingReindex(changes)
        if !rewritten.isEmpty, let reindexer = await reindexerSource.messageReindexer() {
          await reindexer.reindex(rowIDs: rewritten)
        }

        for change in changes {
          for announcement in await ChangeAnnouncements.announcements(
            for: change, serializer: serializer, hydrator: &hydrator
          ) {
            let event = announcement.event
            // The one line per message a reader at debug follows. The message GUID is
            // opaque; the chat GUID carries an address on a one-to-one chat, so it goes
            // through `Redaction`, as it does on the chat-read line. The text and subject
            // are content and are never here.
            logger.debug(
              "Announcing message change",
              metadata: [
                "event": .string(event.name.rawValue),
                "guid": .string(change.message.guid),
                "new": .stringConvertible(change.isNew),
                "fields": .string(
                  change.changedFields.map(\.rawValue).sorted().joined(separator: ",")),
                "fromMe": .stringConvertible(change.message.isFromMe),
                "attachments": .stringConvertible(change.message.cacheHasAttachments),
                "chat": .string(Redaction.chatGUID(announcement.chatGUID)),
              ])
            // Rate-limited per chat where the policy asks for it, so a busy conversation
            // cannot starve a quiet one. Keyed by the chat the payload names, which every
            // message announced here has: one with none is held or dropped before this.
            await events.emit(event, rateLimitKey: announcement.chatGUID)
          }
        }

        // After the messages, so a client is told about a message before it is told the
        // chat holding it was read.
        await Self.announce(chatReads: batch.chatReads, to: events, logger: logger)
      }
    } ifItEndsOnItsOwn: { [logger] in
      // A WARNING, so it is in a default log bundle: the symptom is "messages stopped
      // arriving", and without this line there is nothing to find. `isAlive` turns false at
      // the same moment, so the registry revives the service.
      logger.warning(
        "Change detection stopped on its own; no further messages will be detected")
    }

    logger.info(
      "Watching chat.db for changes",
      metadata: [
        "debounceMs": .stringConvertible(Int(configuration.pollInterval.seconds * 1000)),
        "backupS": .stringConvertible(configuration.backupInterval.seconds),
      ])
  }

  /// Rebuilt rather than reconfigured: the backup interval is baked into the detector when
  /// it is constructed and cannot be changed on a running one.
  func apply(_ change: SettingsChange) async throws -> ReloadAction { .restart }

  func stop() async {
    await pump.stop()
  }

  /// Emits `chat-read-status-changed` for each chat whose last-read time moved forward.
  ///
  /// Static, and the whole of the step, so a test can hand it a detector's batch and see what
  /// reaches the bus without standing up a watcher on the real `chat.db`.
  static func announce(chatReads: [ChatReadMark], to events: EventBus, logger: Logger) async {
    for mark in chatReads {
      logger.debug(
        "Announcing chat read",
        metadata: [
          "event": .string(EventName.chatReadStatusChanged.rawValue),
          "chat": .string(Redaction.chatGUID(mark.guid)),
        ])
      // Keyed by the chat like typing is. The event has no rate limit today, so the key
      // only matters if it is given one.
      await events.emit(ChangeAnnouncements.event(forChatRead: mark), rateLimitKey: mark.guid)
    }
  }

  /// `.failed` once the pump has ended: the process is up and no message will be noticed,
  /// which `.running` hid until the liveness poll's next tick.
  var health: ServiceHealth {
    get async {
      guard messageSource.chatDatabase != nil else { return .degraded(reason: "no chat.db access") }
      return pump.isRunning ? .running : .failed(reason: "not watching for new messages")
    }
  }

  /// The pump is the service. Without it nothing reads `chat.db` and no event is emitted,
  /// which is the silent failure this reports.
  var isAlive: Bool { get async { pump.isRunning } }
}
