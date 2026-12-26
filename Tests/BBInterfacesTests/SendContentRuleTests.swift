//  SendContentRuleTests
//  An empty text send is refused by the interface, whoever asks for it.
//
//  The rule (text, or a subject on the Private API) is `SendTextRequest.requireContent()`,
//  and `sendText` applies it first: a rule in the `message/text` handler alone lets the
//  scheduler and Send Later each decide it their own way and the app not at all. These drive
//  `sendText` itself, as a caller with no HTTP in front of it does, over a helper that would
//  refuse anything: a refusal that is not the rule's sentence means the send reached past it.

import BBIMessage
import BBInterfaces
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@Suite("Send content rule")
struct SendContentRuleTests {

  private static let chat = "any;-;someone@example.com"

  private func interface() throws -> MessageInterfaces {
    MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: FailingPrivateAPI(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
      osMajorVersion: 26
    )
  }

  private func refusal(_ request: MessageSender.SendTextRequest) async throws -> String? {
    do {
      _ = try await interface().sender.sendText(request)
      return nil
    } catch InterfaceError.invalidRequest(let detail) {
      return detail
    } catch {
      return "reached past the rule: \(error)"
    }
  }

  @Test("An empty send is refused before any backend is tried")
  func emptyIsRefused() async throws {
    #expect(
      try await refusal(.init(chatGUID: Self.chat, text: ""))
        == "A 'message' is required when sending via AppleScript")
    // Send Later forces the Private API, so it is judged against the Private API's half.
    #expect(
      try await refusal(
        .init(
          chatGUID: Self.chat, text: "", scheduledFor: Date().addingTimeInterval(3600),
          forcedBackend: .privateAPI))
        == "A 'message' or 'subject' is required when sending via the Private API")
    #expect(
      try await refusal(.init(chatGUID: Self.chat, text: "", subject: ""))
        == "A 'message' or 'subject' is required when sending via the Private API")
  }

  /// The half that is easy to lose: a subject carries a send on its own.
  @Test("A subject-only send passes the rule")
  func subjectOnlyPasses() throws {
    try MessageSender.SendTextRequest(chatGUID: Self.chat, text: "", subject: "BB test")
      .requireContent()
  }

  /// A field only the body can see (v1's `attributedBody`, a `ddScan` sent as false)
  /// moves which sentence is used, and nothing else.
  @Test("A Private API field the request cannot carry still picks the Private API's sentence")
  func impliedByTheWire() async throws {
    #expect(
      try await refusal(.init(chatGUID: Self.chat, text: "", impliesPrivateAPI: true))
        == "A 'message' or 'subject' is required when sending via the Private API")
  }
}
