//  ActionBudgetTests
//  Each helper action is waited for as long as its own budget says, and no longer.
//
//  One shared two-minute deadline held a cheap read, and every poll of the FaceTime hand-off,
//  for as long as a send may genuinely need whenever the helper's main thread was blocked.
//  The budget is declared beside each action (`HelperActionBudget`); these assert the client
//  actually uses it, through the typed transport overloads every call goes through.

import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Testing

@Suite("Helper action budgets")
struct ActionBudgetTests {

  @Test("Reads are short, waits on Apple's daemons longer, changes longest")
  func tiersAreOrdered() {
    #expect(HelperActionBudget.read.duration < HelperActionBudget.query.duration)
    #expect(HelperActionBudget.query.duration < HelperActionBudget.change.duration)
  }

  /// The helper bounds each completion it waits on at twenty seconds and a query path waits
  /// on at most a few of them, so a query budget shorter than two of those cuts off an answer
  /// the helper is about to give.
  @Test("A query outlasts the helper's own bounded waits")
  func queryOutlastsTheHelper() {
    #expect(HelperActionBudget.query.duration >= .seconds(40))
  }

  @Test("A send is never cut short, because a retried send is a duplicate")
  func sendsAreLong() {
    let sends: [any HelperRequest.Type] = [
      MessagesHelper.SendMessage.self, MessagesHelper.SendAttachment.self,
      MessagesHelper.SendMultipart.self, MessagesHelper.SendReaction.self,
      MessagesHelper.SendSticker.self, MessagesHelper.SendAppMessage.self,
      MessagesHelper.CreateChat.self, MessagesHelper.CreatePoll.self,
      FaceTimeHelper.DialFaceTime.self,
    ]
    for send in sends {
      #expect(send.budget == .change, "\(send) is not budgeted as a change")
    }
  }

  @Test("The client waits a read's budget for a read, and a send's for a send")
  func clientUsesTheBudget() async throws {
    let chat = ChatIdentifier("chat000000000000000001")
    let transport = StubHelperTransport(replies: [
      MessagesHelperAction.getChatMute.rawValue: .object([
        "isMuted": .bool(false), "isIndefinite": .bool(false),
      ]),
      MessagesHelperAction.sendMessage.rawValue: SentMessage(
        guid: MessageGUID("guid-1"), chat: chat, sentAt: Date(wireMilliseconds: 0)
      ).wire.json,
    ])
    let client = PrivateAPIClient(transport: transport)

    _ = try await client.muteState(chat: chat)
    _ = try await client.sendMessage(SendMessageRequest(chat: chat, text: "BB test"))

    #expect(
      await transport.timeouts == [
        HelperActionBudget.read.duration, HelperActionBudget.change.duration,
      ])
  }

  /// The hand-off polls this every few seconds; under the shared deadline a blocked FaceTime
  /// helper held each poll for two minutes.
  @Test("A polled FaceTime status read is not budgeted as a change")
  func faceTimeStatusIsAQuery() async throws {
    let transport = StubHelperTransport(replies: [
      FaceTimeHelperAction.faceTimeCallStatus.rawValue: .object(["callStatus": .number(1)])
    ])
    let client = PrivateAPIClient(transport: transport)

    _ = try await client.faceTimeCallStatus(callUUID: "00000000-0000-0000-0000-000000000001")

    #expect(await transport.timeouts == [HelperActionBudget.query.duration])
  }

  /// A request's type names its helper, so no call site does.
  @Test("Each request is sent to the helper its type names")
  func requestsAreTargeted() async throws {
    let transport = StubHelperTransport(replies: [
      FaceTimeHelperAction.faceTimeCallStatus.rawValue: .object(["callStatus": .number(1)])
    ])
    let client = PrivateAPIClient(transport: transport)
    try await client.startTyping(chat: ChatIdentifier("chat000000000000000001"))
    _ = try await client.faceTimeCallStatus(callUUID: "00000000-0000-0000-0000-000000000001")
    #expect(await transport.targets == [HelperHost.messages, HelperHost.faceTime])
  }
}
