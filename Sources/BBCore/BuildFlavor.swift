//  BuildFlavor
//  Whether this binary is a development build or a release one, compiled in.
//
//  The question several places ask: whether the developer launch flags are honored
//  (`DebugLaunchFlags.isHonored`), and whether a feature flag whose routes exist only in a
//  development build has a row on a screen (`FeatureFlag.isDevelopmentOnly`). Answered once,
//  here, so the build's `#if DEBUG` count does not grow with each asker. Compiled in, so no
//  setting, environment variable or file can change the answer.

package enum BuildFlavor {

  /// True in a DEBUG build, and never in a release build, however it is run.
  package static let isDevelopment: Bool = {
    #if DEBUG
      true
    #else
      false
    #endif
  }()
}
