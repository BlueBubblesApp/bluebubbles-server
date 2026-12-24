//  SendFailureTests
//  What a client receives when Messages refuses to send.
//
//  A failed send is HTTP 500 with `error.type = "iMessage Error"`: the response clients
//  depend on most. Neither backend produces it directly: AppleScript throws
//  `MessageSendError` and the helper throws `PrivateAPIError`, and untranslated both reach
//  the renderer's fallback as a generic `Server Error`, indistinguishable from the server
//  itself having broken.
//
//  What these assert is the DOMAIN case (`InterfaceError.messagesFailed`) not the status.
//  The interfaces layer does not speak HTTP, and the mapping is asserted once in
//  `InterfaceErrorHTTPTests` rather than re-derived in every suite.
//
//  Both branches are driven here (AppleScript through a failing `AppleScriptRunning`, the
//  helper through `FailingPrivateAPI`) because the two throw different error types and only
//  one of them is a `LocalizedError`. The translation itself is shared: it lives on
//  `MessagesBackedInterface`, which `ChatInterface` also conforms to. See `ChatFailureTests`
//  for the exhaustive walk over that side.

import BBAppleScript
import BBHTTPAPI
import BBHandlers
import BBInterfaces
import BBPrivateAPIContract
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@Suite("Send failure translation", .removingChatDBCopies)
struct SendFailureTests {

  // MARK: - Harness

  // `FailingScriptRunner` stands in for Messages refusing the script. `scriptFailed` is the
  // realistic case and the one that motivated this: a real response carried
  // `scriptFailed(number: -1728, message: "Messages got an error: …")` as the client-facing
  // string.

  /// A `MessageInterfaces` whose AppleScript backend fails.
  private func interface(failingWith error: any Error) throws -> MessageInterfaces {
    MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: nil,
      staging: InterfaceFixtures.staging,
      appleScript: AppleScriptMessageSender(runner: FailingScriptRunner(error))
    )
  }

  /// The same interface with a helper that refuses, so the OTHER backend can be driven.
  ///
  /// `FailingPrivateAPI` reports itself connected, so `availableBackend()` chooses it and the
  /// send reaches `PrivateAPIError` rather than falling back to AppleScript.
  private func privateAPIInterface() throws -> MessageInterfaces {
    MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: FailingPrivateAPI(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
    )
  }

  private func send(_ interface: MessageInterfaces) async throws -> MessageSender.SendOutcome {
    try await interface.sender.sendText(
      MessageSender.SendTextRequest(
        chatGUID: "iMessage;-;person@example.com",
        text: "hello",
        forcedBackend: .appleScript
      )
    )
  }

  /// Every message operation that reaches Messages, by name, so a failure says which one.
  ///
  /// The same shape as `ChatFailureTests.operations`, and added for the same reason it exists
  /// there: the risk with a translation applied call site by call site is not that the
  /// translation is wrong, it is that one call site was missed. This suite made no
  /// exhaustiveness claim and spot-checked four of the thirteen, so nine could have been
  /// missed with nothing failing. `FailureTranslationCoverageTests` is what found them, and
  /// is what keeps this list honest now.
  private func operations(
    _ message: MessageInterfaces, filePath: String
  ) -> [(String, () async throws -> Void)] {
    // The FIXTURE's own chat and one of its messages. Nine of these resolve the target before
    // they reach Messages, so a GUID naming nothing never gets that far.
    let chat = "iMessage;-;+12025550143"
    let target = MessageEventFixture.incomingGUID
    let scheduled = MessageEventFixture.outgoingGUID
    return [
      ("sendText", { _ = try await message.sender.sendText(.init(chatGUID: chat, text: "hello")) }),
      (
        "sendAttachment",
        { _ = try await message.sender.sendAttachment(.init(chatGUID: chat, filePath: filePath)) }
      ),
      (
        "sendMultipart",
        {
          _ = try await message.sender.sendMultipart(
            .init(chatGUID: chat, parts: [MessagePart(text: "hello")]))
        }
      ),
      (
        "react",
        { _ = try await message.sender.react(chatGUID: chat, targetGUID: target, reaction: "love") }
      ),
      (
        "sendSticker",
        {
          _ = try await message.sender.sendSticker(
            .init(
              chatGUID: chat, filePath: filePath, targetGUID: target))
        }
      ),
      (
        "edit",
        {
          _ = try await message.editor.edit(
            guid: target, partIndex: 0, newText: "new", backwardCompatibilityText: "new")
        }
      ),
      ("unsend", { _ = try await message.editor.unsend(guid: target, partIndex: 0) }),
      ("notify", { _ = try await message.editor.notify(guid: target) }),
      ("embeddedMediaPath", { _ = try await message.editor.embeddedMediaPath(guid: target) }),
      (
        "cancelScheduledMessage",
        {
          try await message.sendLater.cancelScheduledMessage(chatGUID: chat, messageGUID: scheduled)
        }
      ),
      (
        "rescheduleMessage",
        {
          try await message.sendLater.rescheduleMessage(
            chatGUID: chat, messageGUID: scheduled, to: Date().addingTimeInterval(3600))
        }
      ),
      (
        "editScheduledMessage",
        {
          try await message.sendLater.editScheduledMessage(
            chatGUID: chat, messageGUID: scheduled, newText: "new")
        }
      ),
      (
        "sendScheduledMessageNow",
        {
          try await message.sendLater.sendScheduledMessageNow(
            chatGUID: chat, messageGUID: scheduled)
        }
      ),
    ]
  }

  @Test("Every message operation reports a helper refusal as an iMessage error")
  func everyOperationTranslates() async throws {
    // A REAL `chat.db`, not `InterfaceFixtures.chatDatabase()`. Nine of these look the target
    // up before they reach Messages, and against the empty fixture's profile that lookup
    // builds `SELECT  FROM message` — an empty column list, so a `DatabaseError` arrives long
    // before any translation could. The four spot-checks this suite already had were all
    // sends, which is why none of them ever met it. Sequoia's, because the four Send Later
    // operations refuse on a database without the schedule columns before Messages is asked.
    // And a helper that reports every capability resolved, for the release half of the same
    // gate: with no report it answers from the Mac running the tests, and on Sonoma the four
    // refuse before Messages is asked. `SendLaterGateTests` holds the gate to either answer.
    let fixture = try await MessageEventFixture(
      release: .sequoia, scheduled: MessageEventFixture.outgoingGUID)
    var helper = FailingPrivateAPI()
    helper.capabilities = .everyCapabilityResolved
    let message = MessageInterfaces(
      subscription: .unenforced, chatDatabase: fixture.repository,
      serializer: fixture.serializer,
      privateAPI: helper,
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender
    )
    let filePath = try InterfaceFixtures.temporaryFile()

    for (name, operation) in operations(message, filePath: filePath) {
      do {
        try await operation()
        Issue.record("\(name) should have failed")
      } catch let error as InterfaceError {
        #expect(error == .messagesFailed("Messages said no"), "\(name)")
      } catch {
        Issue.record("\(name) threw \(type(of: error)) rather than InterfaceError: \(error)")
      }
    }
  }

  // MARK: - The contract

  @Test("A backend failure comes back as an iMessage error, not a server error")
  func backendFailureIsAnIMessageError() async throws {
    let interface = try interface(
      failingWith: MessageSendError.scriptFailed(
        number: -1728, message: "Messages got an error: Can't get chat id"
      )
    )

    await #expect(throws: InterfaceError.self) { try await send(interface) }

    do {
      _ = try await send(interface)
      Issue.record("the send should have failed")
    } catch let error as InterfaceError {
      // The domain case, not its status. What a client sees is asserted once in
      // `InterfaceErrorHTTPTests` rather than re-derived here.
      #expect(
        error
          == .messagesFailed(
            "Messages refused the request (AppleScript error -1728): "
              + "Messages got an error: Can't get chat id"))
    }
  }

  /// The rendered envelope, not just the thrown type: this is what a client parses.
  @Test("The failure renders as 500 with the iMessage error type on the wire")
  func failureRendersWithTheDocumentedShape() async throws {
    let interface = try interface(failingWith: MessageSendError.messagesNotRunning)

    do {
      _ = try await send(interface)
      Issue.record("the send should have failed")
    } catch {
      let (status, envelope) = ErrorRenderer.render(error, logger: .init(label: "test"))
      #expect(status == 500)
      #expect(envelope.error?.type == .iMessageError)
      // `MessageSendError.messagesNotRunning`'s own sentence, carried through the
      // translation rather than replaced by a generic one.
      #expect(envelope.error?.message == "Messages is not running.")
      // No message was created, so there is nothing to put in `data`, and the key is
      // omitted rather than emitted as null.
      #expect(envelope.data == nil)
    }
  }

  /// The half that must NOT be translated.
  ///
  /// `sendText` rejects a request asking for a reply on the AppleScript backend with a
  /// `BadRequest`, because AppleScript cannot express one. That is the client's mistake and
  /// already has a deliberate status; wrapping it would turn a clear 400 into a 500 and tell
  /// the caller their own request was a server fault.
  @Test("A validation error thrown by the send path keeps its own status")
  func validationErrorsPassThrough() async throws {
    let interface = try interface(failingWith: MessageSendError.messagesNotRunning)

    do {
      _ = try await interface.sender.sendText(
        MessageSender.SendTextRequest(
          chatGUID: "iMessage;-;person@example.com",
          text: "hello",
          replyToGUID: "some-guid",
          forcedBackend: .appleScript
        )
      )
      Issue.record("the send should have been rejected")
    } catch let error as InterfaceError {
      guard case .invalidRequest = error else {
        Issue.record("expected .invalidRequest, got \(error)")
        return
      }
    }
  }

  /// The other error that must survive untranslated: no helper connected.
  ///
  /// `requirePrivateAPI` already throws the canonical `IMessageError` with the feature name
  /// in `data`, and clients match on its message text. Re-wrapping it would drop the `data`
  /// and replace a string some clients compare against.
  @Test("A missing helper keeps the canonical unavailable message and its data")
  func missingHelperKeepsItsPayload() async throws {
    let interface = try interface(failingWith: MessageSendError.messagesNotRunning)

    do {
      _ = try await interface.sender.react(
        chatGUID: "iMessage;-;person@example.com",
        targetGUID: "guid",
        reaction: "love"
      )
      Issue.record("the reaction should have been refused")
    } catch let error as InterfaceError {
      #expect(error == .helperUnavailable(feature: "reactions"))
    }
  }

  /// The other backend, same contract.
  ///
  /// `PrivateAPIError` is a `LocalizedError` but not an `HTTPError`, so before the
  /// translation it rendered as a 500 `Server Error` with a readable message: right words,
  /// wrong type, and the type is what a client branches on.
  @Test("A helper refusal is an iMessage error too, not just an AppleScript one")
  func privateAPIFailureAlsoTranslates() async throws {
    let interface = try privateAPIInterface()

    do {
      _ = try await interface.sender.sendText(
        MessageSender.SendTextRequest(
          chatGUID: "iMessage;-;person@example.com", text: "hello"
        )
      )
      Issue.record("the send should have failed")
    } catch let error as InterfaceError {
      #expect(error == .messagesFailed("Messages said no"))
    }
  }
}
