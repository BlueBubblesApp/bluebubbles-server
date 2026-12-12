//  HelperEventTranslatorTests
//  What a helper's report becomes on the bus, driven through the translator with scripted
//  lookups rather than through a helper, a registry and an event bus.
//
//  The payload shapes are pinned by `FaceTimeEventShapeTests`, `FindMyWireShapeTests` and
//  `FindMyEventKeyTests` against the static mappings. These hold what only the translator
//  decides: which lookups it asks, when a call counts as new, and that its memory of calls is
//  bounded.

import BBCore
import BBEvents
import BBInterfaces
import BBPrivateAPIContract
import Foundation
import Testing

@Suite("Helper event translation")
struct HelperEventTranslatorTests {

  private static let now = Date(timeIntervalSince1970: 1_700_000_000)

  /// Records which lookups were asked, so a test can say a disabled path asked nothing.
  private actor Asked {
    var handles: [String] = []
    func handle(_ address: String) { handles.append(address) }
  }

  private func translator(
    calling: Bool, asked: Asked = Asked(),
    recordFindMy: @escaping @Sendable (FindMyFriend) async -> (FindMyFriend, name: String?)? = {
      _ in nil
    }
  ) -> HelperEventTranslator {
    HelperEventTranslator(
      lookups: .init(
        faceTimeCallingEnabled: { calling },
        serializedHandle: { address in
          await asked.handle(address)
          return .object(["address": .string(address)])
        },
        recordFindMy: recordFindMy))
  }

  private func call(_ uuid: String, _ status: FaceTimeCallStatus) -> PrivateAPIEvent {
    .faceTimeCallChanged(
      call: FaceTimeCall(
        callUUID: uuid, status: status, handle: FaceTimeHandle(value: "someone@example.com")),
      payload: [:])
  }

  @Test("A ringing call is announced once however many times it rings")
  func ringingIsAnnouncedOnce() async {
    let translator = translator(calling: true)
    let first = await translator.translate(call("CALL-1", .incoming), now: Self.now)
    let again = await translator.translate(call("CALL-1", .incoming), now: Self.now)
    #expect(first?.event.name == .faceTimeCallStatusChanged)
    #expect(again == nil)
  }

  @Test("The caller's handle is looked up only with hand-off on")
  func handleIsAskedOnlyWhenCalling() async throws {
    let asked = Asked()
    let off = translator(calling: false, asked: asked)
    let standard = try #require(await off.translate(call("CALL-1", .incoming), now: Self.now))
    #expect(standard.event.name == .incomingFaceTime)
    #expect(await asked.handles.isEmpty)

    let on = translator(calling: true, asked: asked)
    let announced = try #require(await on.translate(call("CALL-2", .incoming), now: Self.now))
    #expect(await asked.handles == ["someone@example.com"])
    #expect(announced.event.fullPayload["handle"]?["address"]?.stringValue == "someone@example.com")
  }

  /// The bound. The set of announced calls grew for the life of the process: one UUID per call
  /// the Mac ever saw. An ended call is forgotten, and the rest are capped.
  @Test("An ended call is forgotten, and the memory of calls is capped")
  func callMemoryIsBounded() async {
    let translator = translator(calling: true)
    _ = await translator.translate(call("CALL-1", .incoming), now: Self.now)
    #expect(await translator.rememberedCallCount == 1)
    _ = await translator.translate(call("CALL-1", .disconnected), now: Self.now)
    #expect(await translator.rememberedCallCount == 0)

    for index in 0..<(HelperEventTranslator.rememberedCalls * 3) {
      _ = await translator.translate(call("CALL-\(index)", .incoming), now: Self.now)
    }
    #expect(await translator.rememberedCallCount == HelperEventTranslator.rememberedCalls)
  }

  @Test("A FindMy position is announced only when the cache changed")
  func findMyFollowsTheCache() async throws {
    let friend = FindMyFriend(
      handle: "someone@example.com", isSharingWithMe: true, isFollowingMyLocation: false)
    let unchanged = translator(calling: false)
    #expect(await unchanged.translate(.findMyLocationUpdated(friend: friend)) == nil)

    let changed = translator(calling: false, recordFindMy: { ($0, name: "Someone") })
    let announced = try #require(await changed.translate(.findMyLocationUpdated(friend: friend)))
    #expect(announced.event.name == .newFindMyLocation)
    #expect(announced.rateLimitKey == "someone@example.com")
  }

  @Test("Connection bookkeeping reaches no client")
  func bookkeepingIsSilent() async {
    let translator = translator(calling: true)
    #expect(
      await translator.translate(
        .helperRegistered(host: .messages, protocolVersion: nil, eventRung: nil))
        == nil)
    #expect(await translator.translate(.helperDisconnected(host: .faceTime)) == nil)
  }
}
