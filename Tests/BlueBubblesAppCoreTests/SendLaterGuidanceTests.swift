//  SendLaterGuidanceTests
//  The notice on the Scheduled Messages page says the right thing for this Mac.
//
//  Four states, and they are different advice rather than four phrasings: a Mac that cannot
//  run Send Later at all, one whose release should have it but whose Messages the helper
//  found without it, one that could with the Private API on, and one where it should be the
//  first choice. The version floor is the catalog's, not a number typed here, and the macOS
//  half is decided by `CapabilityConditions.assess`, so the helper's report wins over the
//  version table as it does for the capabilities route.

import BBPrivateAPICatalog
import BBPrivateAPIContract
import BlueBubblesAppCore
import Testing

@Suite("Send Later guidance")
struct SendLaterGuidanceTests {

  /// The version table's prediction for `macOSMajor`: no helper report.
  private func guidance(_ macOSMajor: Int, _ presence: PrivateAPIPresence) -> SendLaterGuidance {
    SendLaterGuidance(
      conditions: .versionTable(
        macOSMajor: macOSMajor, privateAPIConnected: presence != .notEnabled),
      privateAPI: presence)
  }

  /// The conditions a running Mac has once the Messages helper has reported on Send Later.
  private func reported(_ resolved: Bool, on macOSMajor: Int) -> CapabilityConditions {
    CapabilityConditions(
      macOSMajor: macOSMajor, connectedHelpers: Set(HelperHost.allCases),
      helperReport: HelperCapabilityReport(resolved: [.sendLater: resolved]))
  }

  @Test("The version floor is the catalog's, not a copy")
  func floorComesFromTheCatalog() {
    #expect(SendLaterGuidance.minimumMacOS == PrivateAPICapability.sendLater.minimumMacOS)
  }

  @Test("A Mac below the floor is told scheduling here is the right tool")
  func olderMacIsUnavailable() {
    let floor = SendLaterGuidance.minimumMacOS
    for presence in [PrivateAPIPresence.notEnabled, .enabledButNotWorking, .connected] {
      let guidance = guidance(floor - 1, presence)
      #expect(guidance == .unavailable(macOSMajor: floor - 1))
      // Named both ways: the release it needs, and the one this Mac has.
      let text = guidance.messages.joined(separator: " ")
      #expect(text.contains(PrivateAPICapability.releaseName(floor)))
      #expect(text.contains(PrivateAPICapability.releaseName(floor - 1)))
      // Nothing to set up: the Private API would not bring Send Later to this Mac.
      #expect(!guidance.offersPrivateAPISetup)
    }
  }

  @Test("At the floor with the Private API off, it names the prerequisite and offers it")
  func needsPrivateAPI() {
    let guidance = guidance(SendLaterGuidance.minimumMacOS, .notEnabled)
    #expect(guidance == .needsPrivateAPI)
    #expect(guidance.offersPrivateAPISetup)
    #expect(guidance.messages.contains { $0.contains("Private API") })
  }

  @Test("With the Private API on, Send Later is recommended and recurrence is called out")
  func recommended() {
    for presence in [PrivateAPIPresence.enabledButNotWorking, .connected] {
      let guidance = guidance(SendLaterGuidance.minimumMacOS + 11, presence)
      #expect(guidance == .recommended)
      #expect(!guidance.offersPrivateAPISetup)
      // The one reason to stay on this page when Send Later is available.
      #expect(guidance.messages.contains { $0.contains("recurring") })
    }
  }

  /// The case the version table cannot see. The release has Send Later, so the table
  /// recommends it; the helper looked in this Mac's Messages and did not find it, so the
  /// route answers `not_resolved_by_helper` and the card says it is missing. The notice has to
  /// agree with them, and must not send anyone to a client that will be refused.
  @Test("The helper reporting Send Later missing, where the table has it, changes the advice")
  func helperReportOverridesTheTable() {
    let release = SendLaterGuidance.minimumMacOS
    #expect(guidance(release, .connected) == .recommended, "the table alone recommends it")

    let missing = SendLaterGuidance(
      conditions: reported(false, on: release), privateAPI: .connected)
    #expect(missing == .notInThisMessages)
    #expect(!missing.offersPrivateAPISetup, "the Private API is on; turning it on fixes nothing")
    let text = missing.messages.joined(separator: " ")
    #expect(!text.localizedCaseInsensitiveContains("subscription"), "nothing to buy fixes it")
    #expect(!text.localizedCaseInsensitiveContains("upgrade"), "the release is new enough")
    #expect(missing.title == guidance(release - 1, .connected).title)

    // And a report that FOUND it agrees with the table.
    let found = SendLaterGuidance(
      conditions: reported(true, on: release), privateAPI: .connected)
    #expect(found == .recommended)
  }

  /// The notice recommends a feature whose routes are `minimumTier: .pro`, on the page for
  /// the free one. Saying nothing about that is how somebody ends up reading a 402 from their
  /// client and deciding that scheduling is broken.
  @Test("Wherever Send Later is offered, the notice says which of the two is paid")
  func namesWhichOneIsPaid() {
    for presence in [PrivateAPIPresence.notEnabled, .enabledButNotWorking, .connected] {
      let guidance = guidance(SendLaterGuidance.minimumMacOS, presence)
      let text = guidance.messages.joined(separator: " ")
      #expect(text.localizedCaseInsensitiveContains("subscription"))
      // And that the FREE one is named as free, in the same breath. "Send Later is part of
      // the subscription" alone reads as though this page were the trial version of it.
      #expect(text.localizedCaseInsensitiveContains("free"))
    }
  }

  /// Nothing to sell somebody whose Mac cannot run it.
  @Test("A Mac below the floor is not told about the subscription")
  func belowTheFloorIsNotSold() {
    let guidance = guidance(SendLaterGuidance.minimumMacOS - 1, .connected)
    #expect(
      !guidance.messages.joined(separator: " ").localizedCaseInsensitiveContains("subscription"))
  }
}
