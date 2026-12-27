//  ToolUpdateOffers
//  What an update check offers, decided from what is installed and what was found, and the
//  notice that says so.
//
//  Two questions, deliberately kept apart. The first is whether the plugin now recommends
//  something newer, which happens when whatever ships the plugin is updated. That is a real
//  recommendation from people who tested it, and it is the only one that produces a
//  notification. The second is whether the vendor has published something newer than that.
//  It is a weaker claim (nobody here has run it) so it is recorded and shown, and never
//  offered as the thing to do.
//
//  Pure, so `ToolManager.checkForUpdate(_:)` keeps what needs the actor (the lane, the record
//  and raising the notice) and this keeps the comparison.

import BBCore
import BBDiagnostics
import BBServiceKit
import Foundation

enum ToolUpdateOffers {

  /// The recommended version, when it is newer than the one installed.
  static func recommended(
    for descriptor: ManagedToolDescriptor, over installed: SemanticVersion
  ) -> AvailableUpdate? {
    guard let recommended = descriptor.recommended,
      SemanticVersion(recommended.version) > installed
    else { return nil }
    return AvailableUpdate(version: recommended.version, channel: .recommended)
  }

  /// The vendor's newest build, when it is newer than both the installed and the recommended
  /// version, or, for a source with no version, when its bytes changed.
  static func latest(
    _ release: ResolvedRelease, for descriptor: ManagedToolDescriptor,
    over installed: SemanticVersion, lastValidator: String?
  ) -> AvailableUpdate? {
    if release.isVersionKnownInAdvance {
      // Compared numerically. Lexically, `2024.9.1` sorts below `2024.10.0` and a
      // server would sit on an old tunnel indefinitely with nothing to show for it.
      let isNewer = SemanticVersion(release.version) > installed
      // Not repeated as a second offer when the newest published build IS the
      // recommended one, which is the normal state of a well-maintained pin.
      let isBeyondRecommended =
        descriptor.recommended.map {
          SemanticVersion(release.version) > SemanticVersion($0.version)
        } ?? true
      guard isNewer && isBeyondRecommended else { return nil }
      return AvailableUpdate(
        version: release.version,
        channel: .latest,
        releaseNotesURL: release.releaseNotesURL
      )
    }
    // No version to compare, so the question is whether the bytes at the URL are the
    // ones we installed from. A vendor that sends no validator leaves this nil, and
    // "cannot tell" is reported as no update rather than as a phantom one.
    guard let validator = release.validator, validator != lastValidator else { return nil }
    return AvailableUpdate(
      version: ResolvedRelease.unknownVersion, channel: .latest, validator: validator
    )
  }

  /// The notice for an update a person is told about.
  static func alert(
    for update: AvailableUpdate, of descriptor: ManagedToolDescriptor,
    installedVersion: String?
  ) -> UserAlert {
    let name = descriptor.displayName
    let installed = installedVersion ?? "an older build"
    return UserAlert(
      severity: .info,
      title: "\(name) has an update",
      body: update.version == ResolvedRelease.unknownVersion
        ? "A newer build of \(name) has been published. "
          + "Nothing has been changed; install it when it suits you."
        : update.channel == .recommended
          ? "\(name) \(update.version) is now the "
            + "recommended version for this server; this Mac has "
            + "\(installed). Nothing has "
            + "been changed; install it when it suits you."
          : "\(name) \(update.version) is available; this "
            + "Mac has \(installed). "
            + "Nothing has been changed; install it when it suits you.",
      source: .programs,
      actions: [.installTool(id: descriptor.id)],
      // Keyed by version, so a user who ignores one update is told about the
      // next one rather than being reminded about this one forever.
      dedupeKey: .toolUpdate("\(descriptor.id)", version: "\(update.version)")
    )
  }
}
