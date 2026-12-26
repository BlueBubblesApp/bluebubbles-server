//  AttachmentBackendTests
//  An attachment goes the way the client's `method` says.
//
//  The Flutter client sends `method: "apple-script"` for every attachment unless its own
//  "Private API Attachment Send" switch is on, and that switch is off by default. A server
//  that ignored it sent every attachment through the helper whatever the person chose, and
//  nothing failed: the file arrived, by the other route. So each case here asserts WHICH
//  backend was reached, by giving both a recording double that refuses: the AppleScript
//  runner counts its scripts, and the helper counts its single-file sends.

import BBAppleScript
import BBCore
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing
import os

@testable import BBInterfaces

@Suite("Attachment send backend")
struct AttachmentBackendTests {

  private static let chat = "iMessage;-;+12025550143"

  /// Both backends, each recording what reached it and refusing it.
  private struct Backends {
    let runner = RecordingScriptRunner.alwaysFailing(
      .executionFailed(number: -1, message: "recorded"))
    let helperSends = OSAllocatedUnfairLock(initialState: 0)

    /// With no helper the interface holds none, as the server does before one registers.
    func interfaces(helperConnected: Bool) -> MessageInterfaces {
      var helper = FailingPrivateAPI(error: PrivateAPIError.rejectedByMessages(reason: "recorded"))
      let sends = helperSends
      helper.onSendAttachment = { _ in
        sends.withLock { $0 += 1 }
        throw PrivateAPIError.rejectedByMessages(reason: "recorded")
      }
      return MessageInterfaces(
        subscription: .unenforced, chatDatabase: try! InterfaceFixtures.chatDatabase(),
        serializer: InterfaceFixtures.serializer,
        privateAPI: helperConnected ? helper : nil,
        staging: InterfaceFixtures.staging,
        appleScript: AppleScriptMessageSender(runner: runner))
    }

    var scripts: Int { runner.attempts }
    var helperAttachmentSends: Int { helperSends.withLock { $0 } }
  }

  private func send(
    _ request: MessageSender.SendAttachmentRequest, helperConnected: Bool = true
  ) async throws -> (Backends, InterfaceError?) {
    let backends = Backends()
    let error = await #expect(throws: InterfaceError.self) {
      try await backends.interfaces(helperConnected: helperConnected).sender
        .sendAttachment(request)
    }
    return (backends, error)
  }

  private func request(
    forcing backend: MessageSender.SendBackend?, subject: String? = nil
  ) throws -> MessageSender.SendAttachmentRequest {
    MessageSender.SendAttachmentRequest(
      chatGUID: Self.chat, filePath: try InterfaceFixtures.temporaryFile(), subject: subject,
      forcedBackend: backend)
  }

  @Test("apple-script sends through AppleScript although the helper is connected")
  func appleScriptIsObeyed() async throws {
    let (backends, _) = try await send(try request(forcing: .appleScript))
    #expect(backends.scripts == 1)
    #expect(backends.helperAttachmentSends == 0)
  }

  @Test("Without a method the connected helper sends it")
  func noMethodPrefersTheHelper() async throws {
    let (backends, _) = try await send(try request(forcing: nil))
    #expect(backends.helperAttachmentSends == 1)
    #expect(backends.scripts == 0)
  }

  @Test("private-api with no helper is the gate's refusal, never AppleScript")
  func privateAPIWithoutAHelperIsRefused() async throws {
    let (backends, error) = try await send(
      try request(forcing: .privateAPI), helperConnected: false)
    #expect(error == .helperUnavailable(feature: "sending an attachment"))
    #expect(backends.scripts == 0)
  }

  @Test("An association overrides apple-script, as the reference's validator does")
  func associationOverridesTheMethod() async throws {
    // A subject takes the multipart action, which is the helper's: neither recorder sees a
    // single-file send, and AppleScript sees nothing.
    let (backends, error) = try await send(
      try request(forcing: .appleScript, subject: "BB test subject"))
    #expect(backends.scripts == 0)
    #expect(backends.helperAttachmentSends == 0)
    guard case .messagesFailed? = error else {
      Issue.record("expected the helper's refusal, got \(String(describing: error))")
      return
    }
  }

  // MARK: - Reading the body

  @Test(
    "Both attachment routes read method, in every spelling the text send accepts",
    arguments: [
      ("apple-script", MessageSender.SendBackend.appleScript),
      ("AppleScript", .appleScript), ("private-api", .privateAPI), ("privateapi", .privateAPI),
    ])
  func bothRoutesReadMethod(_ method: String, _ expected: MessageSender.SendBackend) throws {
    let body = RequestValues(
      .object(["chatGuid": .string(Self.chat), "method": .string(method)]))
    #expect(
      try MessageSender.SendAttachmentRequest(v1: body, filePath: "/tmp/x").forcedBackend
        == expected)
    #expect(
      try MessageSender.SendAttachmentRequest.chunk(
        v1: body, chatGUID: Self.chat, filePath: "/tmp/x", transferID: "t"
      ).forcedBackend == expected)
  }

  @Test("No method forces nothing, and an unknown one is refused")
  func absentAndUnknownMethods() throws {
    let bare = RequestValues(.object(["chatGuid": .string(Self.chat)]))
    #expect(
      try MessageSender.SendAttachmentRequest(v1: bare, filePath: "/tmp/x").forcedBackend == nil)
    let unknown = RequestValues(
      .object(["chatGuid": .string(Self.chat), "method": .string("carrier-pigeon")]))
    #expect(throws: InterfaceError.invalidRequest("unknown send method `carrier-pigeon`")) {
      try MessageSender.SendAttachmentRequest(v1: unknown, filePath: "/tmp/x")
    }
  }
}
