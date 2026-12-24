//  ScheduleEventWiringTests
//  The composed scheduled-message interface announces on the server's bus.
//
//  `ScheduleInterface` takes its bus as an optional, so a composition root that forgot to
//  pass one would build an interface that changes the queue in silence, and every
//  interface-level test would still pass. This one goes through the container the HTTP
//  routes and the app use.

import BBEvents
import BBInterfaces
import BBTestSupport
import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Scheduled message event wiring")
struct ScheduleEventWiringTests {

  @Test("A message queued through the container reaches the server's event bus")
  func containerScheduleAnnounces() async throws {
    let context: AppContext = try await AppContextFixture.make()
    let sink = RecordingSink(id: .socket, projection: .full)
    await context.events.register(sink)

    _ = try await context.schedule.create(
      ScheduleInterface.NewMessage(
        payload: ScheduleInterface.Payload(
          chatGUID: "iMessage;-;someone@example.com", message: "BB test wiring",
          method: .appleScript),
        scheduledFor: Date().addingTimeInterval(3600)))

    await context.events.settle()
    #expect(await sink.events.map(\.name) == [.scheduledMessageCreated])
  }
}
