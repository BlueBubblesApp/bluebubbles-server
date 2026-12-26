//  ScheduleEventTests
//  A change to the scheduled-message queue is announced, with the reference's payloads.
//
//  Clients can only follow a queue another client or the app changed by these events, and
//  the shapes are the contract: `-created` and `-updated` carry the record, `-deleted` an
//  ARRAY of records even for one, and a single delete sends a `-updated` with a null payload
//  first. The parity diff never sees an event, so the shapes are pinned here.

import BBAppStore
import BBCore
import BBEvents
import BBInterfaces
import BBPersistence
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("Scheduled message events")
struct ScheduleEventTests {

  private struct Subject {
    let interface: ScheduleInterface
    let store: ScheduledMessageRepository
    let bus: EventBus
    let sink: RecordingSink

    func announced() async -> [ServerEvent] {
      await bus.settle()
      return await sink.events
    }
  }

  private func subject() async throws -> Subject {
    let database = try AppDatabase.inMemory(contributors: [InterfacesSchema.self])
    let bus = EventBus()
    let sink = RecordingSink(id: .socket, projection: .full)
    await bus.register(sink)
    return Subject(
      interface: ScheduleInterface(database: database, events: bus),
      store: ScheduledMessageRepository(database: database), bus: bus, sink: sink)
  }

  private func newMessage() -> ScheduleInterface.NewMessage {
    ScheduleInterface.NewMessage(
      payload: ScheduleInterface.Payload(
        chatGUID: "iMessage;-;someone@example.com", message: "BB test schedule",
        method: .appleScript),
      scheduledFor: Date().addingTimeInterval(3600))
  }

  @Test("Creating a message announces the stored record")
  func createAnnouncesTheRecord() async throws {
    let subject = try await subject()
    let created = try await subject.interface.create(newMessage())

    let events = await subject.announced()
    #expect(events.map(\.name) == [.scheduledMessageCreated])
    #expect(events.first?.fullPayload == created.json)
    #expect(created.id != nil, "the record announced is the one with its id")
  }

  @Test("Changing a message announces the record as changed")
  func updateAnnouncesTheRecord() async throws {
    let subject = try await subject()
    let created = try await subject.interface.create(newMessage())
    let id = try #require(created.id)
    let later = Date().addingTimeInterval(7200)
    let updated = try await subject.interface.update(
      id: id, ScheduleInterface.Change(scheduledFor: later))

    let events = await subject.announced()
    #expect(events.map(\.name) == [.scheduledMessageCreated, .scheduledMessageUpdated])
    #expect(events.last?.fullPayload == updated.json)
  }

  @Test("Deleting a message sends a null update, then the record in an array of one")
  func deleteAnnouncesAnArray() async throws {
    let subject = try await subject()
    let created = try await subject.interface.create(newMessage())
    try await subject.interface.delete(id: try #require(created.id))

    let events = await subject.announced().dropFirst()
    #expect(events.map(\.name) == [.scheduledMessageUpdated, .scheduledMessageDeleted])
    #expect(events.first?.fullPayload == .null)
    #expect(events.last?.fullPayload == .array([created.json]))
  }

  @Test("A delete that finds nothing announces nothing")
  func missingDeleteIsSilent() async throws {
    let subject = try await subject()
    await #expect(throws: InterfaceError.self) { try await subject.interface.delete(id: 404) }
    #expect(await subject.announced().isEmpty)
  }

  @Test("Clearing history announces the removed records as one deletion")
  func clearFinishedAnnouncesWhatWent() async throws {
    let subject = try await subject()
    let pending = try await subject.interface.create(newMessage())
    let inserted = try await subject.store.insert(
      ScheduledMessage(
        id: nil, type: "send-message", payload: Data(#"{"message":"BB test"}"#.utf8),
        scheduledFor: Date(timeIntervalSince1970: 1_700_000_000), schedule: nil,
        status: ScheduledMessageStatus.sent.rawValue, error: nil,
        sentAt: Date(timeIntervalSince1970: 1_700_000_000),
        createdAt: Date(timeIntervalSince1970: 1_699_000_000)))
    let sentID = try #require(inserted.id)
    // Read back, so the record compared is the stored one the delete reads.
    let stored = try await subject.store.find(id: sentID)
    let sent = try #require(stored)
    let pendingID = try #require(pending.id)

    #expect(try await subject.interface.clearFinished() == 1)
    let events = await subject.announced()
    #expect(events.map(\.name) == [.scheduledMessageCreated, .scheduledMessageDeleted])
    #expect(events.last?.fullPayload == .array([sent.json]))
    let kept = try await subject.store.find(id: pendingID)
    #expect(kept != nil, "the pending message stays")
  }

  @Test("Clearing an empty history announces nothing")
  func emptyClearIsSilent() async throws {
    let subject = try await subject()
    #expect(try await subject.interface.clearFinished() == 0)
    #expect(await subject.announced().isEmpty)
  }
}
