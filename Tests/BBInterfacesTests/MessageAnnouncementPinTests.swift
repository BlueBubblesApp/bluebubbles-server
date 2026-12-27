//  MessageAnnouncementPinTests
//  The payloads every message event carries, held to bytes recorded from the fixture.
//
//  The socket, push and webhook payloads of a message event are a frozen client contract,
//  and two callers build them: the chat.db watcher (`ChangeAnnouncements`) and the send
//  path's message match (`SentMessages.announceMatch`). A projection changed under one of
//  them reaches a client as a renamed, missing or extra field with nothing else failing, so
//  each event kind is driven through the real entry point over the synthetic fixture and its
//  name, priority and both payloads are compared with
//  `Fixtures/MessageAnnouncements/message-announcements.txt`.
//
//  A payload is rendered with its keys sorted and every scalar written by
//  `JSONValue.serialize()`, the wire writer itself, so the comparison is of the bytes a client
//  receives with only the object key order (which the wire does not fix) normalized.
//
//  `BB_RECORD_ANNOUNCEMENTS=1` rewrites the file. Do that only for a change that is meant to
//  move a payload, and say in the change which client reads the difference.
//
//  `typing-indicator` is not here: the helper's event becomes it (`HelperEventTranslator`),
//  and no message is serialized for it.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBEvents
import BBIMessage
import BBIMessageModel
import BBSerialization
import BBTestCore
import BBTestSupport
import Foundation
import Logging
import Testing

@testable import BBInterfaces

@Suite("Message announcements are pinned", .removingChatDBCopies)
struct MessageAnnouncementPinTests {

  static let fixturePath =
    "Tests/BBInterfacesTests/Fixtures/MessageAnnouncements/message-announcements.txt"

  @Test("Every message event kind carries the recorded name, priority and payloads")
  func pinned() async throws {
    let rendered = try await Self.captures().map(Self.render).joined(separator: "\n")
    if ProcessInfo.processInfo.environment["BB_RECORD_ANNOUNCEMENTS"] == "1" {
      try Data(rendered.utf8).write(to: Repository.url(Self.fixturePath))
      return
    }
    let recorded = Self.blocks(try Repository.read(Self.fixturePath))
    let current = Self.blocks(rendered)
    #expect(current.keys.sorted() == recorded.keys.sorted(), "the set of pinned cases moved")
    for (name, block) in current.sorted(by: { $0.key < $1.key }) {
      #expect(block == recorded[name], "\(name) no longer matches its recorded payloads")
    }
  }

  // MARK: - The cases

  private struct Capture {
    let label: String
    let event: ServerEvent
  }

  private static func captures() async throws -> [Capture] {
    var out: [Capture] = []

    // The watcher: a new row from someone else, one from the account, an update, an error.
    out.append(
      try await watched(
        "new-message.incoming", guid: MessageEventFixture.incomingGUID, isNew: true))
    out.append(
      try await watched(
        "new-message.from-me", guid: MessageEventFixture.outgoingGUID, isNew: true))
    out.append(
      try await watched(
        "updated-message", guid: MessageEventFixture.incomingGUID, isNew: false,
        changedFields: [.read]))
    out.append(
      try await watched(
        "message-send-error", guid: MessageEventFixture.outgoingGUID, isNew: false,
        changedFields: [.error], failing: true))
    out.append(try await balloon())

    // The six group changes, each its group event then its new-message.
    let groups: [(String, Int, Int, String?)] = [
      ("participant-added", 1, 0, nil), ("participant-removed", 1, 1, nil),
      ("group-name-change", 2, 0, "BB test group"), ("participant-left", 3, 0, nil),
      ("group-icon-changed", 3, 1, nil), ("group-icon-removed", 3, 2, nil),
    ]
    for (label, itemType, action, title) in groups {
      let fixture = try await MessageEventFixture(
        groupChange: .init(itemType: itemType, groupActionType: action, title: title))
      let events = try await announcements(
        fixture, guid: MessageEventFixture.groupIncomingGUID, isNew: true)
      out += events.enumerated().map { offset, event in
        Capture(label: "group.\(label).\(offset)", event: event)
      }
    }

    // The send path's message match, with and without a failure on the row.
    out.append(try await match("match.new-message", failing: false))
    out.append(try await match("match.message-send-error", failing: true))

    out.append(
      Capture(
        label: "chat-read-status-changed",
        event: ChangeAnnouncements.event(
          forChatRead: ChatReadMark(
            rowID: 1, guid: "any;-;someone@example.com",
            lastRead: AppleTimestamp(rawValue: 700_000_000_000_000_000, unit: .nanoseconds)))))
    return out
  }

  private static func announcements(
    _ fixture: MessageEventFixture, guid: String, isNew: Bool,
    changedFields: Set<MessageField> = []
  ) async throws -> [ServerEvent] {
    let row = try #require(try await fixture.repository.messageReads.message(guid: guid))
    var hydrator = EventHydrator(chatDatabase: fixture.repository)
    return await ChangeAnnouncements.announcements(
      for: MessageChange(message: row, isNew: isNew, changedFields: changedFields),
      serializer: fixture.serializer, hydrator: &hydrator
    ).map(\.event)
  }

  private static func watched(
    _ label: String, guid: String, isNew: Bool, changedFields: Set<MessageField> = [],
    failing: Bool = false
  ) async throws -> Capture {
    let fixture = try await MessageEventFixture(failing: failing ? guid : nil)
    let events = try await announcements(
      fixture, guid: guid, isNew: isNew, changedFields: changedFields)
    #expect(events.count == 1, "\(label) announced \(events.count) events")
    return Capture(label: label, event: try #require(events.first))
  }

  /// The archived balloon the app-balloon case reads, kept as bytes: `NSKeyedArchiver`
  /// orders a dictionary's members differently from one run to the next, so an archive made
  /// per run would move `payloadData` with nothing in the server changing. Written once, by
  /// the first recording, when it is absent.
  static let balloonPayloadPath =
    "Tests/BBInterfacesTests/Fixtures/MessageAnnouncements/app-balloon-payload.bin"

  /// An app balloon's new-message, whose socket payload alone gains `appPayload`.
  private static func balloon() async throws -> Capture {
    let guid = MessageEventFixture.incomingGUID
    let stored = Repository.url(balloonPayloadPath)
    if !FileManager.default.fileExists(atPath: stored.path) {
      let url = GamePigeonCodec.encode(
        GamePigeonCodec.Payload(version: 45, fields: [(name: "game", value: "pool")]))
      try AppMessagePayload.encode(
        AppMessagePayload.Contents(
          url: url,
          sessionID: try #require(UUID(uuidString: "2B62987D-4F1C-4A2E-9C3D-6E5B1A7F0C22")),
          appName: "GamePigeon", appID: GamePigeonCodec.appStoreID, summary: "8 Ball",
          caption: "Your move."
        )
      ).write(to: stored)
    }
    let payload = try Data(contentsOf: stored)
    let fixture = try await MessageEventFixture(
      balloon: (
        guid: guid,
        bundleID: "com.apple.messages.MSMessageExtensionBalloonPlugin:EWFNLB79LQ:"
          + GamePigeonCodec.extensionSuffix,
        payload: payload
      ))
    let events = try await announcements(fixture, guid: guid, isNew: true)
    return Capture(label: "new-message.app-balloon", event: try #require(events.first))
  }

  /// What a send carrying `tempGuid` publishes once its row is hydrated.
  private static func match(_ label: String, failing: Bool) async throws -> Capture {
    let guid = MessageEventFixture.outgoingGUID
    let fixture = try await MessageEventFixture(failing: failing ? guid : nil)
    let bus = EventBus()
    let socket = RecordingSink(id: .socket, projection: .full)
    await bus.register(socket)
    let reader = MessageReader(chatDatabase: fixture.repository, serializer: fixture.serializer)
    let sent = SentMessages(reader: reader, events: bus, logger: Logger(label: "test.pin"))
    let hydrated = try #require(try await sent.awaitSentMessage(guid: guid))
    await sent.announceMatch(
      MessageSender.SendOutcome(backend: .privateAPI, messageGUID: guid, message: hydrated),
      tempGUID: "TEMP-PIN")
    await bus.settle()
    let events = await socket.events
    #expect(events.count == 1, "\(label) published \(events.count) events")
    return Capture(label: label, event: try #require(events.first))
  }

  // MARK: - Rendering

  private static func render(_ capture: Capture) throws -> String {
    """
    ## \(capture.label)
    event: \(capture.event.name.rawValue)
    priority: \(capture.event.priority.rawValue)
    full: \(try canonical(capture.event.fullPayload))
    notification: \(try canonical(capture.event.notificationPayload))

    """
  }

  /// The wire bytes with object keys sorted: every scalar is written by `serialize()`.
  static func canonical(_ value: JSONValue) throws -> String {
    switch value {
    case .array(let values):
      return "[" + (try values.map(canonical).joined(separator: ",")) + "]"
    case .object(let fields):
      let members = try fields.keys.sorted().map { key in
        try canonical(.string(key)) + ":" + canonical(fields[key] ?? .null)
      }
      return "{" + members.joined(separator: ",") + "}"
    default:
      return String(decoding: try value.serialize(), as: UTF8.self)
    }
  }

  /// The recorded text split into its cases, keyed by label.
  private static func blocks(_ text: String) -> [String: String] {
    var out: [String: String] = [:]
    for block in text.components(separatedBy: "## ").dropFirst() {
      let label = String(block.prefix { $0 != "\n" })
      out[label] = block.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return out
  }
}
