//  SendReadBackTests
//  A send Messages accepted is never answered as a failure because the row could not be read.
//
//  The read-back after a send is a `chat.db` query, and a query can fail. Propagated, it
//  answers a send that has gone out with a 500, which the client's outgoing handler takes as a
//  failed send and offers to repeat. Driven here end to end through the
//  AppleScript backend with a runner that accepts the script and runs nothing, over an empty
//  database whose profile declares no columns, so every read throws. No Messages, no send: the
//  runner is a stub.
//
//  The same harness holds the other thing an AppleScript send must do before Messages is
//  asked: put an attachment where Messages can read it.

import BBAppleScript
import BBSerialization
import BBTestSupport
import Foundation
import Testing

@testable import BBInterfaces
@testable import BBPrivateAPI

@Suite("Send read-back")
struct SendReadBackTests {

  @Test("A send whose read-back fails answers 200 with the identifiers, not an error")
  func failedReadBackIsNotAFailedSend() async throws {
    let interface = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: nil,
      staging: InterfaceFixtures.staging,
      appleScript: AppleScriptMessageSender(runner: RecordingScriptRunner())
    )

    let outcome = try await interface.sender.sendText(
      MessageSender.SendTextRequest(
        chatGUID: "iMessage;-;someone@example.com", text: "BB test read-back",
        forcedBackend: .appleScript)
    )

    #expect(outcome.message == nil)
    #expect(outcome.chatGUID != nil)
    #expect(!MessageReader.sendFailed(outcome))

    // What `WriteHandlers.sendResult` answers with: no send error on the outcome is a 200, and
    // this is its body, the identifiers the backend reported, which is the timeout's answer.
    let data = interface.reader.serialize(outcome, tempGUID: "temp-1")
    #expect(data["chatGuid"]?.stringValue == outcome.chatGUID)
    #expect(data["tempGuid"]?.stringValue == "temp-1")
    #expect(data["error"] == nil)
  }

  @Test("An AppleScript attachment send hands Messages the staged copy, not the upload")
  func appleScriptAttachmentIsStaged() async throws {
    // Messages is sandboxed. Handed a file from the upload store, it writes the row with
    // error 34 and sends nothing, while the route answers 200: measured against a real send.
    let runner = RecordingScriptRunner()
    let interface = MessageInterfaces(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: nil,
      staging: InterfaceFixtures.staging, appleScript: AppleScriptMessageSender(runner: runner)
    )
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("bb-applescript-staging-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let uploaded = directory.appendingPathComponent("holiday.png")
    try Data("BB test".utf8).write(to: uploaded)

    _ = try await interface.sender.sendAttachment(
      .init(chatGUID: "iMessage;-;someone@example.com", filePath: uploaded.path))

    let handed = try #require(runner.paths.first)
    defer { try? FileManager.default.removeItem(atPath: handed) }
    #expect(handed.hasPrefix(InterfaceFixtures.staging.root + "/"), "sent from \(handed)")
    // The name is what the recipient sees.
    #expect((handed as NSString).lastPathComponent == "holiday.png")
    #expect(FileManager.default.contents(atPath: handed) == Data("BB test".utf8))
  }
}
