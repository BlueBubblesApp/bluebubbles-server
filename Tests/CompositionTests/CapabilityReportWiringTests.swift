//  CapabilityReportWiringTests
//  The container answers `GET /api/v2/server/capabilities` from the same three sources the
//  routes read, and the shipping registry serves it.
//
//  `CapabilityReport` is assessed in its own suites from values. What only a container can
//  get wrong is WHERE those values come from: the published Private API client (so a helper
//  connecting moves the report with no restart), the interfaces over chat.db (so the report
//  says unreadable exactly when the chat-database stage refuses), and the license runtime.

import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBTestSupport
import Testing

@testable import BlueBubblesServerCore

@Suite("Capability report wiring")
struct CapabilityReportWiringTests {

  @Test("No helper and no chat.db: the report says so, from the container's own answers")
  func nothingPublished() async throws {
    let context = try await AppContextFixture.make()
    let report = await context.capabilityReport()
    #expect(report.messagesHelperConnected == false)
    #expect(report.faceTimeHelperConnected == false)
    #expect(report.helperReportedCapabilities == false)
    #expect(report.messageDatabaseReadable == (await context.interfaces() != nil))
    #expect(report.messageDatabaseReadable == false)
    #expect(report.macOSMajor == PrivateAPICapability.currentMacOSMajor)
  }

  @Test("A published helper and its report move the answer, with no restart")
  func publishedHelper() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    #expect(await context.capabilityReport().messageDatabaseReadable == true)

    var client = FailingPrivateAPI()
    client.connectedHosts = [.messages]
    client.capabilities = HelperCapabilityReport(resolved: [.polls: false])
    await context.publish(
      PrivateAPIPublication(client: client, runtime: nil, enabledHelpers: [.messages]),
      at: .privateAPI)

    let report = await context.capabilityReport()
    #expect(report.messagesHelperConnected == true)
    #expect(report.faceTimeHelperConnected == false)
    #expect(report.helperReportedCapabilities == true)
    let polls = try #require(report.entries.first { $0.capability.id == "polls" })
    #expect(polls.assessment.reasons.first == .notResolvedByHelper)
    #expect(polls.assessment.source == .helperReport)
  }

  @Test("The shipping registry has the route's controller, and every server mounts it")
  func registeredAndMounted() async throws {
    let context = try await AppContextFixture.make()
    let registry = await ServerComposition.buildHandlers(
      context: context, authMode: .password, codecs: .legacyOnly())
    #expect(registry.missing(for: [AdditiveRoutes.capabilities]).isEmpty)
    let mounted = await ServerComposition.routeGroups(
      authMode: .password, codecs: .legacyOnly())
    #expect(mounted.contains { $0.name == AdditiveRoutes.capabilities.name })
  }
}
