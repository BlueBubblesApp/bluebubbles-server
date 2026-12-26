//  MessagesHelperChoiceTests
//  A send and a chat creation choose the Private API only when the MESSAGES helper is there.
//
//  The Messages and FaceTime helpers run in different apps on different sockets, and for as
//  long as one flag answered "is a helper connected" for both, a FaceTime helper on its own
//  made a text send choose the Private API, which then failed with a 500 instead of going
//  through AppleScript. These drive the interface with a helper that is registered for
//  FaceTime only, which is that configuration.

import BBInterfaces
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@Suite("Which helper a Messages operation asks for")
struct MessagesHelperChoiceTests {

  private func helper(connected hosts: Set<HelperHost>) -> FailingPrivateAPI {
    var helper = FailingPrivateAPI()
    helper.connectedHosts = hosts
    return helper
  }

  private func messages(connected hosts: Set<HelperHost>) throws -> MessageInterfaces {
    MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: helper(connected: hosts),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
    )
  }

  @Test("With only the FaceTime helper registered, a send goes through AppleScript")
  func faceTimeAloneSendsThroughAppleScript() async throws {
    #expect(
      try await messages(connected: [HelperHost.faceTime]).sender.availableBackend() == .appleScript
    )
  }

  @Test("With the Messages helper registered, a send goes through the Private API")
  func messagesHelperSendsThroughPrivateAPI() async throws {
    #expect(
      try await messages(connected: [HelperHost.messages]).sender.availableBackend() == .privateAPI)
    #expect(
      try await messages(connected: [HelperHost.messages, HelperHost.faceTime])
        .sender.availableBackend() == .privateAPI)
  }

  /// The AppleScript path creates a chat by sending its first message, so a create with no
  /// message is refused there with a 400, and only there: the Private API needs none. That
  /// refusal is the proof the helper was not chosen. Reaching the helper would have answered
  /// its own failure instead, and reaching AppleScript would have failed the test.
  @Test("With only the FaceTime helper registered, a chat is not created through it")
  func faceTimeAloneDoesNotCreateChats() async throws {
    var helper = helper(connected: [HelperHost.faceTime])
    helper.onCreateChat = { _, _ in
      Issue.record("a chat was created through a helper that is not the Messages one")
      return NewChat(chat: ChatIdentifier("chat000000000000000001"), firstMessage: nil)
    }
    let chats = ChatInterface(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: helper,
      appleScript: InterfaceFixtures.noSender
    )
    do {
      _ = try await chats.create(addresses: ["someone@example.com"], message: nil)
      Issue.record("a create with no message was accepted without the Messages helper")
    } catch InterfaceError.invalidRequest {
      // The AppleScript path's own refusal: the expected outcome.
    }
  }
}
