//  CreateChatWireTests
//  What a create-chat reply names, as the server reads it.
//
//  The helper answers with the CHAT's GUID and, when it sent one, the first message's. The
//  server once read the answer as a message GUID and waited thirty seconds for a row that
//  never comes, failing every Private API create after Messages had already sent.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import BBPrivateAPI
import BBPrivateAPIContract
import Foundation
import Testing

@Suite("Create chat on the wire")
struct CreateChatWireTests {

  private static let chat = "any;+;chat000000000000000001"
  private static let message = "11111111-0000-0000-0000-000000000007"

  @Test("The chat and the first message are read from their own fields")
  func readsBothIdentifiers() async throws {
    let transport = StubHelperTransport(replies: [
      MessagesHelperAction.createChat.rawValue: .object([
        "chatGuid": .string(Self.chat), "messageGuid": .string(Self.message),
      ])
    ])
    let created = try await PrivateAPIClient(transport: transport).createChat(
      addresses: ["someone@example.com"], service: "iMessage", message: "BB test")
    #expect(
      created == NewChat(chat: ChatIdentifier(Self.chat), firstMessage: MessageGUID(Self.message)))
  }

  @Test("A create that sent nothing names no message")
  func noFirstMessage() async throws {
    let transport = StubHelperTransport(replies: [
      MessagesHelperAction.createChat.rawValue: .object(["chatGuid": .string(Self.chat)])
    ])
    let created = try await PrivateAPIClient(transport: transport).createChat(
      addresses: ["someone@example.com"], service: "iMessage", message: nil)
    #expect(created == NewChat(chat: ChatIdentifier(Self.chat), firstMessage: nil))
  }

  /// The chat may exist by the time a reply arrives without it, so the failure is a helper
  /// that does not match, never a refusal by Messages that invites creating it again. A
  /// bare `identifier` is no longer read as the chat: every helper the server registers
  /// answers under `chatGuid`.
  @Test(
    "A reply with no chat GUID is a protocol mismatch, not a refusal",
    arguments: ["messageGuid", "identifier"])
  func refusesMissingChat(_ key: String) async throws {
    let transport = StubHelperTransport(replies: [
      MessagesHelperAction.createChat.rawValue: .object([key: .string(Self.message)])
    ])
    await #expect(
      throws: PrivateAPIError.protocolMismatch("the create-chat reply has no 'chatGuid'")
    ) {
      _ = try await PrivateAPIClient(transport: transport).createChat(
        addresses: ["someone@example.com"], service: "iMessage", message: "BB test")
    }
  }
}
