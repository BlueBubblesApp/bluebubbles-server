//  AppVersion
//  The version of the build that is running, read one way.
//
//  `CFBundleShortVersionString` was read at seven sites with three fallbacks, so a bare
//  `swift run` called itself "", "0.0.0-dev" or "unknown" depending on who asked. There are
//  two honest answers and no more: `bundled` is nil when there is no bundle, for a reader
//  for which absence means something (the sidebar prints no version rather than a fake one;
//  the syslog `origin` element is left out), and `current` is the development marker, for a
//  reader that needs SOME string (the update check, the export manifest, the license
//  client).
//
//  Neither is what `GET /server/info` advertises as `server_version`: that is a client
//  feature level, decided in `ServerVersion.advertised` (`BBHandlers`).

import Foundation

package enum AppVersion {

  /// What a build that escaped the packaging step calls itself. Sorts below every release,
  /// so an unbundled build is always offered an update rather than told it is newer.
  package static let developmentMarker = "0.0.0-dev"

  /// The bundle's marketing version, or nil when there is no `Info.plist`.
  package static var bundled: String? { version(of: Bundle.main) }

  /// The marketing version of another copy of the app on disk, such as the one a move to
  /// Applications would replace. Nil when there is no bundle there or it carries none.
  package static func version(ofBundleAt url: URL) -> String? {
    Bundle(url: url).flatMap(version(of:))
  }

  private static func version(of bundle: Bundle) -> String? {
    bundle.infoDictionary?["CFBundleShortVersionString"] as? String
  }

  package static var current: String { bundled ?? developmentMarker }
}
