//  ToolActions
//  What a managed program's status says, and which buttons its panel offers.
//
//  The statuses and the actions that act on them are `ToolsModel`'s; this is the presentation
//  on `ToolStatus` and the `ToolButtons` rule, off the view so both can be tested.

import BBTooling
import Foundation

// MARK: - Presentation

extension ToolStatus {

  /// One line describing what is installed, written for a person.
  package var installedSummary: String {
    switch origin {
    case .external:
      state.externalProbe?.version.map {
        "Using \(descriptor.displayName) \($0), which you chose: \(state.externalPath ?? "")"
      } ?? "Using a program you chose: \(state.externalPath ?? "")"
    case .discovered:
      state.discovered?.version.map {
        "Using \(descriptor.displayName) \($0), already installed on this Mac "
          + "(\(state.discovered?.executablePath ?? ""))."
      } ?? "Using a copy already installed on this Mac."
    case .bundled:
      "Using the copy that shipped with this app."
    case .managed:
      if let installed = state.installed {
        installed.version == ResolvedRelease.unknownVersion
          // A rolling source has no version to show, so the install date is the only
          // honest way to say which build this is.
          ? "Installed \(Self.dateText(installed.installedAt)) "
            + "(\(installed.architecture.displayName))"
          : "Version \(installed.version) (\(installed.architecture.displayName))"
      } else {
        "Installed."
      }
    case .missing:
      recommendedVersion.map { "Not installed. Version \($0) is recommended." }
        ?? "Not installed."
    }
  }

  /// The reassurance line, and the one the page leads with.
  ///
  /// Being on the tested version is the good state, so it is stated as one. Without this the
  /// page has nothing to say about a healthy install except a version number, and a "3.1.0 is
  /// available" note underneath it reads as something being wrong.
  package var recommendationSummary: String? {
    guard descriptor.recommended != nil, origin == .managed else { return nil }
    if isOnRecommendedVersion {
      return "This is the version BlueBubbles recommends."
    }
    guard let recommended = recommendedVersion else { return nil }
    return state.installed?.channel == .latest
      ? "You chose the newest published build. Version \(recommended) is the one "
        + "BlueBubbles recommends."
      : "Version \(recommended) is recommended."
  }

  /// What is on this Mac that this server did not install, when that is worth saying.
  ///
  /// Silent for the case that needs no words: a usable copy that IS the one in use, which
  /// `installedSummary` has already named. The rest are the states the page could not
  /// describe at all before — a copy sitting there refused, or one available while a
  /// downloaded copy is in use.
  package var copyOnThisMacSummary: String? {
    // Nothing to add about the copy that IS the one in use, whatever the scan made of it:
    // `installedSummary` has named it, and a second line about the same file can only
    // repeat that or contradict it.
    if let path = copyOnThisMac.path, path == executablePath { return nil }
    return switch copyOnThisMac {
    case .notConsidered, .notLookedYet, .none:
      nil
    case .usable(let path, let version):
      origin == .discovered
        ? nil
        : "\(descriptor.displayName) \(version) is also installed on this Mac, at \(path)."
    case .incompatible(let path, let version, let requirement):
      "\(descriptor.displayName) \(version) is installed on this Mac at \(path), but this "
        + "server needs \(requirement), so it is not being used."
    case .unreadableVersion(let path):
      "There is a copy at \(path), but it does not report a version this server can read, "
        + "so it is not being used on its own."
    }
  }

  /// A newer RECOMMENDED version: the offer worth acting on.
  package var recommendedUpdateSummary: String? {
    guard let update = state.recommendedUpdate else { return nil }
    return "Version \(update.version) is now recommended."
  }

  /// Something newer than recommended. Available, deliberately not advised.
  package var latestUpdateSummary: String? {
    guard let update = state.latestUpdate else { return nil }
    if isLatestOutsideCompatibleRange {
      // zrok is the live case: 2.x is published, and it removed the subcommand this
      // connection method opens a reserved share with. "Not tested" would be the wrong
      // claim — somebody did test it, and it does not work.
      return "\(descriptor.displayName) \(update.version) is the newest published build, "
        + "and this server cannot drive it: it needs \(descriptor.compatible?.summary ?? "")."
    }
    return update.version == ResolvedRelease.unknownVersion
      ? "A newer build has been published."
      : "\(descriptor.displayName) \(update.version) is the newest published build."
  }

  /// Whether the newest published build is one this server is known NOT to be able to drive.
  ///
  /// The offer stays — reversing a decision recorded in `BuiltInTools` silently would be
  /// worse, and someone may have a reason — but "nothing here has been tested against it"
  /// stops being true and the wording has to move with it.
  package var isLatestOutsideCompatibleRange: Bool {
    guard let update = state.latestUpdate, update.version != ResolvedRelease.unknownVersion,
      let range = descriptor.compatible
    else { return false }
    return !range.contains(update.version)
  }

  package var activitySummary: String? {
    switch activity {
    case .idle: nil
    case .checking: "Checking for a newer version…"
    case .lookingOnThisMac: "Looking for a copy already on this Mac…"
    case .inspectingChosenCopy: "Checking the program you chose…"
    case .failed(let reason): reason
    case .installing(let phase):
      switch phase {
      case .resolving: "Looking up the current version…"
      case .downloading(let fraction): "Downloading… \(Int(fraction * 100))%"
      case .verifying: "Checking the signature…"
      case .unpacking: "Unpacking…"
      case .activating: "Finishing…"
      }
    }
  }

  /// Which buttons the panel offers for this status. See `ToolButtons`.
  package var buttons: ToolButtons { ToolButtons(self) }

  /// 0…1 while downloading; nil otherwise, so the bar is shown only when it means something.
  package var downloadFraction: Double? {
    if case .installing(.downloading(let fraction)) = activity { return fraction }
    return nil
  }

  private static func dateText(_ date: Date) -> String {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .none
    return formatter.string(from: date)
  }
}

// MARK: - Which buttons

/// The buttons a tool's panel offers, decided off the view so the rule can be tested.
///
/// **Update, Reinstall, Check for Updates and Revert act on the copy BlueBubbles installed**,
/// so they are offered only while that copy is the one in use. With a copy somebody else
/// installed in use they were all still on the row: Reinstall read as "put back the copy you
/// already have", and pressing it downloaded a second program beside the first, which is the
/// thing discovery exists to prevent. That case offers Install a Dedicated Copy instead, which
/// says what it does. Installing with a package manager is deliberately not offered: what
/// this server downloads for Tailscale IS MacPorts' archive, checked against MacPorts'
/// signature without running a package manager as the person, so a `port` button would be
/// the same bytes needing an administrator password.
package struct ToolButtons: Equatable {

  package enum Install: Equatable {
    /// Nothing that BlueBubbles installed exists yet. Carries the version that would be
    /// installed, for the label.
    case install(version: String?)
    case update
    case reinstall
    /// A copy BlueBubbles did not install is in use; `installDedicatedCopy` is the offer.
    case none
  }

  package var install: Install
  /// The version of a usable copy on this Mac that is being ignored on purpose.
  package var useCopyOnThisMac: String?
  package var checkForUpdates: Bool
  package var revert: Bool
  package var installNewest: Bool
  package var installDedicatedCopy: Bool
  package var checkAgain: Bool
  /// In place of Choose Existing, while a chosen copy is in use.
  package var stopUsingChosenCopy: Bool

  package init(_ status: ToolStatus) {
    let isManaged = status.origin == .managed
    let isSomebodyElses = status.origin == .discovered || status.origin == .external
    switch status.origin {
    case .missing, .bundled:
      install = .install(version: status.recommendedVersion)
    case .managed:
      install = status.recommendedUpdate != nil ? .update : .reinstall
    case .discovered, .external:
      install = .none
    }
    if status.origin == .missing, case .usable(_, let version) = status.copyOnThisMac {
      useCopyOnThisMac = version
    } else {
      useCopyOnThisMac = nil
    }
    checkForUpdates = isManaged
    revert = isManaged && status.canRevert
    // An update check records this only for a managed install; gated on it anyway, so a
    // record left from before a chosen copy took over cannot offer to replace that copy.
    installNewest = isManaged && status.latestUpdate != nil
    installDedicatedCopy = isSomebodyElses
    checkAgain = status.descriptor.acceptsPreexistingCopies
    stopUsingChosenCopy = status.origin == .external
  }
}
