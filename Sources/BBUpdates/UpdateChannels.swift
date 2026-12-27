//  UpdateChannels
//  Which Sparkle update channels an install reads, and which channel a version publishes to.
//
//  One implementation shared by `SparkleUpdater`, `UpdateInterface`, and `UpdatesModel`, so
//  Sparkle, `GET /api/v1/server/update/check`, and the fallback menu check always agree on the
//  same channel set.
//
//  A pre-release build automatically follows its own track (and any more-stable pre-release
//  track ahead of it on the promotion ladder) without requiring the user to flip
//  `receive_beta_updates`. That way someone who installs `2.0.0-beta.1` receives `2.0.0-beta.2`,
//  `2.0.0-rc.1`, and finally `2.0.0`, and returns to the stable channel once `2.0.0` installs
//  unless they opted into betas explicitly.

import BBCore
import Foundation

package enum UpdateChannels {

  /// Ordered pre-release tracks from least stable to most stable before a final release.
  /// An install on a track in this ladder also reads every more-stable track after it, so
  /// an alpha tester graduates into betas and release candidates instead of stalling until
  /// the final release.
  package static let promotionLadder = ["alpha", "beta", "rc"]

  /// The channel a version string belongs to, or `nil` for a stable release or an unbundled
  /// development build (`AppVersion.developmentMarker`).
  ///
  /// Matches the rule in `.github/workflows/swift-release.yml`: the leading identifier of the
  /// pre-release suffix before the first dot, lowercased (`2.0.0-beta.1` yields `"beta"`,
  /// `2.0.0-alpha.2` yields `"alpha"`, `2.0.0-canary.1` yields `"canary"`).
  package static func channel(forVersion version: String) -> String? {
    let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed != AppVersion.developmentMarker else { return nil }
    guard let prerelease = SemanticVersion(trimmed).prerelease else { return nil }
    let head = prerelease.split(separator: ".", maxSplits: 1).first.map(String.init) ?? ""
    let normalized = head.lowercased()
    guard !normalized.isEmpty, normalized != "dev" else { return nil }
    return normalized
  }

  /// Named channels this install reads in addition to the default (stable) channel.
  package static func allowed(
    currentVersion: String,
    receiveBetaUpdates: Bool
  ) -> Set<String> {
    var channels: Set<String> = []
    if receiveBetaUpdates {
      insertLadder(startingAt: "beta", into: &channels)
    }
    if let active = channel(forVersion: currentVersion) {
      if promotionLadder.contains(active) {
        insertLadder(startingAt: active, into: &channels)
      } else {
        channels.insert(active)
      }
    }
    return channels
  }

  private static func insertLadder(startingAt track: String, into channels: inout Set<String>) {
    guard let index = promotionLadder.firstIndex(of: track) else {
      channels.insert(track)
      return
    }
    for candidate in promotionLadder[index...] {
      channels.insert(candidate)
    }
  }
}
