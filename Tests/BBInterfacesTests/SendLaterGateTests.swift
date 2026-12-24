//  SendLaterGateTests
//  Every Send Later operation refuses on a Mac that cannot schedule, with the same sentence.
//
//  One gate, not a version check here and a schema check there: an operation the gate misses
//  goes on to the helper and fails with whatever IMCore says about a selector it does not
//  have. Each operation here is driven on Sonoma against a helper that would refuse
//  anything, so a refusal that is not the gate's sentence means the operation reached past it.

import BBIMessage
import BBInterfaces
import BBPrivateAPIContract
import BBTestSupport
import Foundation
import Testing

@Suite("Send Later gate")
struct SendLaterGateTests {

  private static let sentence = "Send Later is only supported on macOS Sequoia (15) and newer"

  /// A database whose profile declares the schedule columns, so only the OS half can refuse.
  private func interface(
    osMajorVersion: Int, reported: HelperCapabilityReport? = nil
  ) throws -> MessageInterfaces {
    let profile = SchemaProfile(
      tables: ["message"], messageColumns: ["schedule_type", "schedule_state"],
      chatColumns: [], handleColumns: [], attachmentColumns: [], dateUnit: .nanoseconds)
    return MessageInterfaces(
      subscription: .unenforced,
      chatDatabase: ChatDatabase(
        database: try InterfaceFixtures.emptyDatabase(), profile: profile),
      serializer: InterfaceFixtures.serializer,
      privateAPI: {
        var helper = FailingPrivateAPI()
        helper.capabilities = reported
        return helper
      }(),
      staging: InterfaceFixtures.staging, appleScript: InterfaceFixtures.noSender,
      osMajorVersion: osMajorVersion
    )
  }

  /// The interface asks the helper it was given, not the release number, once that helper
  /// has said: a Sequoia whose Messages lacks the class is refused, and a report that it is
  /// there lets the operation by.
  @Test("The helper's report reaches the gate through the interface")
  func reportReachesTheGate() async throws {
    let absent = try interface(
      osMajorVersion: 26, reported: HelperCapabilityReport(resolved: [.sendLater: false]))
    let refused = await refusal { try await absent.sendLater.requireSendLaterSupported() }
    #expect(refused == Self.sentence)

    let present = try interface(
      osMajorVersion: 26, reported: HelperCapabilityReport(resolved: [.sendLater: true]))
    try await present.sendLater.requireSendLaterSupported()
  }

  private func refusal(_ operation: () async throws -> Void) async -> String? {
    do {
      try await operation()
      return nil
    } catch InterfaceError.invalidRequest(let detail) {
      return detail
    } catch {
      return "\(error)"
    }
  }

  @Test("Cancel, edit, send-now, reschedule, send and list all refuse on Sonoma")
  func everyOperationIsGated() async throws {
    let interface = try interface(osMajorVersion: 14)
    let chat = "iMessage;-;someone@example.com"
    let guid = "11111111-0000-0000-0000-000000000007"
    let later = Date().addingTimeInterval(3600)

    let refusals: [(String, String?)] = [
      (
        "cancel",
        await refusal {
          try await interface.sendLater.cancelScheduledMessage(chatGUID: chat, messageGUID: guid)
        }
      ),
      (
        "edit",
        await refusal {
          try await interface.sendLater.editScheduledMessage(
            chatGUID: chat, messageGUID: guid, newText: "BB test edit")
        }
      ),
      (
        "send-now",
        await refusal {
          try await interface.sendLater.sendScheduledMessageNow(chatGUID: chat, messageGUID: guid)
        }
      ),
      (
        "reschedule",
        await refusal {
          try await interface.sendLater.rescheduleMessage(
            chatGUID: chat, messageGUID: guid, to: later)
        }
      ),
      (
        "send",
        await refusal {
          _ = try await interface.sender.sendText(
            MessageSender.SendTextRequest(
              chatGUID: chat, text: "BB test send later", scheduledFor: later,
              forcedBackend: .privateAPI))
        }
      ),
      ("list", await refusal { _ = try await interface.sendLater.pendingScheduledMessages() }),
    ]
    for (operation, refusal) in refusals {
      #expect(refusal == Self.sentence, "\(operation) answered \(refusal ?? "nothing")")
    }
  }

  @Test("On Sequoia the gate lets the operation through to whatever comes next")
  func sequoiaPasses() async throws {
    let interface = try interface(osMajorVersion: 15)
    try await interface.sendLater.requireSendLaterSupported()
    // Past the gate, the operation reaches the message lookup, which this empty database
    // cannot answer: anything but the gate's sentence proves the gate let it by.
    let refused = await refusal {
      try await interface.sendLater.cancelScheduledMessage(
        chatGUID: "iMessage;-;someone@example.com",
        messageGUID: "11111111-0000-0000-0000-000000000007")
    }
    #expect(refused != Self.sentence)
  }
}
