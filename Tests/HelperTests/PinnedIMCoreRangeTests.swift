//  PinnedIMCoreRangeTests
//  The release ranges in `PinnedIMCoreNames`, evaluated for releases this Mac does not run.
//
//  `IMCoreSelectorTests` can only measure the release it runs on. These evaluate the table for
//  every supported release instead: what each kind of range answers for 14, 15, 26 and 27,
//  that `.absentBefore` means what the helper's `.expectedBefore` means, that every version
//  ladder keeps a rung on every release, and that the table predicts exactly what the compat
//  kit's Sonoma and Sequoia runs measured. None of it needs the frameworks loaded.
//
//  The helper's side of the same claim is held too. A read that may miss on older releases
//  says `absence: .expectedBefore(macOS: N)`, and that `N` is a claim about one name: it must
//  be the release the pin says the name arrived in, or the helper excuses a miss the pin calls
//  a regression, or records one the pin calls expected. A read of a name that is pinned
//  nowhere fails too, which is how a getter spelled as its property's name (a selector no
//  release has) is caught before it answers false on every call.

import BBTestCore
import Foundation
import Testing

@testable import HelperShared

/// The vocabulary itself, evaluated release by release, and the table against what the
/// compat kit measured in the Sonoma and Sequoia VMs.
@Suite("Pinned IMCore release ranges")
struct PinnedIMCoreRangeTests {

  /// Each ladder keeps a rung on every supported release and on the one running, so the
  /// feature behind it cannot quietly vanish.
  @Test("Every ladder keeps a rung on every release")
  func everyLadderKeepsARung() {
    let running = IMCoreRuntime.runningMajorVersion
    for ladder in PinnedIMCore.ladders {
      #expect(ladder.rungs.count >= 2, "\(ladder.name) is a ladder of one")
      for major in Set([14, 15, 26, 27, running]).sorted() {
        #expect(
          ladder.rungs.contains { $0.expected.includes(macOS: major) },
          """
          \(ladder.name) has no rung on macOS \(major): \
          \(ladder.rungs.map { "\($0) (\($0.expected))" }.joined(separator: ", "))
          """)
      }
    }
  }

  @Test("Each kind of range answers for 14, 15, 26 and 27 as its name says")
  func rangesEvaluate() {
    let majors = [14, 15, 26, 27]
    func on(_ range: ExpectedReleases) -> [Int] { majors.filter { range.includes(macOS: $0) } }
    #expect(on(.everyRelease) == [14, 15, 26, 27])
    #expect(on(.noRelease) == [])
    #expect(on(.absentBefore(macOS: 15)) == [15, 26, 27])
    #expect(on(.absentBefore(macOS: 26)) == [26, 27])
    #expect(on(.absentFrom(macOS: 26)) == [14, 15])
    #expect(on(.absentFrom(macOS: 27)) == [14, 15, 26])
    #expect(on(.only(from: 26, until: 27)) == [26])
  }

  /// `.absentBefore(macOS: N)` means what the helper's `.expectedBefore(macOS: N)` means: a
  /// miss is excused exactly on the releases the range leaves out. Checked against the
  /// helper's own answer on this Mac, the one release it can be asked about.
  @Test("absentBefore agrees with the helper's expectedBefore on this Mac")
  func absentBeforeIsTheHelpersVocabulary() {
    let running = IMCoreRuntime.runningMajorVersion
    for major in [14, 15, 26, 27, running, running + 1] {
      let excused = IMCoreRuntime.Absence.expectedBefore(macOS: major).excusesMissingName
      #expect(excused == !ExpectedReleases.absentBefore(macOS: major).includes(macOS: running))
    }
  }

  /// What the compat kit's native test host found missing, from the HelperTests logs of the
  /// 14.6.1 and 15.6.1 VM runs against the unranged suite. Every other name that suite pinned
  /// was present, and so was `isIncomingTypingMessage`, which it asserted absent.
  private static let measuredAbsent: [Int: Set<String>] = [
    14: [
      "class IMMutedChatList",
      "-[IMChat cachedIsKnownSender]", "-[IMChat inUnknownSendersFilter]",
      "-[IMChat wasDetectedAsSMSSpam]", "-[IMChat reportJunk]", "-[IMChat recoverFromJunkTo:]",
      "-[IMChat markAsKnownAndSaveInContacts:completion:]",
      "-[IMChat refetchLocalTranscriptBackgroundAssetIfNecessary]",
      "-[IMChat transcriptBackgroundGUID]", "-[IMChat transcriptBackgroundPath]",
      "-[IMChat transcriptBackgroundDetails]",
      "-[IMHandleAvailabilityManager fetchUpdatedStatusForHandle:completion:]",
      "-[TUCallCenter dialWithRequest:completionWithError:]",
    ],
    15: [
      "-[IMChat cachedIsKnownSender]", "-[IMChat inUnknownSendersFilter]",
      "-[IMChat reportJunk]", "-[IMChat recoverFromJunkTo:]",
      "-[IMChat markAsKnownAndSaveInContacts:completion:]",
      "-[IMChat refetchLocalTranscriptBackgroundAssetIfNecessary]",
      "-[IMChat transcriptBackgroundGUID]", "-[IMChat transcriptBackgroundPath]",
      "-[IMChat transcriptBackgroundDetails]",
      "-[TUCallCenter dialWithRequest:completionWithError:]",
    ],
  ]

  /// Measured present: the names the unranged suite got wrong in the other direction, and the
  /// two whose presence on 15 is what dates their arrival.
  private static let measuredPresent: [Int: Set<String>] = [
    14: ["-[IMMessageItem isIncomingTypingMessage]"],
    15: [
      "-[IMMessageItem isIncomingTypingMessage]", "class IMMutedChatList",
      "-[IMChat wasDetectedAsSMSSpam]",
    ],
  ]

  /// Pinned after those runs, so no native 14 or 15 host has checked them, present or absent:
  /// the ladder rungs the ranges made pinnable, the two `TUCall` getters the decoder reads, and
  /// the two `IMChat` getters that say what a chat can carry.
  /// Their ranges were read off `docs/headers/`. The next kit run measures them; then they
  /// leave this list.
  private static let pinnedSinceTheMeasurement: Set<String> = [
    "-[IMChat filterCategory]",
    "-[IMChat _messageToReportJunk]",
    "-[IMChat reportJunkToCarrier]",
    "-[IMChat reportJunkToCarrierViaRelay:]",
    "-[IMChat recoverFromJunk]",
    "-[IMHandleAvailabilityManager _fetchUpdatedStatusForHandle:completion:]",
    "-[IMFMFSession session]",
    "-[IMFindMyLocation fmfLocation]",
    "-[TUCallCenter dialWithRequest:completion:]",
    "-[TUCall conversationGroupUUID]",
    "-[TUCall isCallerIDBlocked]",
    "-[IMChat _supportsSendLater]",
    "-[IMChat _supportsPolls]",
  ]

  @Test("On 14 and 15 the table expects exactly what the compat kit measured")
  func tablePredictsTheVMRuns() {
    for (major, measured) in Self.measuredAbsent {
      let absentClasses = Set(
        measured.filter { $0.hasPrefix("class ") }.map { String($0.dropFirst("class ".count)) })
      let predicted = Set(
        PinnedIMCore.all
          .filter { !$0.expected.includes(macOS: major) }
          // A no-release pin was asserted absent by the unranged suite too, so it is no
          // part of what the runs measured as a difference.
          .filter { $0.expected != .noRelease }
          // The unranged suite stopped at a missing class, so its members were not measured
          // one by one; the class being gone is the measurement.
          .filter { $0.kind == .classItself || !absentClasses.contains($0.className) }
          .map(\.description))
      let unexplained = predicted.subtracting(measured).subtracting(
        Self.pinnedSinceTheMeasurement)
      #expect(
        unexplained.isEmpty,
        "the table expects \(unexplained.sorted()) absent on macOS \(major); the run found it")
      let missed = measured.subtracting(predicted)
      #expect(
        missed.isEmpty,
        "the run found \(missed.sorted()) absent on macOS \(major); the table expects it")
    }
    for (major, measured) in Self.measuredPresent {
      let pins = PinnedIMCore.all.filter { measured.contains($0.description) }
      #expect(pins.count == measured.count, "a measured name is no longer pinned")
      for pin in pins {
        #expect(
          pin.expected.includes(macOS: major),
          "the run found \(pin) present on macOS \(major); the table expects it absent")
      }
    }
  }

  // MARK: - The helper's claims

  static let absenceMatchesTheRange = PolicyRule(
    rule:
      "A helper read excused below a release with `absence: .expectedBefore(macOS: N)` names a "
      + "selector pinned in PinnedIMCoreNames as `.absentBefore(macOS: N)`, the same N.",
    fix:
      "Pin the selector with `.absentBefore(macOS: N)` in the list for its area, or correct N "
      + "on whichever side the header dumps disagree with.",
    home:
      "Helper/AGENTS.md, \"A read whose failure is a default goes through an optional read, "
      + "never `try?`\"")

  @Test("Every `expectedBefore` in the helpers is the release its pin arrived in")
  func helperAbsencesMatchThePins() throws {
    let pattern = #/"([A-Za-z_][A-Za-z0-9_:]*)",\s*absence:\s*\.expectedBefore\(macOS:\s*(\d+)\)/#
    var claims: [(file: String, selector: String, major: Int)] = []
    for file in try SourceScanner.swiftFiles(under: "Helper", minimum: 50)
    where file.text.contains("expectedBefore(") {
      for match in file.code.matches(of: pattern) {
        if let major = Int(match.output.2) {
          claims.append((file.path, String(match.output.1), major))
        }
      }
    }
    #expect(!claims.isEmpty, "found no `absence: .expectedBefore(macOS:)` read in Helper/")
    let offenders = claims.compactMap { claim -> String? in
      let pins = PinnedIMCore.all.filter { $0.selector == claim.selector }
      if pins.contains(where: { $0.expected == .absentBefore(macOS: claim.major) }) {
        return nil
      }
      let ranges = pins.map { "\($0): \($0.expected)" }.joined(separator: "; ")
      return "\(claim.file): \(claim.selector) excused before macOS \(claim.major); "
        + (pins.isEmpty ? "not pinned" : "pinned as \(ranges)")
    }
    #expect(offenders.isEmpty, Self.absenceMatchesTheRange.comment(offenders))
  }
}
