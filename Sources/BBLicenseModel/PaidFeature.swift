//  PaidFeature
//  What a subscription buys, and which one: the price list.
//
//  Every reader takes the price from here. An interface asks the gate for the feature it
//  performs, a route group names the feature it serves, a Private API capability names the one
//  it belongs to, and an MCP tool the one it uses. A tier written beside any of those would be
//  a second price for one thing, and the two would drift.
//
//  See `SubscriptionGate`, which enforces it.

import Foundation

/// One thing a subscription pays for.
package struct PaidFeature: Sendable, Hashable {

  /// Stable, for a test's failure and a log line. Not on the wire.
  package let id: String
  /// The lowest plan that includes it.
  package let minimumTier: SubscriptionTier

  package init(id: String, minimumTier: SubscriptionTier) {
    self.id = id
    self.minimumTier = minimumTier
  }
}

extension PaidFeature {
  /// Messages' own scheduled sends. The server's timer, `message/schedule`, is free.
  package static let sendLater = Self(id: "send-later", minimumTier: .pro)
  /// iMessage app balloons and Game Pigeon.
  package static let appMessages = Self(id: "app-messages", minimumTier: .pro)
  package static let polls = Self(id: "polls", minimumTier: .pro)
  /// Sending a sticker, and the sticker library.
  package static let stickers = Self(id: "stickers", minimumTier: .pro)
  package static let genmoji = Self(id: "genmoji", minimumTier: .pro)
  package static let chatPinning = Self(id: "chat-pinning", minimumTier: .pro)
  /// Muting, filtering, junk, backgrounds and clearing a chat.
  package static let chatControls = Self(id: "chat-controls", minimumTier: .pro)
  /// FaceTime beyond the three routes v1 has, which are free: see `FaceTimeInterface.V1`.
  package static let faceTime = Self(id: "facetime", minimumTier: .pro)
}
