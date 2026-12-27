//  RequestedServiceSendTests
//  An AppleScript send to an `SMS;` GUID goes out as SMS or not at all.
//
//  Two halves, and each one alone lets an SMS request out as an iMessage:
//
//  - WHICH SPELLINGS ARE TRIED. The sender walked every prefix spelling, so an `SMS;-;X`
//    send that missed tried `iMessage;-;X` next and sent there.
//  - WHICH SERVICE THE CHAT IS ON. Messages can hold an address's iMessage and SMS
//    conversations as one chat, found under either GUID, so the script checks the chat's
//    account before sending and the sender treats a mismatch as terminal.
//
//  The script's check was measured on macOS 27.0.1 against a real chat, read-only: a chat on
//  iMessage answers `false` for SMS and RCS and `true` for iMessage, and a GUID Messages does
//  not have fails with -1728, which is what moves the sender on to the next spelling. What a
//  Sequoia Messages answers for an `SMS;` GUID whose conversation it has merged is not
//  knowable from this Mac; `docs/SMS_IMESSAGE_SPLIT.md` is how a tester finds out.
//
//  NO REAL ADDRESSES; see CONTRIBUTING.md.

import AppKit
import BBCore
import BBTestSupport
import Foundation
import Testing

@testable import BBAppleScript

@Suite("A requested service is honored on AppleScript sends")
struct RequestedServiceSendTests {

  private static let address = "+12025550143"
  private static let missing = AppleScriptError.executionFailed(number: -1728, message: "no chat")

  /// The chat GUID each call tried, and the service each was told to require.
  private func attempts(_ runner: RecordingScriptRunner) -> [(guid: String, required: String)] {
    runner.arguments.map { arguments in
      guard case .string(let guid) = arguments[0], case .string(let required) = arguments[1]
      else { return ("", "?") }
      return (guid, required)
    }
  }

  @Test("An SMS send tries only the SMS and `any;` spellings, and requires SMS on each")
  func smsIsTriedOnlyAsSMS() async throws {
    let runner = RecordingScriptRunner.alwaysFailing(Self.missing)
    let sender = AppleScriptMessageSender(runner: runner)

    let error = await #expect(throws: MessageSendError.self) {
      try await sender.send(chatGUID: "SMS;-;\(Self.address)", text: "BB test sms")
    }
    #expect(attempts(runner).map(\.guid) == ["SMS;-;\(Self.address)", "any;-;\(Self.address)"])
    #expect(attempts(runner).allSatisfy { $0.required == "SMS" })
    // And the refusal names what was asked for, not a spelling the server picked.
    guard case .chatNotFound(let guid, let attempted)? = error else {
      Issue.record("expected chatNotFound, got \(String(describing: error))")
      return
    }
    #expect(guid == "SMS;-;\(Self.address)")
    #expect(attempted.count == 2)
  }

  @Test("An iMessage send may fall back to SMS and RCS, and requires no service")
  func iMessageMayFallBack() async throws {
    let runner = RecordingScriptRunner.alwaysFailing(Self.missing)
    let sender = AppleScriptMessageSender(runner: runner)

    await #expect(throws: MessageSendError.self) {
      try await sender.send(chatGUID: "iMessage;-;\(Self.address)", text: "BB test fallback")
    }
    #expect(
      attempts(runner).map(\.guid)
        == ["iMessage", "any", "SMS", "RCS"].map {
          "\($0);-;\(Self.address)"
        })
    #expect(attempts(runner).allSatisfy { $0.required.isEmpty })
  }

  @Test("An `any;` send requires no service: it named none")
  func anyRequiresNothing() async throws {
    let runner = RecordingScriptRunner()
    let sender = AppleScriptMessageSender(runner: runner)
    _ = try await sender.send(chatGUID: "any;-;\(Self.address)", text: "BB test any")
    #expect(attempts(runner).map(\.required) == [""])
  }

  @Test("A chat on another service is refused at once, never retried under another spelling")
  func mismatchIsTerminal() async throws {
    let runner = RecordingScriptRunner.alwaysFailing(
      .executionFailed(
        number: MessagesScripts.serviceMismatchError, message: "not on the requested service"))
    let sender = AppleScriptMessageSender(runner: runner)

    await #expect(
      throws: MessageSendError.serviceUnavailable(
        guid: "SMS;-;\(Self.address)", service: .sms)
    ) {
      try await sender.send(chatGUID: "SMS;-;\(Self.address)", text: "BB test mismatch")
    }
    #expect(runner.attempts == 1, "a service mismatch was retried \(runner.attempts) times")
    #expect(
      MessageSendError.serviceUnavailable(guid: "SMS;-;x", service: .sms).code
        == "applescript.service_unavailable")
  }

  @Test("The script checks the chat's account before it sends, against the local dictionary")
  func scriptChecksTheAccount() throws {
    let withRCS = MessagesScripts.source(services: [.iMessage, .sms, .rcs])
    #expect(withRCS.contains("on bbChatIsOnService(targetChat, serviceName)"))
    #expect(withRCS.contains("service type of account of targetChat"))
    #expect(withRCS.contains("if serviceName is \"SMS\" then return chatService is SMS"))
    #expect(withRCS.contains("number \(MessagesScripts.serviceMismatchError)"))
    // The check comes before anything is sent.
    let check = try #require(withRCS.range(of: "bbChatIsOnService(targetChat, requiredService)"))
    let send = try #require(withRCS.range(of: "send messageText to targetChat"))
    #expect(check.lowerBound < send.lowerBound)

    // A dictionary without RCS cannot name it, so an RCS requirement falls to `false`, a
    // refusal, rather than to an iMessage test.
    let withoutRCS = MessagesScripts.source(services: [.iMessage, .sms])
    #expect(!withoutRCS.contains("RCS"))
    #expect(withoutRCS.contains("        return false"))
  }

  /// Compiled, never run: compilation reads Messages' dictionary and sends nothing. A term
  /// the dictionary does not define is a compile failure that takes every handler with it,
  /// which no string assertion above can see.
  @Test("The script compiles against this Mac's Messages dictionary")
  @MainActor
  func scriptCompiles() throws {
    let script = try #require(NSAppleScript(source: MessagesScripts.source()))
    var error: NSDictionary?
    let compiled = script.compileAndReturnError(&error)
    #expect(compiled, "\(String(describing: error))")
  }

  @Test("An address send requesting an unsupported service refuses before invoking AppleScript")
  func addressSendRefusesUnsupportedService() async {
    let runner = RecordingScriptRunner()
    let sender = AppleScriptMessageSender(runner: runner, supportedServices: [.iMessage, .sms])
    await #expect(
      throws: MessageSendError.serviceUnavailable(guid: "RCS;-;\(Self.address)", service: .rcs)
    ) {
      try await sender.send(address: Self.address, service: .rcs, text: "BB test unsupported rcs")
    }
    #expect(runner.attempts == 0)
  }
}
