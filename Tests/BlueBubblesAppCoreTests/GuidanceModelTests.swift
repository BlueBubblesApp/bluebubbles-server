//  GuidanceModelTests
//  What the Guides page reads about this Mac, through faked doors.
//
//  What is asserted: the five answers land in one status; a contact count that cannot be read
//  is "not known", never zero; and no server, or a server that stops between the reads, is no
//  status at all rather than one assembled around a failed read.

import BBCore
import Testing

@testable import BlueBubblesAppCore

@Suite("Guidance model")
@MainActor
struct GuidanceModelTests {

  private struct Unreadable: Error {}

  private func model(
    available: Bool = true,
    contacts: @escaping @MainActor () async throws -> Int? = { 42 },
    privateAPI: @escaping @MainActor () async throws -> Bool = { true },
    helper: Bool = false,
    push: Bool = true,
    contactsEnabled: Bool = true
  ) -> GuidanceModel {
    GuidanceModel(
      doors: .init(
        isAvailable: { available },
        contactCount: contacts,
        contactsEnabled: { contactsEnabled },
        privateAPIEnabled: privateAPI,
        helperConnected: { helper },
        pushConfigured: { push }))
  }

  @Test("Every answer lands in one status")
  func assembles() async {
    let guidance = model()
    await guidance.reload()
    #expect(
      guidance.status
        == GuidanceStatus(
          privateAPI: true, helperConnected: false, pushConfigured: true, contactsIndexed: 42,
          contactsEnabled: true))
  }

  @Test("A contact count that cannot be read is not known, not zero")
  func unreadableCount() async {
    let guidance = model(contacts: { throw Unreadable() })
    await guidance.reload()
    #expect(guidance.status != nil)
    #expect(guidance.status?.contactsIndexed == nil)
  }

  @Test("No server is no status")
  func noServer() async {
    var asked = false
    let guidance = model(
      available: false,
      privateAPI: {
        asked = true
        return true
      })
    await guidance.reload()
    #expect(guidance.status == nil)
    #expect(!asked)
  }

  @Test("A server that stops between the reads leaves nothing half-assembled")
  func stopsMidway() async {
    let guidance = model()
    await guidance.reload()
    #expect(guidance.status != nil)

    let stopped = model(privateAPI: { throw ServerNotRunning() })
    await stopped.reload()
    #expect(stopped.status == nil)
  }
}
