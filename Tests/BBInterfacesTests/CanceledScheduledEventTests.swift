//  CanceledScheduledEventTests
//  The event a canceled Send Later message is announced as.
//
//  Its row is gone by then, so everything a client needs has to come from what was kept: an
//  event with `chats: []` throws in the client's handler, and one without `dateDeleted` reads
//  as an ordinary update to a message that is still coming.

import BBCore
import BBEvents
import BBIMessage
import BBInterfaces
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("A canceled Send Later message's event", .removingChatDBCopies)
struct CanceledScheduledEventTests {

  @Test("It is an updated-message with dateDeleted, naming the chat the message was in")
  func payload() async throws {
    let guid = MessageEventFixture.outgoingGUID
    let fixture = try await MessageEventFixture(release: .sequoia, scheduled: guid)
    let row = try #require(try await fixture.repository.messageReads.message(guid: guid))
    let chats = try await fixture.repository.changeFeed.chatRowIDs(forMessages: [row.rowID])
    let expected = try #require(
      try await fixture.repository.chatReads.chats(forMessageGUID: guid).first)
    var hydrator = EventHydrator(chatDatabase: fixture.repository)

    let announced = await ChangeAnnouncements.announcements(
      for: MessageChange(
        message: row, isNew: false, changedFields: [.deleted],
        deletion: MessageDeletion(
          detectedAt: Date(timeIntervalSince1970: 1_700_000_000.5),
          chatRowIDs: chats[row.rowID] ?? [])),
      serializer: fixture.serializer, hydrator: &hydrator)

    #expect(announced.count == 1)
    let event = try #require(announced.first?.event)
    #expect(event.name == .updatedMessage)
    #expect(event.fullPayload["guid"]?.stringValue == guid)
    #expect(event.fullPayload["dateDeleted"]?.intValue == 1_700_000_000_500)
    #expect(event.fullPayload["scheduleType"]?.intValue == 2)
    #expect(event.fullPayload["chats"]?[0]?["guid"]?.stringValue == expected.guid)
    // Push and webhooks hear it too, and are what a client in the background has.
    #expect(event.notificationPayload["dateDeleted"]?.intValue == 1_700_000_000_500)
    #expect(event.notificationPayload["scheduleType"]?.intValue == 2)
  }

  @Test("An ordinary update has no dateDeleted key at all")
  func ordinaryUpdate() async throws {
    let guid = MessageEventFixture.outgoingGUID
    let fixture = try await MessageEventFixture()
    let row = try #require(try await fixture.repository.messageReads.message(guid: guid))
    var hydrator = EventHydrator(chatDatabase: fixture.repository)
    let event = try #require(
      await ChangeAnnouncements.event(
        for: MessageChange(message: row, isNew: false, changedFields: [.delivered]),
        serializer: fixture.serializer, hydrator: &hydrator))
    #expect(event.fullPayload["dateDeleted"] == nil)
    #expect(event.notificationPayload["dateDeleted"] == nil)
  }
}
