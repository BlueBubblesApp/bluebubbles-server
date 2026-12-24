//  DebugLaunchFlags
//  The launch flags a DEBUG build reads to point itself at a developer's own code or servers.
//
//  Some values choose what this server runs or whom it trusts: the helper dylib injected into
//  Messages and FaceTime, the feed updates come from, the issuer a license key is sent to. A
//  release build takes each from its own signed bundle or from a constant compiled into it.
//  None is a setting, because a setting can be written by the config file in the home
//  directory, a row in `app.db` or an imported archive, and writing one would be enough to
//  load someone else's helper, offer someone else's download or hand the key to someone
//  else's server.
//
//  A developer still needs to point a debug build at a local helper, feed or issuer, and these
//  flags are how. They are launch arguments only: nothing stores them, nothing exports them,
//  and no screen draws them. `isHonored` is compiled in, so no setting, environment variable
//  or file location can make a release build read one: the release CLI refuses to start when
//  given one, and the release app, which cannot refuse its own arguments, ignores them and
//  logs that it did.

package enum DebugLaunchFlags {

  /// Whether the flags are read: in a DEBUG build, and never in a release build, however it
  /// is run.
  package static let isHonored: Bool = BuildFlavor.isDevelopment

  /// The value a flag names, as `--flag value` or `--flag=value`, whether or not this build
  /// honors it. A flag with no value names nothing; a repeated flag takes the last value; the
  /// program name (`arguments[0]`) is never read as a flag.
  package static func value(of flag: String, in arguments: [String]) -> String? {
    var found: String?
    var index = 1
    while index < arguments.count {
      let argument = arguments[index]
      index += 1
      if argument == flag {
        guard index < arguments.count, !arguments[index].hasPrefix("--") else { continue }
        found = arguments[index]
        index += 1
      } else if argument.hasPrefix(flag + "=") {
        let value = String(argument.dropFirst(flag.count + 1))
        if !value.isEmpty { found = value }
      }
    }
    return found
  }

  /// What a flag names, in a build that honors it, and nil in one that does not.
  package static func honored(
    _ flag: String, in arguments: [String] = CommandLine.arguments, isHonored: Bool = isHonored
  ) -> String? {
    isHonored ? value(of: flag, in: arguments) : nil
  }

  /// The flags among `flags` that were given and that this build ignores: for the warning a
  /// release app logs, and the refusal the release CLI makes.
  package static func ignored(
    _ flags: [String], in arguments: [String] = CommandLine.arguments,
    isHonored: Bool = isHonored
  ) -> [String] {
    isHonored ? [] : flags.filter { value(of: $0, in: arguments) != nil }
  }
}
