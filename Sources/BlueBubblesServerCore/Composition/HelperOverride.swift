//  HelperOverride
//  The command-line flags that point a DEBUG server at a helper dylib of the developer's own.
//
//  A release build injects the helper in its own bundle and nothing else. What is injected
//  runs inside Messages and FaceTime with their access, so anything that can name it chooses
//  code: that is why it is not a setting. A setting can be written by the config file in the
//  home directory, a row in `app.db` or an imported archive, and anyone able to write one of
//  those could point Messages at a helper of their own.
//
//  A debug build run from `.build` has no bundle, so it needs to be told where its arm64e
//  helper is, and these flags are how: two of the `DebugLaunchFlags`, which only a debug build
//  reads. The release CLI refuses to start when given one, and the release app, which cannot
//  refuse its arguments, ignores them and logs that it did.

import BBCore
import BBPrivateAPIContract
import Foundation

package enum HelperOverride {

  /// Whether the flags are read. Compiled in: see `DebugLaunchFlags.isHonored`.
  package static let isHonored = DebugLaunchFlags.isHonored

  /// The Messages helper's flag.
  package static let messagesFlag = "--private-api-helper"
  /// The FaceTime helper's flag.
  package static let faceTimeFlag = "--facetime-helper"

  package static func flag(for host: HelperHost) -> String {
    switch host {
    case .messages: messagesFlag
    case .faceTime: faceTimeFlag
    }
  }

  /// The path each flag names, as `--flag path` or `--flag=path`, whether or not this build
  /// honors it. A flag with no value names nothing; a repeated flag takes the last value.
  package static func paths(in arguments: [String]) -> [HelperHost: String] {
    HelperHost.allCases.reduce(into: [:]) { paths, host in
      paths[host] = DebugLaunchFlags.value(of: flag(for: host), in: arguments)
    }
  }
}
