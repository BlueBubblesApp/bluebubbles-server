//  IMCoreSelectorTests
//  Every private selector the helpers call, held to its release range on the running macOS.
//
//  These are PRIVATE APIs. Apple renames and removes them between releases, and the failure
//  when they do is the worst kind available: `responds(to:)` returns false, the call is
//  skipped, and the feature silently stops working. Nothing crashes and nothing is logged
//  above debug: a user reports "tapbacks stopped working after I updated" months later.
//
//  So the selectors are pinned rather than trusted, each with the releases it is on
//  (`PinnedIMCoreNames.swift`). This suite is the canary for a macOS upgrade: a red test names
//  the exact selector that moved, and whether it left its range or arrived outside it, which
//  is the whole of the diagnosis. Run on each supported release (the compat kit's VMs), the
//  same table is the expectation for every one of them; `PinnedIMCoreRangeTests` evaluates
//  it for the releases this Mac does not run.
//
//  Note what this does NOT claim. A selector existing does not mean calling it does the right
//  thing: only that the call will reach something. Behavior needs a real Messages, and the
//  destructive ones cannot be exercised in a test at all.

import Foundation
import ObjectiveC.runtime
import Testing

@testable import BlueBubblesHelper
@testable import HelperShared

/// The frameworks are not loaded in a test host the way they are inside Messages.app, so
/// they are loaded explicitly, once, and every suite below reads the answer.
enum IMCorePrivateFrameworks {

  static let areLoaded: Bool = {
    for path in [
      "/System/Library/PrivateFrameworks/IMCore.framework/IMCore",
      "/System/Library/PrivateFrameworks/IMSharedUtilities.framework/IMSharedUtilities",
      "/System/Library/PrivateFrameworks/IMFoundation.framework/IMFoundation",
      "/System/Library/PrivateFrameworks/IMDPersistence.framework/IMDPersistence",
      // IDS is a separate framework and IMCore does not pull it in for us.
      "/System/Library/PrivateFrameworks/IDS.framework/IDS",
    ] {
      _ = dlopen(path, RTLD_NOW)
    }
    return NSClassFromString("IMChat") != nil
  }()

  static let findMyIsLoaded: Bool = {
    _ = dlopen(
      "/System/Library/PrivateFrameworks/FindMyLocateObjCWrapper.framework"
        + "/FindMyLocateObjCWrapper",
      RTLD_NOW
    )
    return NSClassFromString("FindMyLocateSession") != nil
  }()

  static let telephonyIsLoaded: Bool = {
    _ = dlopen(
      "/System/Library/PrivateFrameworks/TelephonyUtilities.framework/TelephonyUtilities",
      RTLD_NOW
    )
    return NSClassFromString("TUCallCenter") != nil
  }()
}

/// The loads themselves, asserted rather than assumed.
///
/// A test that opens with a bare `guard … else { return }` on its framework runs to a green
/// tick on a machine where the `dlopen` failed, having checked nothing at all. That is
/// precisely the failure mode these suites exist to catch, wearing their own clothes: a
/// canary that cannot die is not a canary.
///
/// So the gate is a suite-level condition, which the test runner REPORTS as skipped, and
/// each load is a test of its own. A failure rather than a skip because this package is
/// macOS-only and all three frameworks are part of macOS: there is no supported host where
/// those paths are legitimately absent, and if one appears the right answer is to find out
/// why, not to have been quietly passing all along.
@Suite("Private framework availability")
struct PrivateFrameworkAvailabilityTests {

  @Test("IMCore and its siblings load in a test host")
  func imCoreLoads() {
    #expect(
      IMCorePrivateFrameworks.areLoaded,
      "IMCore did not load, so every selector it pins went unchecked on this run")
  }

  @Test("TelephonyUtilities loads in a test host")
  func telephonyLoads() {
    #expect(
      IMCorePrivateFrameworks.telephonyIsLoaded,
      "TelephonyUtilities did not load, so no FaceTime selector was checked on this run")
  }

  @Test("The FindMy wrapper loads in a test host")
  func findMyLoads() {
    #expect(
      IMCorePrivateFrameworks.findMyIsLoaded,
      "FindMyLocateObjCWrapper did not load, so no FindMy selector was checked on this run")
  }
}

@Suite("IMCore selectors", .enabled(if: IMCorePrivateFrameworks.areLoaded))
struct IMCoreSelectorTests {

  /// Each pin, held to its range on the macOS running the tests: present inside it, absent
  /// outside it.
  ///
  /// The release is `IMCoreRuntime.runningMajorVersion`, the one `Absence.expectedBefore`
  /// reads, so a pin and the rung that excuses its absence are measured against the same
  /// number. A name found OUTSIDE its range is as much a finding as one missing inside it: the
  /// range is what the helper's ladder assumes, and a ladder that skips a rung this release
  /// has is reading the older answer for nothing.
  private func expect(_ pins: [PinnedName], sourceLocation: SourceLocation = #_sourceLocation) {
    let major = IMCoreRuntime.runningMajorVersion
    for pin in pins {
      let expected = pin.expected
      let present = Self.isPresent(pin)
      if expected.includes(macOS: major), !present {
        Issue.record(
          "\(pin) is missing on macOS \(major), and its range says \(expected)",
          sourceLocation: sourceLocation)
      } else if !expected.includes(macOS: major), present {
        Issue.record(
          """
          \(pin) is present on macOS \(major), outside its range (\(expected)). The rung that \
          excuses its absence is stale: move the range in PinnedIMCoreNames, and check the \
          helper call site that reads it.
          """,
          sourceLocation: sourceLocation)
      }
    }
  }

  /// Whether the native framework this process loaded has the pin.
  private static func isPresent(_ pin: PinnedName) -> Bool {
    guard let cls = NSClassFromString(pin.className) else { return false }
    switch pin.kind {
    case .classItself:
      return true
    case .instance(let selector):
      return class_getInstanceMethod(cls, NSSelectorFromString(selector)) != nil
    case .classMethod(let selector):
      return (cls as AnyObject).responds(to: NSSelectorFromString(selector))
    }
  }

  // MARK: - Chat controls

  @Test("Mute selectors are present where their range says")
  func muteSelectors() { expect(PinnedIMCore.mute) }

  @Test("Transcript background selectors are present where their range says")
  func transcriptBackgroundSelectors() { expect(PinnedIMCore.backgrounds) }

  @Test("Filtering and spam selectors are present where their range says")
  func filteringSelectors() { expect(PinnedIMCore.filtering) }

  /// Destructive, and therefore never called from a test: only pinned.
  @Test("Clear history selector is present")
  func clearHistorySelector() { expect(PinnedIMCore.clearHistory) }

  @Test("IMChat still has the selectors the helper sends through")
  func imChat() { expect(PinnedIMCore.chat) }

  @Test("IMChatRegistry still resolves and creates chats")
  func imChatRegistry() { expect(PinnedIMCore.chatRegistry) }

  @Test("Message history loading is still available")
  func imChatHistoryController() { expect(PinnedIMCore.history) }

  @Test("File transfer registration is still available")
  func imFileTransferCenter() { expect(PinnedIMCore.fileTransfers) }

  @Test("The asynchronous IDS and Focus queries are still available")
  func asynchronousQueries() {
    expect(PinnedIMCore.queries)
    // The IDS ladder's first rung is the forced refresh, present on every dumped release, and
    // no rung is a cache read: `currentIDStatusForDestinations:…` on the query controller
    // reads 0 (unknown) until something asks, which made every real iMessage address come
    // back unavailable.
    #expect(
      IMCoreQueries.idsStatusSelectors.first
        == "forceRefreshIDStatusForDestinations:service:listenerID:queue:completionBlock:",
      "the IDS status ladder must try the forced refresh first"
    )
    #expect(
      !IMCoreQueries.idsStatusSelectors.contains { $0.hasPrefix("currentIDStatus") },
      "`currentIDStatusForDestinations:…` reads IDS's cache and is not an availability query"
    )
  }

  @Test("Nickname sharing is asked of the controller, not the chat")
  func nicknameSelectorsAreOnTheController() { expect(PinnedIMCore.nicknameOffer) }

  @Test("The active alias is the account display name")
  func aliasSelector() { expect(PinnedIMCore.alias) }

  @Test("Account and handle lookups are still available")
  func accountsAndHandles() { expect(PinnedIMCore.accounts) }

  @Test("Pinning is still available")
  func pinning() { expect(PinnedIMCore.pinning) }

  @Test("Message parts are still reachable the way retraction expects")
  func messageParts() { expect(PinnedIMCore.messageParts) }

  @Test("Attachment preparation is still available")
  func attachmentPreparation() { expect(PinnedIMCore.attachmentPreparation) }

  @Test("Typing is read with selectors that exist where their range says")
  func typingPredicates() { expect(PinnedIMCore.typing) }

  @Test("Nickname sharing is still available, and the two-argument spellings are not")
  func nicknames() { expect(PinnedIMCore.nicknames) }

  /// The gap this suite cannot close, stated rather than left implicit.
  ///
  /// The send, edit, retract and delete paths now go through ChatKit: `CKConversation`,
  /// `CKComposition`, `CKMediaObjectManager`, `CKChatController`, and those classes live
  /// in Messages.app's own binary, not in a framework a test host can `dlopen`. So the
  /// selectors this port depends on MOST are exactly the ones nothing here can verify.
  ///
  /// They are checked at runtime instead: every ChatKit call goes through
  /// `IMCoreRuntime.invoke`, which refuses a selector the target does not respond to
  /// rather than corrupting a call frame. That turns a moved selector into a reported
  /// error instead of a crash, but it does not turn it into a test failure, and only
  /// running inside Messages will.
  @Test("ChatKit classes are absent from a test host, as expected")
  func chatKitIsUnverifiable() {
    for name in ["CKConversation", "CKComposition", "CKMediaObjectManager"] {
      let message: Comment = """
        \(name) is loadable here. If ChatKit became reachable outside Messages, \
        the send path could finally be selector-tested.
        """
      #expect(NSClassFromString(name) == nil, message)
    }
  }

  // MARK: - Find My
  //
  // FindMy's ObjC wrapper is loaded ON DEMAND by IMCore itself, so a plain dlopen of IMCore
  // does not bring it in. Loaded explicitly for the same reason the others are.

  /// A rename here is the single point at which all of FindMy stops working.
  @Test("IMFMFSession still has the selectors FindMyBridge calls")
  func imFMFSession() { expect(PinnedIMCore.findMySession) }

  @Test("The IMFindMy wrapper types still expose what the bridge reads")
  func imFindMyTypes() { expect(PinnedIMCore.findMyTypes) }

  @Test(
    "FindMyLocateSession still has the refresh and invite selectors",
    .enabled(if: IMCorePrivateFrameworks.findMyIsLoaded))
  func findMyLocateSession() { expect(PinnedIMCore.findMyLocate) }

  /// The classes the SHIPPING Objective-C helper uses, asserted absent from this process.
  ///
  /// Not a release range: `FMFSessionDataManager` is in every dump, whose Find My group loads
  /// FMF explicitly, and the shipping helper reaches FindMy through it, which a process that
  /// does not load FMF never sees. A probe that looks for it from inside Messages
  /// concludes FindMy is unreachable; it is the CLASS that is out of reach, not the capability.
  /// If this ever starts failing, the framework is loaded alongside IMCore and
  /// `FindMyBridge`'s fallback is live code again rather than insurance.
  @Test("The legacy FindMy classes really are absent")
  func legacyFindMyClassesAreGone() {
    #expect(
      NSClassFromString("FMFSessionDataManager") == nil,
      "FMFSessionDataManager is back; the legacy FindMy path may be live again"
    )
  }

  /// The port deliberately does NOT implement these, and reports `unavailableOnThisOS`: a
  /// different claim from "not written yet", so if IMCore ever brings their framework in,
  /// this test failing is the signal to revisit. FindMy lives in its own app and its own
  /// frameworks, which Messages never loads: an injected helper cannot reach what its host
  /// did not link.
  @Test("The classes behind the unavailable methods are still absent")
  func deliberatelyUnavailable() {
    for name in ["FMFSession", "FMFSessionDataManager", "FMFLocationManager"] {
      #expect(
        NSClassFromString(name) == nil,
        "\(name) is now present; refreshFindMyFriends could be ported"
      )
    }
  }

  // MARK: - FaceTime (TelephonyUtilities)
  //
  // These live in FaceTime.app, not Messages, but the selectors are pinned the same way:
  // a rename in a macOS update is the single point at which a FaceTime flow stops working,
  // and a red test names it. TelephonyUtilities loads in a test host fine.

  @Test(
    "TUConversationManagerXPCClient still has the link and member selectors",
    .enabled(if: IMCorePrivateFrameworks.telephonyIsLoaded))
  func conversationClientSelectors() { expect(PinnedIMCore.conversationClient) }

  @Test(
    "TUCallCenter still has the call-control selectors",
    .enabled(if: IMCorePrivateFrameworks.telephonyIsLoaded))
  func callCenterSelectors() { expect(PinnedIMCore.callCenter) }

  @Test(
    "The FaceTime value types still expose what the bridge reads",
    .enabled(if: IMCorePrivateFrameworks.telephonyIsLoaded))
  func faceTimeValueTypes() { expect(PinnedIMCore.faceTimeValues) }

  /// The class the ObjC FaceTime helper's ktool header names but that is gone here: the
  /// same drift the runtime dump exists to surface. If this starts failing, the header was
  /// right after all and the port's rename can be revisited. Neither class is in `hosts.conf`,
  /// so no dump dates them, and they stay outside the release table.
  @Test(
    "The renamed/removed FaceTime classes really are absent",
    .enabled(if: IMCorePrivateFrameworks.telephonyIsLoaded))
  func removedFaceTimeClassesAreGone() {
    #expect(
      NSClassFromString("TUConversationJoinRequest") == nil,
      "TUConversationJoinRequest is back; it was renamed TUJoinConversationRequest")
    #expect(NSClassFromString("CSDConversationManager") == nil)
  }
}

/// `FMLLocation.timestamp` is a bare `double` with no declared unit, and Apple has three
/// plausible ones. Reading it wrong does not fail: it produces a timestamp off by a factor
/// of a thousand or by thirty-one years, which reaches a user as "last seen in 1970".
///
/// Pinned here because the ranges are the whole of the decision, and they are the sort of
/// thing that gets "simplified" by someone who assumes milliseconds.
@Suite("FindMy timestamps")
@MainActor
struct FindMyTimestampTests {

  @Test("Milliseconds since the epoch")
  func milliseconds() {
    // 2023-11-14T22:13:20Z, the shape FindMy's service and its on-disk caches use.
    let date = FindMyBridge.date(fromRaw: 1_700_000_000_000)
    #expect(date == Date(timeIntervalSince1970: 1_700_000_000))
  }

  @Test("Seconds since the epoch")
  func seconds() {
    #expect(
      FindMyBridge.date(fromRaw: 1_700_000_000)
        == Date(timeIntervalSince1970: 1_700_000_000))
  }

  /// Below 1e9 as a Unix timestamp would be 2001 or earlier, which predates the service,
  /// so the only reading that makes sense is `CFAbsoluteTime`.
  @Test("Seconds since 2001 are not read as 1994")
  func coreFoundationEpoch() {
    let date = try! #require(FindMyBridge.date(fromRaw: 750_000_000))
    #expect(date == Date(timeIntervalSinceReferenceDate: 750_000_000))
    // The failure this exists to prevent.
    #expect(Calendar(identifier: .gregorian).component(.year, from: date) > 2020)
  }

  @Test("Absent is absent, not 1970")
  func zeroIsNoTimestamp() {
    #expect(FindMyBridge.date(fromRaw: 0) == nil)
    #expect(FindMyBridge.date(fromRaw: -1) == nil)
  }
}
