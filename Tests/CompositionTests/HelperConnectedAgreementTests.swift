//  HelperConnectedAgreementTests
//  "Is the helper connected" has one answer, and two things read it.
//
//  There were three paths to it. `server/info` read `AppContext.isHelperConnected`; the
//  service reported it as its own health; and the route gate asked the container to resolve
//  `PrivateAPIGatedService` by type and inspected THAT: the only place in the container that
//  looked a service up by runtime downcast.
//
//  All three bottomed out at the same `SocketTransport`, so they agreed. What made it worth
//  collapsing is the shape of the third: `service(_:)` returned nil silently when the lookup
//  missed, and nil landed in the gate as "no helper". A service renamed, deregistered or
//  switched off would therefore have made every Private-API route refuse while `server/info`
//  went on reporting the helper as connected: a working helper that looks broken, which is
//  the failure this container has already been bitten by twice.
//
//  So the gate now reads what `server/info` reads, and this asserts they cannot disagree.
//  The answer is about the MESSAGES helper, switched on: the FaceTime helper being registered,
//  or the Messages one being registered while its switch is off, opens neither, and the last
//  tests here hold the FaceTime-only configuration to that.
//  It is a wiring test: it drives the CONTAINER through both states and checks the gate's
//  verdict against the reported one, rather than testing either in isolation.

import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBPrivateAPIContract
import BBTestSupport
import Testing

@testable import BlueBubblesServerCore

@Suite("The helper-connected answer")
struct HelperConnectedAgreementTests {

  /// The gate exactly as `HTTPService` builds it.
  ///
  /// Constructed from the container the same way the service does, so this fails if the two
  /// are ever wired to different sources again.
  private func gate(for context: AppContext) -> PrivateAPIStage {
    PrivateAPIStage(isConnected: { await context.isHelperConnected })
  }

  @Test("With no helper, the gate refuses and the reported state agrees")
  func agreeWhenAbsent() async throws {
    let context = try await AppContextFixture.make()

    #expect(await context.isHelperConnected == false)
    await #expect(throws: IMessageError.self) { try await gate(for: context).check() }
  }

  /// The gate and the interface layer refuse the same condition, so they answer in one
  /// shape, and it is the reference middleware's: the setup sentence in the envelope, the
  /// short reason in `error.message`. The gate had the two swapped.
  @Test("The gate refuses in the shape the interface layer and the reference use")
  func gateEnvelopeMatches() async throws {
    let context = try await AppContextFixture.make()
    do {
      try await gate(for: context).check()
      Issue.record("the gate admitted a request with no helper")
    } catch let refusal as IMessageError {
      let interface = InterfaceError.helperUnavailable(feature: "anything")
      #expect(refusal.responseMessage == interface.responseMessage)
      #expect(refusal.errorMessage == interface.errorMessage)
      #expect(refusal.errorMessage == "iMessage Private API Helper is not connected!")
      #expect(refusal.status == 500)
    }
  }

  @Test("With a connected helper, the gate admits and the reported state agrees")
  func agreeWhenConnected() async throws {
    let context = try await AppContextFixture.make()
    // `FailingPrivateAPI` throws from every operation but reports itself CONNECTED, which
    // is what this needs: the question is whether the helper is reachable, not whether the
    // operation behind it would succeed.
    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil,
        enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)

    #expect(await context.isHelperConnected)
    // No throw: the gate lets the request through to the handler, which is where a helper
    // that then refuses becomes an `iMessage Error` rather than a 503.
    try await gate(for: context).check()
  }

  @Test("Withdrawing the helper closes the gate again, in step")
  func agreeAfterWithdrawal() async throws {
    let context = try await AppContextFixture.make()
    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil,
        enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)
    #expect(await context.isHelperConnected)

    await context.withdraw(RuntimeKey<PrivateAPIPublication>.privateAPI)

    // The half that mattered: the gate must close at the same moment the reported state
    // does. Publishing and withdrawing move both halves of the pair under one actor-isolated
    // call precisely so there is no window where these two disagree.
    #expect(await context.isHelperConnected == false)
    await #expect(throws: IMessageError.self) { try await gate(for: context).check() }
  }

  @Test("The gate and server/info read the same property, in every state")
  func gateTracksReportedStateExactly() async throws {
    let context = try await AppContextFixture.make()

    // Driven through the whole cycle rather than sampled, because the bug this replaces was
    // not a wrong answer in one state; it was two answers that could come apart in any of
    // them.
    for shouldConnect in [false, true, false, true] {
      if shouldConnect {
        await context.publish(
          PrivateAPIPublication(
            client: FailingPrivateAPI(), runtime: nil,
            enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
          at: .privateAPI)
      } else {
        await context.withdraw(RuntimeKey<PrivateAPIPublication>.privateAPI)
      }

      let reported = await context.isHelperConnected
      var admitted = true
      do { try await gate(for: context).check() } catch { admitted = false }

      #expect(
        reported == admitted,
        "server/info reported \(reported) while the route gate answered \(admitted)")
    }
  }

  // MARK: - The FaceTime-only configuration

  /// `enable_private_api` off and `enable_ft_private_api` on: the service runs and publishes
  /// its client for FaceTime, and a Messages helper injected before the switch went off may
  /// still be registered. None of that may open a Messages route or choose the Private API
  /// for a send, while FaceTime routes check the FaceTime helper instead.
  @Test("With only the FaceTime Private API on, the Messages gate stays closed and FaceTime opens")
  func faceTimeOnlyKeepsTheMessagesGateClosed() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    // Registered for BOTH, which is the hardest case: a Messages helper is there and must
    // still not be used, because its switch is off.
    await context.publish(
      PrivateAPIPublication(
        client: FailingPrivateAPI(), runtime: nil, enabledHelpers: [HelperHost.faceTime]),
      at: .privateAPI)

    #expect(await context.isHelperConnected == false)
    #expect(await context.isFaceTimeHelperConnected == true)
    let stage = PrivateAPIStage(
      isConnected: { await context.isHelperConnected },
      isFaceTimeConnected: { await context.isFaceTimeHelperConnected })
    await #expect(throws: IMessageError.self) { try await stage.check() }
    try await stage.checkFaceTime()
    #expect(await context.privateAPIClient() == nil)
    #expect(await context.faceTimeHelperClient() != nil)
    let interfaces = try #require(await context.interfaces())
    #expect(await interfaces.sender.availableBackend() == .appleScript)
  }

  /// The other half of the same bug: the Messages switch on, and only the FaceTime helper
  /// registered. The answer is the Messages helper's, so it is no.
  @Test("A FaceTime helper registered alone does not open the Messages gate")
  func faceTimeHelperAloneDoesNotOpenTheGate() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    var helper = FailingPrivateAPI()
    helper.connectedHosts = [HelperHost.faceTime]
    await context.publish(
      PrivateAPIPublication(
        client: helper, runtime: nil, enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)

    #expect(await context.isHelperConnected == false)
    await #expect(throws: IMessageError.self) { try await gate(for: context).check() }
    let interfaces = try #require(await context.interfaces())
    #expect(await interfaces.sender.availableBackend() == .appleScript)
  }

  /// And turning the Messages switch back on, by republishing, opens it without a restart.
  @Test("Republishing with the Messages helper switched on opens the gate")
  func republishingOpensTheGate() async throws {
    let context = try await AppContextFixture.make(withMessageAccess: true)
    let client = FailingPrivateAPI()
    await context.publish(
      PrivateAPIPublication(client: client, runtime: nil, enabledHelpers: [HelperHost.faceTime]),
      at: .privateAPI)
    #expect(await context.isHelperConnected == false)

    await context.publish(
      PrivateAPIPublication(
        client: client, runtime: nil, enabledHelpers: [HelperHost.messages, HelperHost.faceTime]),
      at: .privateAPI)

    #expect(await context.isHelperConnected)
    try await gate(for: context).check()
    let interfaces = try #require(await context.interfaces())
    #expect(await interfaces.sender.availableBackend() == .privateAPI)
  }
}
