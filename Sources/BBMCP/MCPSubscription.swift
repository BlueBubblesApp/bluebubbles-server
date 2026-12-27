//  MCPSubscription
//  What an assistant is told when a tool needs a paid plan this server does not hold.
//
//  Words only. `SubscriptionGate` decides, in the interface a tool calls, and throws the same
//  `SubscriptionRequired` a REST client reads as a 402.
//
//  **A tool that needs a plan is still listed without one.** Hidden, a model asked for a poll
//  says it cannot make one, or sends a list of choices as text. Listed and refused, it can
//  tell the person what the feature needs. The refusal is written for that: what happened,
//  what the person can do about THIS license state, and not to try again meanwhile.

import BBLicenseModel
import Foundation

package enum MCPSubscription {

  /// The sentence a paid tool's description and its row in `docs/MCP.md` end with.
  static func note(_ feature: PaidFeature) -> String {
    "Needs a BlueBubbles \(feature.minimumTier.displayName) subscription"
  }

  /// The refusal, for a model to pass on.
  static func sentence(for refused: SubscriptionRequired, tool: String) -> String {
    "\(tool) was not run. \(note(refused.feature)), and this server does not have one in "
      + "effect: \(refused.refusal.sentence). Tell the person you are working for. "
      + "\(remedy(refused.refusal)) Do not call this tool again until they say it is sorted "
      + "out, and do not do the same thing another way without asking."
  }

  /// What the person can do, which is not always to buy something: a license that could not be
  /// confirmed belongs to somebody who has already paid.
  private static func remedy(_ refusal: LicenseRefusal) -> String {
    let settings = "Settings, Subscription in the server app"
    return switch refusal {
    case .noLicense, .expired, .insufficientTier:
      "Plans are at \(LicenseLinks.purchase), and a license key goes in \(settings)."
    case .revoked, .machineMismatch, .unverifiable:
      "They can see the details and check again in \(settings)."
    }
  }
}
