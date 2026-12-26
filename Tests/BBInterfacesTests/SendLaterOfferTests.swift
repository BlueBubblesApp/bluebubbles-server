//  SendLaterOfferTests
//  Offering Send Later a message: taken, declined, or unaccounted for.
//
//  Declined is what the caller schedules again on, so the tests that matter are the ones where
//  Messages may have the message: those throw, or it would be sent twice.

import BBCore
import BBIMessage
import BBInterfaces
import BBLicenseModel
import BBPersistence
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import GRDB
import Testing

@Suite("Send Later offer", .removingChatDBCopies)
struct SendLaterOfferTests {

  private static let chat = "iMessage;-;+12025550143"
  private static let message = MessageEventFixture.outgoingGUID
  private static let unlicensed = SubscriptionGate(status: { .none })

  private struct Offer {
    let sendLater: SendLaterInterface
    let sender: MessageSender
    let asked: Locked<Int>

    func make(service: String? = "iMessage", in delay: TimeInterval = 3_600) async throws -> String?
    {
      try await sendLater.offer(
        "BB test", toChat: SendLaterOfferTests.chat, service: service,
        at: Date().addingTimeInterval(delay), through: sender)
    }
  }

  /// A helper that takes the message, over a row already in the state Messages leaves it in.
  private func offer(
    state: Int = 2, error: Int = 0, osMajorVersion: Int = 15,
    subscription: SubscriptionGate = .unenforced, failure: PrivateAPIError? = nil
  ) async throws -> Offer {
    let path = try CommittedChatDB.copy(.sequoia)
    try await DatabaseQueue(path: path.path).write { db in
      try db.execute(
        sql: """
          UPDATE message SET schedule_type = 2, schedule_state = ?, error = ? WHERE guid = ?
          """, arguments: [state, error, Self.message])
    }
    let database = try ReadOnlyDatabase(path: path.path)
    let reader = MessageReader(
      chatDatabase: ChatDatabase(
        database: database,
        profile: try await SchemaProfile.detect(in: database, osMajorVersion: osMajorVersion)),
      serializer: MessageSerializer())
    let asked = Locked(0)
    var helper = FailingPrivateAPI()
    helper.onSendMessage = { request in
      asked.withLock { $0 += 1 }
      if let failure { throw failure }
      return SentMessage(guid: MessageGUID(Self.message), chat: request.chat, sentAt: Date())
    }
    return Offer(
      sendLater: SendLaterInterface(
        subscription: subscription, reader: reader, privateAPI: helper,
        osMajorVersion: osMajorVersion, confirmation: .every(.milliseconds(1), attempts: 3)),
      sender: MessageSender(
        subscription: subscription, reader: reader, privateAPI: helper,
        staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
        osMajorVersion: osMajorVersion),
      asked: asked)
  }

  @Test(
    "A message Apple took is Send Later's, and so is one it has not answered for",
    arguments: [1, 2])
  func taken(state: Int) async throws {
    #expect(try await offer(state: state).make() == Self.message)
  }

  @Test("A message Apple refused is declined", arguments: [(4, 0), (2, 22)])
  func refused(state: Int, error: Int) async throws {
    #expect(try await offer(state: state, error: error).make() == nil)
  }

  @Test("What Send Later cannot do is declined before Messages is asked")
  func unavailable() async throws {
    let ready = try await offer()
    #expect(try await ready.make(service: "SMS") == nil)
    #expect(try await ready.make(service: nil) == nil)
    #expect(try await ready.make(in: SendLaterInterface.furthestAhead + 60) == nil)
    let old = try await offer(osMajorVersion: 14)
    #expect(try await old.make() == nil)
    let free = try await offer(subscription: Self.unlicensed)
    #expect(try await free.make() == nil)
    for offer in [ready, old, free] { #expect(offer.asked.value == 0) }
  }

  @Test("A refusal from Messages is declined, and no answer from it is thrown")
  func failures() async throws {
    let refusing = try await offer(failure: .invalidRequest("this chat cannot"))
    #expect(try await refusing.make() == nil)
    let silent = try await offer(failure: .timedOut(method: "send-message"))
    await #expect(throws: InterfaceError.self) { _ = try await silent.make() }
    #expect(silent.asked.value == 1)
  }
}
