//  SubscriptionGate
//  The one place a paid feature is allowed or refused.
//
//  The interfaces ask it, because every way into the server reaches a feature through them: a
//  route, an MCP tool, the app. Asked only at an entrance, a new entrance gives the feature
//  away until somebody remembers to ask there too. So an interface that performs a paid feature
//  takes a gate in its initializer, with no default, and one built without a decision about
//  payment does not compile.
//
//  **A refusal is one error, `SubscriptionRequired`, wherever it was thrown.** An entrance
//  writes the words its reader needs (a 402 for a client, a sentence to pass on for an
//  assistant) and never decides anything.
//
//  An entrance may ask EARLY, with the same gate, when the order of refusals matters: the HTTP
//  stage does so before a body is read, and the MCP endpoint before a send is counted. That is
//  a courtesy. Leaving it out changes when a caller is refused, not whether.
//
//  See `docs/LICENSING.md`.

import BBCore
import Foundation

package struct SubscriptionGate: Sendable {

  private let current: (@Sendable () async -> LicenseStatus)?

  /// - Parameter status: asked per call, never kept: a license is entered, lapses and is
  ///   renewed while the server runs. An in-memory read, so asking costs no I/O.
  package init(status: @escaping @Sendable () async -> LicenseStatus) {
    self.current = status
  }

  private init() { self.current = nil }

  /// Allows everything, for a build that cannot verify a license: nobody could satisfy a gate
  /// there, so there is none.
  package static let unenforced = SubscriptionGate()

  /// The license, or nil when nothing is enforced.
  package func status() async -> LicenseStatus? { await current?() }

  /// Returns when `feature` may be used. A nil feature is free and always may.
  ///
  /// - Throws: `SubscriptionRequired`.
  package func require(_ feature: PaidFeature?) async throws {
    guard let feature, let status = await status(),
      let refusal = status.refusal(forRequired: feature.minimumTier)
    else { return }
    throw SubscriptionRequired(feature: feature, refusal: refusal, held: status.tier)
  }
}

/// A paid feature asked for on a server whose license does not include it.
package struct SubscriptionRequired: BBError, Equatable {
  package let feature: PaidFeature
  package let refusal: LicenseRefusal
  /// The tier held, or nil when no entitlement is in effect.
  package let held: SubscriptionTier?

  package init(feature: PaidFeature, refusal: LicenseRefusal, held: SubscriptionTier?) {
    self.feature = feature
    self.refusal = refusal
    self.held = held
  }

  package var required: SubscriptionTier { feature.minimumTier }

  package var code: String { "license.subscription_required" }
  package var domain: Subsystem { .request }
  package var title: String { "That needs a subscription" }
  package var body: String { refusal.sentence }
}
