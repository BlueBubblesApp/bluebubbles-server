//  BundledHelperPathTests
//  A server started from the command line finds the helpers the app ships.
//
//  The command-line program is a bundle nested in the app's `Contents/Helpers`, and the
//  injected helpers are in the app's `Contents/Frameworks`. A lookup that stops at the
//  program's own bundle finds no helper, the server listens without injecting, and every
//  Private API route is unavailable on a headless install: nothing fails and nothing is
//  logged above info. These pin both places, and that nothing outside a bundle is guessed at.

import Foundation
import Testing

@testable import BlueBubblesServerCore

@Suite("Bundled helper path")
struct BundledHelperPathTests {

  private static let app = "/Applications/BlueBubbles.app"
  private static let program = "\(app)/Contents/Helpers/bluebubbles-server.app"
  private static let helper = "\(app)/Contents/Frameworks/libBlueBubblesHelper.dylib"

  private func path(mainBundle: String, existing: Set<String>) -> String? {
    PrivateAPIGatedService.bundledHelperPath(
      named: "libBlueBubblesHelper", mainBundle: URL(fileURLWithPath: mainBundle),
      exists: existing.contains)
  }

  @Test("The app finds the helper in its own Frameworks")
  func appFindsItsOwn() {
    #expect(path(mainBundle: Self.app, existing: [Self.helper]) == Self.helper)
  }

  @Test("The nested command-line program finds the helper in the app around it")
  func nestedProgramFindsTheApps() {
    #expect(path(mainBundle: Self.program, existing: [Self.helper]) == Self.helper)
  }

  @Test("A helper in the program's own bundle wins over the app's")
  func ownBundleFirst() {
    let own = "\(Self.program)/Contents/Frameworks/libBlueBubblesHelper.dylib"
    #expect(path(mainBundle: Self.program, existing: [own, Self.helper]) == own)
  }

  @Test("A program that is not nested in an app's Helpers looks nowhere else")
  func nothingOutsideABundle() {
    // A debug build's directory: two levels up is not an app, whatever happens to be there.
    let stray = "/tmp/Contents/Frameworks/libBlueBubblesHelper.dylib"
    #expect(path(mainBundle: "/tmp/Contents/Debug/build", existing: [stray]) == nil)
    #expect(path(mainBundle: Self.program, existing: []) == nil)
  }
}
