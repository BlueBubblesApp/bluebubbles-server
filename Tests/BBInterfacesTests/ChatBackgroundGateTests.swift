//  ChatBackgroundGateTests
//  Conversation backgrounds are Tahoe and newer; the interface says so before the helper is
//  asked.
//
//  UNLIKE `ScreenUnknownSendersGateTests`, the bug here was lateness, not wrongness. The
//  helper already refused below 26: `-refetchLocalTranscriptBackgroundAssetIfNecessary` is
//  absent, the invoke threw, and `translating` turned that into `unavailableOnThisOS`. What
//  the gate changes is WHERE the refusal happens, and that it names macOS Tahoe rather than
//  a private selector the person reading it cannot act on.
//
//  The reads stay ungated on purpose, and that is the part worth pinning: `GET
//  :guid/background` serves bytes already cached on disk, and a release with no backgrounds
//  answering "no background" is a correct answer, not an error.

import BBPrivateAPICatalog
import BBPrivateAPIContract
import BBTestSupport
import Testing

@testable import BBInterfaces

@Suite("Chat background gate")
struct ChatBackgroundGateTests {

  @Test("Sonoma and Sequoia are refused with the sentence, Tahoe passes")
  func gate() throws {
    for refused in [14, 15] {
      #expect(throws: InterfaceError.self) {
        try ChatInterface.checkChatBackgroundsSupported(majorVersion: refused)
      }
    }
    do {
      try ChatInterface.checkChatBackgroundsSupported(majorVersion: 15)
    } catch let error as InterfaceError {
      #expect("\(error)".contains("Conversation backgrounds need"))
      // Names the RELEASE, not the selector: the sentence reaches a user.
      #expect("\(error)".contains("Tahoe"))
      #expect(!"\(error)".contains("refetchLocalTranscriptBackgroundAssetIfNecessary"))
    }
    try ChatInterface.checkChatBackgroundsSupported(majorVersion: 26)
  }

  /// The floor is the catalog's, not a literal, so a corrected catalog corrects the gate.
  /// `CapabilityCatalogTests` checks that floor against `docs/headers/`.
  @Test("The gate reads its floor from the capability, not from a version literal")
  func floorComesFromTheCatalog() throws {
    try ChatInterface.checkChatBackgroundsSupported(
      majorVersion: PrivateAPICapability.chatBackgrounds.minimumMacOS)
    #expect(throws: InterfaceError.self) {
      try ChatInterface.checkChatBackgroundsSupported(
        majorVersion: PrivateAPICapability.chatBackgrounds.minimumMacOS - 1)
    }
  }

  /// Both 26-only chat capabilities now refuse at the same layer, which is the symmetry the
  /// audit was after: neither reaches the helper on a release that cannot serve it.
  @Test("Both 26-only chat capabilities gate at the interface")
  func symmetry() throws {
    for majorVersion in [14, 15] {
      #expect(throws: InterfaceError.self) {
        try ChatInterface.checkChatBackgroundsSupported(majorVersion: majorVersion)
      }
      #expect(throws: InterfaceError.self) {
        try ChatInterface.checkScreenUnknownSendersSupported(majorVersion: majorVersion)
      }
    }
    try ChatInterface.checkChatBackgroundsSupported(majorVersion: 26)
    try ChatInterface.checkScreenUnknownSendersSupported(majorVersion: 26)
  }

  /// Each gate asks the helper it was given before the release number, once that helper has
  /// reported: a release the table permits is refused when the helper found the selector
  /// missing, and one the table forbids is let through to the helper when it found it.
  @Test("The helper's report decides both chat gates through the interface")
  func reportReachesTheGates() async throws {
    let chat = "chat000000000000000001"
    let absent = try Self.chat(osMajorVersion: 26, resolved: false)
    let present = try Self.chat(osMajorVersion: 14, resolved: true)

    // Reported absent on Tahoe: the gate's 400, before the helper is asked.
    #expect(
      await Self.refusal { try await absent.refetchBackground(guid: chat) }
        == .invalidRequest(Self.backgroundsSentence))
    #expect(
      await Self.refusal { _ = try await absent.markSenderKnown(guid: chat, saveInContacts: false) }
        == .invalidRequest(Self.screeningSentence))

    // Reported present on Sonoma: through the gate to the helper, whose refusal is the
    // translated one rather than the gate's.
    #expect(
      await Self.refusal { try await present.refetchBackground(guid: chat) }
        == .messagesFailed("Messages said no"))
    #expect(
      await Self.refusal {
        _ = try await present.markSenderKnown(guid: chat, saveInContacts: false)
      }
        == .messagesFailed("Messages said no"))
  }

  static let backgroundsSentence =
    "Conversation backgrounds need \(PrivateAPICapability.releaseName(26)) or newer"
  static let screeningSentence =
    "Screening unknown senders needs \(PrivateAPICapability.releaseName(26)) or newer"

  private static func chat(osMajorVersion: Int, resolved: Bool) throws -> ChatInterface {
    var helper = FailingPrivateAPI()
    helper.capabilities = HelperCapabilityReport(
      resolved: [.chatBackgrounds: resolved, .screenUnknownSenders: resolved])
    return ChatInterface(
      subscription: .unenforced, chatDatabase: try InterfaceFixtures.chatDatabase(),
      serializer: InterfaceFixtures.serializer,
      privateAPI: helper, appleScript: InterfaceFixtures.noSender,
      osMajorVersion: osMajorVersion)
  }

  private static func refusal(_ operation: () async throws -> Void) async -> InterfaceError? {
    do {
      try await operation()
      return nil
    } catch {
      return error as? InterfaceError
    }
  }
}
