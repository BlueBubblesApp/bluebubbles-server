//  PrivateAPICapability
//  What the Private API can do on a given macOS, declared once.
//
//  THE PROBLEM THIS SOLVES is not "the UI needs a list". It is that the same fact ("emoji
//  reactions need macOS 15") would otherwise be written in three places that can disagree:
//  a hardcoded `>= 15` in a gate, a sentence in `docs/MACOS_COMPATIBILITY.md`, and whatever
//  a screen says. Adding a feature would mean remembering all three, and nothing would fail
//  when somebody did not.
//
//  So a capability is declared HERE, and everything else derives:
//
//     the gate      `PrivateAPICapability.polls.isAvailable(onMajorVersion:reported:)`, at
//                   the interface: the helper's report when it has one, this version
//                   otherwise; no version literal at the call site
//     the UI        enumerates `.all`; a new entry appears with no view edited
//     the docs      the drift test below checks this file against docs/headers/
//
//  **Declaring a minimum does not create the gate.** Nothing links the two, and the drift
//  test checks the declaration against the dumps, not the call sites against the
//  declaration: `screenUnknownSenders` carried `minimumMacOS: 26` that no code read, so
//  `POST /chat/:guid/known` answered 200 and did nothing on macOS 14 and 15. When you add a
//  capability, write the guard as well, and put it at the INTERFACE rather than in the
//  helper: a helper-side failure is reported after the request has been accepted.
//
//  `evidence` is what makes the last one possible, and it is the part worth understanding.
//  Every capability names the class or selector that actually decides it, so a test can read
//  the runtime header dumps for each supported release and assert that `minimumMacOS` is the
//  oldest release where that evidence is present. **The catalog cannot drift from the
//  measurements**, because the measurements are what verify it. A capability whose minimum
//  is wrong fails a test rather than shipping a screen that lies.
//
//  Adding one is two lines here and nothing anywhere else. A capability whose evidence the
//  Messages helper can check in its own process takes that evidence from the contract's
//  `HelperCapability`, so the helper and this file spell it once, and the helper's report of
//  what resolved (`HelperCapabilityReport`) is what the gate reads first; see
//  `isAvailable(onMajorVersion:reported:)`.
//
//  See `docs/MACOS_COMPATIBILITY.md`, which this file is the executable half of.

import BBLicenseModel
import BBPrivateAPIContract
import Foundation

/// One thing a user can or cannot do, and the macOS that decides it.
package struct PrivateAPICapability: Identifiable, Sendable, Hashable {
  /// Stable and wire-safe. Used by the API and by tests; renaming one is a breaking change
  /// in the same way a `HandlerID` string is.
  package let id: String
  /// What to call it on screen. Sentence case, no trailing period; it is a title.
  package let title: String
  /// One line, written for somebody deciding whether to upgrade macOS.
  package let summary: String
  /// The oldest macOS major version that has it. `14` means "every release we support".
  package let minimumMacOS: Int
  /// What a header dump must show for `minimumMacOS` to be true. See the drift test.
  package let evidence: CapabilityEvidence
  /// The heading it sits under on screen.
  package let category: Category
  /// The helper actions this capability covers.
  ///
  /// The real enum cases, not strings, so renaming one is a compile error here rather than a
  /// catalog entry that quietly stops matching. This is what makes the catalog answerable to
  /// the Private API's actual surface: a test walks every action and fails unless it is
  /// claimed by a capability or explicitly declared not user-facing. Adding an action
  /// without deciding which it is does not compile-and-ship; it fails.
  package let messagesActions: [MessagesHelperAction]
  package let faceTimeActions: [FaceTimeHelperAction]
  /// The subscription tier this capability's ROUTES require, or `nil` for free surface.
  ///
  /// A SECOND, INDEPENDENT AXIS from `minimumMacOS`, and conflating them would mislead in
  /// both directions: an old Mac cannot buy its way to a capability Apple does not ship, and
  /// a subscription does not appear when macOS is upgraded. A capability can need both, one,
  /// or neither, so the features card answers them separately.
  ///
  /// Mirrors the route table rather than restating it: every capability marked here is served
  /// by a group that declares the same floor, and `SubscriptionCatalogTests` fails if the two
  /// disagree. Nothing in the v1 surface carries one, and nothing ever will.
  package let minimumTier: SubscriptionTier?

  package enum Category: String, Sendable, CaseIterable, Comparable {
    case messages = "Messages"
    case reactions = "Reactions & stickers"
    case organizing = "Managing conversations"
    case faceTime = "FaceTime"
    case findMy = "Find My"

    /// Declaration order, which is the display order. `allCases` is the single statement of
    /// it, so a new category appears on screen where it is declared rather than wherever
    /// alphabetizing happens to put it.
    package static func < (a: Self, b: Self) -> Bool {
      let order = Self.allCases
      return order.firstIndex(of: a)! < order.firstIndex(of: b)!
    }
  }

  package init(
    id: String, title: String, summary: String, minimumMacOS: Int,
    evidence: CapabilityEvidence, category: Category,
    messagesActions: [MessagesHelperAction] = [],
    faceTimeActions: [FaceTimeHelperAction] = [],
    minimumTier: SubscriptionTier? = nil
  ) {
    self.id = id
    self.title = title
    self.summary = summary
    self.minimumMacOS = minimumMacOS
    self.evidence = evidence
    self.category = category
    self.messagesActions = messagesActions
    self.faceTimeActions = faceTimeActions
    self.minimumTier = minimumTier
  }

  /// The contract's name for this capability, when the Messages helper checks it.
  package var helperFact: HelperCapability? { HelperCapability(rawValue: id) }

  /// Whether this capability can be used here: what the helper REPORTED it found, when it
  /// reported, and this entry's version table otherwise.
  ///
  /// The report wins because it is a measurement of the running Messages rather than a
  /// prediction from the release number: a selector Apple removes within a major version
  /// is refused here instead of reaching the helper and failing there. The table is the
  /// fallback for a read that needs no helper (a poll is assembled from chat.db) or a
  /// moment before one has registered.
  package func isAvailable(onMajorVersion majorVersion: Int, reported: Bool?) -> Bool {
    reported ?? (majorVersion >= minimumMacOS)
  }
}
