//  FixedEndpoints
//  Where updates come from and where a license key is sent. Not settings, on purpose.
//
//  Each names a server this one trusts with something: the feed is where the app learns what
//  to download and run, and the issuer is where the license key goes. A setting can be written
//  by the config file in the home directory, a row in `app.db` or an imported archive, so as
//  settings either was one write away from pointing a user's server at someone else's: a feed
//  offering a download link of the attacker's choosing, or an issuer that collects the key.
//
//  So a release build takes the feed from its own signed `Info.plist` (`SUFeedURL`, which
//  Sparkle reads too) and the issuer from a constant compiled in, and a DEBUG build may
//  override either with a launch flag (`DebugLaunchFlags`) that nothing stores. A test build
//  meant to update from a local feed stamps that feed into its bundle when it is packaged
//  (`BB_UPDATE_FEED_URL` in `Packaging/build-app.sh`), which a release build refuses.
//
//  Declared in BBSettings, below everything, so the update checker, the app's updater, the
//  license client and the manifest's network declaration all read the one answer.

import BBCore
import Foundation

/// The appcast this server checks for updates.
package enum UpdateFeed {

  /// The published feed. `UpdateChecker.defaultFeedURL` carries the same value and
  /// `Packaging/Info.plist` the same `SUFeedURL`; `FixedEndpointTests` holds all three
  /// together.
  ///
  /// It is on a branch of its own, `appcast`, that holds nothing but the feed. The default
  /// branch takes changes through a reviewed pull request, so the release workflow's token
  /// cannot push there, and a release whose feed never arrived is one no install is offered.
  package static let defaultURL =
    "https://raw.githubusercontent.com/BlueBubblesApp/bluebubbles-server/appcast/appcast.xml"

  /// A debug build's override.
  package static let flag = "--update-feed-url"

  /// The feed for this process: the flag in a debug build, else the running bundle's
  /// `SUFeedURL`, else the published feed (a process run from `.build` has no bundle).
  package static var url: String {
    resolve(
      flag: DebugLaunchFlags.honored(flag),
      bundled: Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String)
  }

  package static func resolve(flag: String?, bundled: String?) -> String {
    if let flag { return flag }
    if let bundled, !bundled.isEmpty { return bundled }
    return defaultURL
  }
}

/// The license issuer: where a license key is exchanged for a signed token.
package enum LicenseIssuer {

  /// The one host a shipped server sends a key to, and the one the license service's
  /// manifest declares.
  ///
  /// On the project's own domain, because a released build calls it for as long as it is
  /// installed: the Worker behind it can move to another account or another host, and a
  /// `workers.dev` address cannot follow it.
  package static let host = "license.bluebubbles.app"
  package static let defaultEndpoint = "https://" + host

  /// A debug build's override, for a local or staging issuer (`Tools/license-worker`).
  package static let flag = "--license-endpoint"

  /// The issuer for this process: the flag in a debug build, else the compiled one.
  package static var endpoint: String {
    DebugLaunchFlags.honored(flag) ?? defaultEndpoint
  }
}

/// Every launch flag that points a debug build at a server of the developer's choosing, for
/// the release CLI's refusal and the release app's warning.
package enum EndpointFlags {
  package static let all = [UpdateFeed.flag, LicenseIssuer.flag]
}
