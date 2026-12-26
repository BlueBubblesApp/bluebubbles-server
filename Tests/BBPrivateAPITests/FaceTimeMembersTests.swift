//  FaceTimeMembersTests
//  Member decoding, waiting-room admission priority, handle matching, and upgraded call lookup
//  in `FaceTimeBridge`, exercised against Objective-C stand-ins for TelephonyUtilities objects.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPIContract
import Foundation
import Testing

@testable import BlueBubblesFaceTimeHelper

private final class FakeHandle: NSObject {
  @objc let value: String
  init(_ value: String) { self.value = value }
}

private final class FakeMember: NSObject {
  @objc let handle: FakeHandle
  @objc let handles: NSSet
  @objc let nickname: String?
  @objc let dateReceivedLetMeIn: NSDate?
  @objc let joinedFromLetMeIn: Bool
  @objc let isLightweightMember: Bool

  init(
    _ primary: String,
    extra: [String] = [],
    nickname: String? = nil,
    knocked: Bool = false,
    joinedFromLetMeIn: Bool = false,
    lightweight: Bool = false
  ) {
    self.handle = FakeHandle(primary)
    self.handles = NSSet(array: ([primary] + extra).map(FakeHandle.init))
    self.nickname = nickname
    self.dateReceivedLetMeIn = knocked ? NSDate() : nil
    self.joinedFromLetMeIn = joinedFromLetMeIn
    self.isLightweightMember = lightweight
  }
}

private final class FakeParticipant: NSObject {
  @objc let handle: FakeHandle
  @objc let identifier: UInt64
  @objc let isLightweight: Bool

  init(_ value: String, identifier: UInt64 = 0, lightweight: Bool = false) {
    self.handle = FakeHandle(value)
    self.identifier = identifier
    self.isLightweight = lightweight
  }
}

private final class FakeConversation: NSObject {
  @objc let pendingMembers: NSSet
  @objc let remoteMembers: NSSet
  @objc let lightweightMembers: NSSet
  @objc let activeRemoteParticipants: NSSet?
  @objc let activeLightweightParticipants: NSSet?
  @objc let localParticipantIdentifier: UInt64

  init(
    pending: [FakeMember] = [],
    remote: [FakeMember] = [],
    lightweight: [FakeMember] = [],
    activeRemote: [FakeParticipant]? = [],
    activeLightweight: [FakeParticipant]? = [],
    localID: UInt64 = 0
  ) {
    self.pendingMembers = NSSet(array: pending)
    self.remoteMembers = NSSet(array: remote)
    self.lightweightMembers = NSSet(array: lightweight)
    self.activeRemoteParticipants = activeRemote.map { NSSet(array: $0) }
    self.activeLightweightParticipants = activeLightweight.map { NSSet(array: $0) }
    self.localParticipantIdentifier = localID
  }
}

private final class FakeUpgradedCall: NSObject {
  @objc let callUUID: String
  @objc let upgradedFromCallUUID: NSUUID?

  init(callUUID: String, upgradedFrom: UUID? = nil) {
    self.callUUID = callUUID
    self.upgradedFromCallUUID = upgradedFrom.map { $0 as NSUUID }
  }
}

private final class FakeCallCenter: NSObject {
  @objc let currentCalls: NSArray

  init(calls: [FakeUpgradedCall]) {
    self.currentCalls = calls as NSArray
  }

  @objc func callWithCallUUID(_ uuid: String) -> AnyObject? {
    currentCalls.compactMap { $0 as? FakeUpgradedCall }.first { $0.callUUID == uuid }
  }
}

@Suite("FaceTime member decoding and admission")
@MainActor
struct FaceTimeMembersTests {

  @Test("Admitting prefers the waiting room over the active conversation's lightweight roster")
  func admitPrefersWaitingRoomOverActiveRoster() throws {
    let guestInActive = FakeMember(
      "temp:guest-1", nickname: "Phone", knocked: true, lightweight: true)
    let guestInLobby = FakeMember(
      "temp:guest-1", nickname: "Phone", knocked: true, lightweight: true)
    let activeConversation = FakeConversation(lightweight: [guestInActive])
    let waitingRoom = FakeConversation(pending: [guestInLobby])

    let target = try #require(
      FaceTimeBridge.admitTarget(
        handle: "temp:guest-1", waitingRoom: waitingRoom, activeConversation: activeConversation))

    // Compared outside `#expect`: Swift 6.3 crashes on `===` inside it when one side is
    // `AnyObject` and the other a concrete class, and the gate builds with 6.3.
    let targetsWaitingRoom = target.conversation === waitingRoom
    let targetsLobbyGuest = target.member === guestInLobby
    #expect(targetsWaitingRoom)
    #expect(targetsLobbyGuest)
  }

  @Test("Admitting falls back to active conversation when waiting room has no match")
  func admitFallsBackToActiveConversation() throws {
    let guestInActive = FakeMember("temp:guest-2", lightweight: true)
    let activeConversation = FakeConversation(lightweight: [guestInActive])

    let target = try #require(
      FaceTimeBridge.admitTarget(
        handle: "temp:guest-2", waitingRoom: nil, activeConversation: activeConversation))

    let targetsActiveConversation = target.conversation === activeConversation
    let targetsActiveGuest = target.member === guestInActive
    #expect(targetsActiveConversation)
    #expect(targetsActiveGuest)
  }

  @Test("Active participant matching survives phone format differences and secondary aliases")
  func activeMatchingHandlesFormatsAndAliases() {
    let callee = FakeMember("2025550100", extra: ["callee@example.com"])
    let conversation = FakeConversation(
      remote: [callee],
      activeRemote: [FakeParticipant("+12025550100")])

    let decoded = FaceTimeBridge.decodeMembers(of: conversation, in: .call)
    #expect(decoded.count == 1)
    #expect(decoded[0].isActive == true)
    #expect(decoded[0].isPending == false)

    let aliasConversation = FakeConversation(
      remote: [callee],
      activeRemote: [FakeParticipant("CALLEE@EXAMPLE.COM")])
    let aliasDecoded = FaceTimeBridge.decodeMembers(of: aliasConversation, in: .call)
    #expect(aliasDecoded.count == 1)
    #expect(aliasDecoded[0].isActive == true)
  }

  @Test("Nil active participant sets do not mark un-admitted roster guests as active")
  func nilActiveSetsStayPending() {
    let guest = FakeMember("temp:guest-3", knocked: true, lightweight: true)
    let conversation = FakeConversation(
      lightweight: [guest], activeRemote: nil, activeLightweight: nil)

    let decoded = FaceTimeBridge.decodeMembers(of: conversation, in: .call)
    #expect(decoded.count == 1)
    #expect(decoded[0].isActive == false)
    #expect(decoded[0].isPending == true)
  }

  @Test("Active remote participants absent from the roster are synthesized, excluding local Mac")
  func activeParticipantNotInRosterIsSynthesized() {
    let callee = FakeMember("+12025550100")
    let conversation = FakeConversation(
      remote: [callee],
      activeRemote: [
        FakeParticipant("+12025550100", identifier: 20),
        FakeParticipant("self@example.com", identifier: 10),
        FakeParticipant("other-device@example.com", identifier: 30),
      ],
      localID: 10)

    let decoded = FaceTimeBridge.decodeMembers(of: conversation, in: .call)
    let activeHandles = Set(decoded.filter(\.isActive).map(\.handle.value))
    #expect(activeHandles == ["+12025550100", "other-device@example.com"])
    #expect(!activeHandles.contains("self@example.com"))
  }

  @Test("Merging active and waiting-room copies preserves isLightweight and nickname")
  func mergePreservesMetadata() {
    let fromCall = FaceTimeMember(
      handle: FaceTimeHandle(value: "temp:guest-4"),
      nickname: "Guest",
      isPending: true,
      isWaitingToBeLetIn: false,
      joinedFromLetMeIn: true,
      isActive: false,
      isLightweight: true)
    let fromWaitingRoom = FaceTimeMember(
      handle: FaceTimeHandle(value: "temp:guest-4"),
      nickname: nil,
      isPending: true,
      isWaitingToBeLetIn: true,
      joinedFromLetMeIn: false,
      isActive: false,
      isLightweight: false)

    let merged = FaceTimeBridge.mergeMembers([fromCall, fromWaitingRoom])
    #expect(merged.count == 1)
    #expect(merged[0].isLightweight == true)
    #expect(merged[0].isWaitingToBeLetIn == true)
    #expect(merged[0].joinedFromLetMeIn == true)
    #expect(merged[0].nickname == "Guest")
  }

  @Test("findCall resolves an upgraded call by upgradedFromCallUUID")
  func findCallResolvesUpgradedCall() throws {
    let original = UUID()
    let upgraded = FakeUpgradedCall(callUUID: "UPGRADED-CALL-UUID", upgradedFrom: original)
    let center = FakeCallCenter(calls: [upgraded])

    let found = try FaceTimeBridge.findCall(callUUID: original.uuidString, on: center)
    let matchedUpgraded = found === upgraded
    #expect(matchedUpgraded)
  }
}
