//  SendCacheTests
//  One `tempGuid`, one send, and one answer however many times it is asked for.
//
//  The window this closes is the hydration wait: a send holds its response until the row
//  appears in `chat.db`, up to 60 seconds, so a client or a proxy with a shorter timeout gives
//  up and retries, while the first send is still in flight or after it answered into a
//  connection nobody was reading. The retry is the client behaving correctly. Sending the
//  message twice, into a real conversation, is what this server did about it.
//
//  What is asserted here is the cache's shape, because that is what decides the behavior:
//  what waits, what is refused, what is answered from memory, what sends, and what happens
//  to a claim nobody released. `SendRouteClaimTests` holds the routes to it.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBCore
import BBHTTPAPI
import BBTestCore
import Foundation
import Testing

@testable import BBHandlers

@Suite("Send cache")
struct SendCacheTests {

  private static func claim(
    _ id: String?, path: String = "/api/v1/message/text", text: String = "BB test"
  ) -> SendClaim {
    SendClaim(id, path: path, fields: .object(["message": .string(text)]))
  }

  private static func ticket(_ admission: SendCache.Admission<String>) -> SendTicket? {
    if case .send(let ticket) = admission { return ticket }
    return nil
  }

  private static func isSend(_ admission: SendCache.Admission<String>) -> Bool {
    ticket(admission) != nil
  }

  private static func isWait(_ admission: SendCache.Admission<String>) -> Bool {
    if case .wait = admission { return true }
    return false
  }

  private static func isRefused(_ admission: SendCache.Admission<String>) -> Bool {
    if case .refuse = admission { return true }
    return false
  }

  private static func answer(_ admission: SendCache.Admission<String>) -> String? {
    if case .answered(let answer) = admission { return answer }
    return nil
  }

  /// Sends under `claim` and answers it with `answer`.
  private static func send(
    _ claim: SendClaim, answering answer: String, on cache: SendCache
  ) async throws {
    let ticket = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))
    await cache.finish(ticket, of: claim, answering: answer)
  }

  @Test("The same request while the first is in flight waits for it, rather than sending")
  func repeatWaits() async {
    let cache = SendCache()
    #expect(Self.isSend(await cache.admit(Self.claim("A5E1-1"), answering: String.self)))
    #expect(Self.isWait(await cache.admit(Self.claim("A5E1-1"), answering: String.self)))
  }

  /// A different send cannot go out under an id another send holds, and it is not a retry
  /// of that send, so it has nothing to wait for.
  @Test("A different request under a temp GUID in flight is refused")
  func differentRequestInFlightIsRefused() async {
    let cache = SendCache()
    _ = await cache.admit(Self.claim("A5E1-2"), answering: String.self)
    let other = Self.claim("A5E1-2", text: "BB test, another")
    #expect(Self.isRefused(await cache.admit(other, answering: String.self)))
  }

  /// **The duplicate this exists for.** The first send answered into a connection that had
  /// already gone, and the client asks again: it gets the message that was sent, and nothing
  /// is sent a second time.
  @Test("Once the send answers, the same request is given that answer and sends nothing")
  func answeredRequestIsAnsweredAgain() async throws {
    let cache = SendCache()
    let claim = Self.claim("A5E1-3")
    try await Self.send(claim, answering: "the sent message", on: cache)
    #expect(await cache.count == 0, "an answered send kept its claim")
    #expect(Self.answer(await cache.admit(claim, answering: String.self)) == "the sent message")
    // And asking does not claim: a third request is answered the same way.
    #expect(Self.answer(await cache.admit(claim, answering: String.self)) == "the sent message")
  }

  /// The memory is keyed by the request as well as the id, so a client that reuses an id for
  /// a different message, or on another route, sends it rather than being answered with a
  /// message it did not ask for.
  @Test("The same temp GUID on a different request sends, and is remembered in its place")
  func differentRequestSends() async throws {
    let cache = SendCache()
    try await Self.send(Self.claim("A5E1-4"), answering: "first", on: cache)

    let otherText = Self.claim("A5E1-4", text: "BB test, another")
    try await Self.send(otherText, answering: "second", on: cache)
    #expect(Self.answer(await cache.admit(otherText, answering: String.self)) == "second")

    let otherRoute = Self.claim("A5E1-4", path: "/api/v1/message/attachment")
    #expect(Self.isSend(await cache.admit(otherRoute, answering: String.self)))
  }

  private struct SendFailed: Error {}

  /// Failure is forgotten. A send that failed is one the client SHOULD retry; remembering it
  /// would answer the retry with the failure, and holding the claim would turn one failure
  /// into minutes of waiting.
  @Test("A failed send is forgotten, so the retry sends")
  func failureIsForgotten() async throws {
    let cache = SendCache()
    let claim = Self.claim("A5E1-5")
    let ticket = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))
    await cache.abandon(ticket, failing: SendFailed())
    #expect(await cache.answeredCount == 0)
    #expect(Self.isSend(await cache.admit(claim, answering: String.self)))
  }

  @Test("Different temp GUIDs do not block each other")
  func distinctGUIDs() async {
    let cache = SendCache()
    #expect(Self.isSend(await cache.admit(Self.claim("A5E1-6"), answering: String.self)))
    #expect(Self.isSend(await cache.admit(Self.claim("A5E1-7"), answering: String.self)))
  }

  /// A client that sends no `tempGuid` cannot be deduplicated, and must not be held,
  /// refused or answered from memory for it: most sends carry none, and a shared "" key
  /// would let the first anonymous send block, or answer, every other one.
  @Test("A send with no temp GUID is never held, refused or remembered")
  func anonymousSendsAreNeverDeduplicated() async throws {
    let cache = SendCache()
    for id in [nil, ""] as [String?] {
      let claim = Self.claim(id)
      let first = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))
      #expect(Self.isSend(await cache.admit(claim, answering: String.self)))
      await cache.finish(first, of: claim, answering: "anonymous")
      #expect(Self.isSend(await cache.admit(claim, answering: String.self)))
    }
    #expect(await cache.count == 0)
    #expect(await cache.answeredCount == 0)
  }

  /// **The property that keeps a bug here from being permanent.** A claim nothing released
  /// is older than any send can run, and is treated as gone: the next request under the id
  /// sends. Without this the client is locked out of its own `tempGuid` until the process
  /// restarts, which is worse than the duplicate this exists to prevent. A remembered answer
  /// expires too. One wait for both, because the tests' fixed sleeps only become fewer
  /// (`TestSleepCeilingPolicyTests`).
  @Test("A claim nobody released, and a remembered answer, each expire on their own")
  func claimsAndAnswersExpire() async throws {
    let cache = SendCache(claimLifetime: .milliseconds(120), answerTTL: .milliseconds(120))
    let leaked = Self.claim("A5E1-8")
    #expect(Self.isSend(await cache.admit(leaked, answering: String.self)))
    #expect(Self.isWait(await cache.admit(leaked, answering: String.self)))
    let answered = Self.claim("A5E1-9")
    try await Self.send(answered, answering: "sent", on: cache)
    #expect(Self.answer(await cache.admit(answered, answering: String.self)) == "sent")

    try await Task.sleep(for: .milliseconds(200))
    #expect(
      Self.isSend(await cache.admit(leaked, answering: String.self)),
      "a leaked claim outlived the longest a send can run")
    #expect(
      Self.isSend(await cache.admit(answered, answering: String.self)),
      "a remembered answer outlived its TTL")
  }

  /// The key is client-supplied, so a client looping on fresh ids must not be able to grow
  /// this without limit. At the cap a send goes ahead unclaimed and the oldest answer is
  /// dropped, which at worst allows the duplicate this exists to prevent — the same outcome
  /// as having no cache, and never a refusal of a legitimate send.
  @Test("A flood of temp GUIDs is bounded, and sends rather than refusing")
  func boundedUnderFlood() async throws {
    let cache = SendCache(capacity: 8, answerCapacity: 8)
    for index in 0..<200 {
      #expect(Self.isSend(await cache.admit(Self.claim("flood-\(index)"), answering: String.self)))
    }
    #expect(await cache.count <= 8)
    for index in 0..<200 {
      try await Self.send(Self.claim("answered-\(index)"), answering: "sent \(index)", on: cache)
    }
    #expect(await cache.answeredCount <= 8)
    // The newest answers are the ones still remembered.
    #expect(
      Self.answer(await cache.admit(Self.claim("answered-199"), answering: String.self))
        == "sent 199")
  }

  /// The sentence a refused request gets is the reference's, from the socket path that is
  /// the only place it ever checked its own cache.
  @Test("The refusal names the temp GUID, in the reference's words")
  func refusalWording() {
    let refusal = WriteHandlers.alreadySending("A5E1-10")
    #expect(refusal.errorMessage == "Message is already queued to be sent (Temp GUID: A5E1-10)!")
  }

  // MARK: - Through the send combinator

  /// Counts how many times a send actually ran.
  private actor Sends {
    private(set) var count = 0
    func run(_ answer: String) -> String {
      count += 1
      return answer
    }
  }

  private struct Host: SendDeduplicating {
    let sendCache: SendCache
    init(_ cache: SendCache = SendCache()) { sendCache = cache }
  }

  /// What every send route goes through: a retry of an answered send runs nothing and
  /// returns what the first returned.
  @Test("A retry after the send answered runs nothing and is given the same answer")
  func combinatorAnswersARetry() async throws {
    let host = Host()
    let sends = Sends()
    let claim = Self.claim("A5E1-11")
    let first = try await WriteHandlers.claiming(claim, on: host) { await sends.run("sent") }
    let retry = try await WriteHandlers.claiming(claim, on: host) { await sends.run("twice") }
    #expect(first == "sent")
    #expect(retry == "sent")
    #expect(await sends.count == 1)
  }

  /// **The case the person sees.** The retry arrives while the first is still waiting for
  /// its row; refusing it showed a failed message for one that was sending. It waits, runs
  /// nothing, and is answered with the first send's message.
  @Test("A retry while the send runs waits for it and is given its answer")
  func retryWaitsForTheRunningSend() async throws {
    let cache = SendCache()
    let host = Host(cache)
    let sends = Sends()
    let claim = Self.claim("A5E1-12")
    let ticket = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))

    async let retry = WriteHandlers.claiming(claim, on: host) { await sends.run("twice") }
    try await waitUntil("the retry to wait on the send") { await cache.waitingCount == 1 }
    await cache.finish(ticket, of: claim, answering: "sent")

    #expect(try await retry == "sent")
    #expect(await sends.count == 0, "the retry sent instead of waiting")
    #expect(await cache.waitingCount == 0)
  }

  /// The person sees an error only when the send truly failed: the waiting retry is given
  /// the first send's own error, and runs nothing itself.
  @Test("A retry while the send runs is given its error when that send fails")
  func retryIsGivenTheFailure() async throws {
    let cache = SendCache()
    let host = Host(cache)
    let sends = Sends()
    let claim = Self.claim("A5E1-13")
    let ticket = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))

    async let retry = WriteHandlers.claiming(claim, on: host) { await sends.run("twice") }
    try await waitUntil("the retry to wait on the send") { await cache.waitingCount == 1 }
    await cache.abandon(ticket, failing: SendFailed())

    do {
      _ = try await retry
      Issue.record("the waiting retry was answered for a send that failed")
    } catch {
      #expect(error is SendFailed)
    }
    #expect(await sends.count == 0)
    // Nothing remembered: the next retry sends.
    let next = try await WriteHandlers.claiming(claim, on: host) { await sends.run("sent") }
    #expect(next == "sent")
  }

  /// A waiter registers on its own task, so the send can settle before it is listed. It
  /// still gets the outcome, the failure included, rather than hanging to its deadline.
  @Test("A retry that joins after the send settled still gets its outcome")
  func lateJoinGetsTheOutcome() async throws {
    let cache = SendCache()
    let claim = Self.claim("A5E1-14")
    let ticket = try #require(Self.ticket(await cache.admit(claim, answering: String.self)))
    guard case .wait(let joining, _) = await cache.admit(claim, answering: String.self) else {
      Issue.record("the repeat did not wait")
      return
    }
    await cache.abandon(ticket, failing: SendFailed())

    let late = OnceContinuation<any Sendable>()
    await cache.join(joining, late)
    await #expect(throws: SendFailed.self) { _ = try await late.value() }
  }

  /// "The first temp GUID is non-existent": a claim nothing will release. The request
  /// waiting on it is refused at the deadline, in the reference's words, rather than left
  /// hanging, and the request after it sends.
  @Test("A retry waiting on a claim nothing releases is refused at the deadline")
  func waitOnALeakedClaimIsRefused() async throws {
    let cache = SendCache(claimLifetime: .milliseconds(150))
    let host = Host(cache)
    let sends = Sends()
    let claim = Self.claim("A5E1-15")
    _ = await cache.admit(claim, answering: String.self)  // never finished or abandoned

    let error = await #expect(throws: BadRequest.self) {
      _ = try await WriteHandlers.claiming(claim, on: host) { await sends.run("twice") }
    }
    #expect(error?.errorMessage == "Message is already queued to be sent (Temp GUID: A5E1-15)!")
    #expect(await sends.count == 0)
    #expect(await cache.waitingCount == 0, "the refused waiter was left behind")

    let next = try await WriteHandlers.claiming(claim, on: host) { await sends.run("sent") }
    #expect(next == "sent")
  }
}
