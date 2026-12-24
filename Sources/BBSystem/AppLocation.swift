//  AppLocation
//  Whether this copy of the app runs from somewhere it will not be next time.
//
//  The download is a disk image, so where the app runs from is the person's choice, and two of
//  the choices are gone by the next launch. Opened from the image itself, it runs from a
//  volume that goes when the image is ejected. Opened from the image or from Downloads while
//  still quarantined, macOS translocates it: the bundle runs from a randomized read-only
//  mirror under `AppTranslocation` that exists for that launch only. Anything that records
//  this bundle's path then names nothing next time: a launch-at-login registration, most of
//  all, and an update, which Sparkle cannot install over a read-only bundle.
//
//  So the location is asked of the bundle's URL rather than assumed, by two callers that must
//  agree: `LaunchAtLogin` refuses to register from here, and the app offers to move itself to
//  Applications before the server starts (`ApplicationMover` in BlueBubblesAppCore).
//
//  A writable removable volume is NOT unsuitable. A copy on an external drive is a choice that
//  lasts for as long as the drive is attached, and a registration pointing there works
//  whenever it is; treating it as temporary would refuse a working install on a guess.

import Foundation

package enum AppLocation {

  /// Why a copy of the app cannot be relied on to be where it is now.
  package enum Unsuitable: Sendable, Equatable {
    /// macOS ran a quarantined copy from a randomized read-only path that is gone at the
    /// next launch.
    case translocated
    /// A disk image or another read-only volume, which is gone once it is ejected.
    case readOnlyVolume
  }

  /// Where `bundle` runs from, judged from its path and whether its volume is read-only.
  ///
  /// The decision, separate from the filesystem read, so it is tested against a URL rather
  /// than a real launch. A translocated bundle is on a read-only mirror as well, so its path
  /// is checked first: it is the more specific answer, and the one the words differ on.
  package static func unsuitable(bundle: URL, isOnReadOnlyVolume: Bool) -> Unsuitable? {
    if bundle.standardizedFileURL.pathComponents.contains("AppTranslocation") {
      return .translocated
    }
    return isOnReadOnlyVolume ? .readOnlyVolume : nil
  }

  /// Where `bundle` runs from, reading its volume.
  package static func unsuitable(bundle: URL) -> Unsuitable? {
    unsuitable(bundle: bundle, isOnReadOnlyVolume: isOnReadOnlyVolume(bundle))
  }

  /// Where this process's own bundle runs from.
  package static var current: Unsuitable? { unsuitable(bundle: Bundle.main.bundleURL) }

  /// Whether `url` is on a read-only volume.
  ///
  /// A volume whose flag cannot be read counts as writable, and that is the direction to fail
  /// in: an unknown answer that blocked launch at login and prompted on every launch would
  /// punish a working install for a read the system declined.
  static func isOnReadOnlyVolume(_ url: URL) -> Bool {
    (try? url.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly) == true
  }
}
