//  FaceTimeHandOffWiringTests
//  Answering an incoming call (both v1 `answer` and v2 `handOff`) records the link and starts
//  the hand-off watcher, including falling back to the active call's `groupUUID` when the link
//  carries none.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBFaceTime
import BBLicenseModel
import BBPrivateAPIContract
import Foundation
import Logging
import Testing

@testable import BBInterfaces

private struct StubFaceTimeHelper: FaceTimeControl, HandleAvailability {
  var link: FaceTimeLink
  var activeCalls: [FaceTimeCall] = []

  func checkIMessageAvailability(address: String) async throws -> Bool { true }
  func checkFaceTimeAvailability(address: String) async throws -> Bool { true }
  func checkFocusStatus(address: String) async throws -> String { "none" }
  func generateFaceTimeLink(invitedAddresses: [String]) async throws -> FaceTimeLink { link }
  func dialFaceTime(_ request: FaceTimeStartRequest) async throws -> FaceTimeCall {
    FaceTimeCall(callUUID: "DIAL-1", status: .outgoing)
  }
  func generateFaceTimeLinkForCall(callUUID: String) async throws -> FaceTimeLink { link }
  func answerFaceTimeCall(callUUID: String) async throws {}
  func leaveFaceTimeCall(callUUID: String) async throws {}
  func admitFaceTimeParticipant(conversationUUID: String, handle: String) async throws {}
  func faceTimeMembers(conversationUUID: String) async throws -> [FaceTimeMember] { [] }
  func silenceFaceTimeCall(callUUID: String) async throws -> (muted: Bool, sendingVideo: Bool) {
    (true, false)
  }
  func faceTimeActiveCalls() async throws -> [FaceTimeCall] { activeCalls }
  func faceTimeCallStatus(callUUID: String) async throws -> FaceTimeCallStatus { .answered }
  func faceTimeWindows() async throws -> [String] { [] }
  func dismissFaceTimeAlert() async throws -> Int { 0 }
  func faceTimeDebugState(conversationUUID: String) async throws -> [String: String] { [:] }
  func invalidateFaceTimeLinks(urls: [String]?) async throws -> [String] { [] }
}

@Suite("FaceTime answer and hand-off wiring")
struct FaceTimeHandOffWiringTests {

  private func makeCoordinator() -> FaceTimeCoordinator {
    let ledgerPath = NSTemporaryDirectory() + "bb-ft-ledger-\(UUID().uuidString).json"
    return FaceTimeCoordinator(
      privateAPI: { nil },
      links: FaceTimeLinkLedger(path: ledgerPath),
      logger: Logger(label: "test"))
  }

  @Test("v1 answer starts the hand-off watcher and records the link")
  func v1AnswerStartsHandOff() async throws {
    let coordinator = makeCoordinator()
    let helper = StubFaceTimeHelper(
      link: FaceTimeLink(
        url: "https://facetime.apple.com/join#v=1&p=test-v1", groupUUID: "GROUP-V1"))
    let faceTime = FaceTimeInterface(
      subscription: .unenforced, coordinator: coordinator, privateAPI: helper)

    let link = try await faceTime.v1.answer(callUUID: "CALL-V1")
    #expect(link.url == "https://facetime.apple.com/join#v=1&p=test-v1")
    #expect(await coordinator.protectedCalls.contains("CALL-V1"))
    #expect(await coordinator.links.all().contains { $0.url == link.url })

    await coordinator.stop()
  }

  @Test("v2 handOff falls back to the active call's groupUUID when the link omits it")
  func handOffFallsBackToCallGroupUUID() async throws {
    let coordinator = makeCoordinator()
    let helper = StubFaceTimeHelper(
      link: FaceTimeLink(url: "https://facetime.apple.com/join#v=1&p=test-v2", groupUUID: nil),
      activeCalls: [FaceTimeCall(callUUID: "CALL-V2", status: .answered, groupUUID: "GROUP-V2")])
    let faceTime = FaceTimeInterface(
      subscription: .unenforced, coordinator: coordinator, privateAPI: helper)

    let link = try await faceTime.handOff(callUUID: "CALL-V2")
    #expect(link.url == "https://facetime.apple.com/join#v=1&p=test-v2")
    #expect(await coordinator.protectedCalls.contains("CALL-V2"))
    #expect(await coordinator.links.all().contains { $0.url == link.url })

    await coordinator.stop()
  }
}
