//  BundledHelperPathTests
//  A server started from the command line finds the helpers the app ships.
//
//  The command-line program is a bundle nested in the app's `Contents/Helpers`, and the
//  injected helpers are in the app's `Contents/Frameworks`. A lookup that stops at the
//  program's own bundle finds no helper, the server listens without injecting, and every
//  Private API route is unavailable on a headless install: nothing fails and nothing is
//  logged above info. These pin both places, and that nothing outside a bundle is guessed at.

import BBPrivateAPIContract
import BBSettings
import BBTestCore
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

/// The helper is injected into Messages and runs with Messages' access, so whatever names it
/// chooses code. Nothing stored can: there is no setting. A debug build, which runs from
/// `.build` with no bundle, is pointed at its helper by a launch flag; a release build reads
/// no flag and injects the copy in its own bundle.
@Suite("Which helper is injected")
struct InjectedHelperChoiceTests {

  static let releaseInjectsTheBundledHelper = PolicyRule(
    rule: "A release build injects only the helper in its own bundle: the helper flags are "
      + "honored under `#if DEBUG` and nowhere else, and no setting names a helper.",
    fix: "Keep `HelperOverride.isHonored` true under `#if DEBUG` only, and return the bundled "
      + "path before the launch arguments are read when it is false.",
    home: #"docs/agents/private-api.md, "Only the bundled helper is injected""#)

  private static let bundled =
    "/Applications/BlueBubbles.app/Contents/Frameworks/libBlueBubblesHelper.dylib"
  private static let given = "/Users/Shared/libBlueBubblesHelper.dylib"

  @Test("A release build injects the bundled helper whatever the flag says")
  func releaseIgnoresTheFlag() {
    #expect(
      PrivateAPIGatedService.helperPath(
        override: Self.given, bundled: Self.bundled, acceptsOverride: false) == Self.bundled)
    #expect(
      PrivateAPIGatedService.helperPath(override: Self.given, bundled: nil, acceptsOverride: false)
        == nil)
  }

  @Test("A debug build takes the path its flag names, and the bundle's without one")
  func debugTakesTheFlag() {
    #expect(
      PrivateAPIGatedService.helperPath(override: Self.given, bundled: nil, acceptsOverride: true)
        == Self.given)
    #expect(
      PrivateAPIGatedService.helperPath(override: nil, bundled: Self.bundled, acceptsOverride: true)
        == Self.bundled)
  }

  @Test("A release build says when it was handed a flag it is ignoring")
  func ignoredFlagIsNoticed() {
    let given: [HelperHost: String] = [.messages: Self.given]
    #expect(PrivateAPIGatedService.ignoresHelperOverride(given, acceptsOverride: false))
    #expect(!PrivateAPIGatedService.ignoresHelperOverride([:], acceptsOverride: false))
    #expect(!PrivateAPIGatedService.ignoresHelperOverride(given, acceptsOverride: true))
  }

  @Test("Each flag is read as --flag path and --flag=path, and a bare flag names nothing")
  func flagsParse() {
    let program = "bluebubbles-server"
    #expect(
      HelperOverride.paths(in: [
        program, "--headless", "--private-api-helper", "/a.dylib", "--facetime-helper=/b.dylib",
      ]) == [.messages: "/a.dylib", .faceTime: "/b.dylib"])
    #expect(HelperOverride.paths(in: [program, "--private-api-helper", "--headless"]).isEmpty)
    #expect(HelperOverride.paths(in: [program, "--private-api-helper="]).isEmpty)
    #expect(HelperOverride.paths(in: [program, "--set", "private_api_helper_path=/a"]).isEmpty)
    // The program's own name is never read as a flag.
    #expect(HelperOverride.paths(in: ["--private-api-helper", "/a.dylib"]).isEmpty)
  }

  @Test("No setting names a helper dylib")
  func noSettingNamesAHelper() {
    for key in Settings.allKeys {
      #expect(!key.contains("helper_path"), "\(key) looks like a setting that names a helper")
    }
  }

  /// This suite runs in a debug build, so the release answer cannot be observed from here.
  /// What is held instead is the shape that produces it: the one switch
  /// (`DebugLaunchFlags.isHonored`) is `BuildFlavor.isDevelopment`, which is true only under
  /// `#if DEBUG`, and a false switch returns the bundled path before the launch arguments are
  /// read.
  @Test("The switch is DEBUG-only, and a release build reads no helper flag")
  func theSwitchIsDebugOnly() throws {
    func compact(_ path: String) throws -> String {
      try SourceScanner.file(path).code.split(whereSeparator: \.isWhitespace)
        .joined(separator: " ")
    }
    let switchFile = "Sources/BBCore/DebugLaunchFlags.swift"
    let flavorFile = "Sources/BBCore/BuildFlavor.swift"
    let helperFile = "Sources/BlueBubblesServerCore/Composition/HelperOverride.swift"
    let service = "Sources/BlueBubblesServerCore/Composition/Services/PrivateAPIGatedService.swift"
    var offenders: [String] = []
    if try !compact(switchFile).contains("static let isHonored: Bool = BuildFlavor.isDevelopment") {
      offenders.append("\(switchFile): `isHonored` is not the compiled-in build flavor")
    }
    if try !compact(flavorFile).contains(
      "static let isDevelopment: Bool = { #if DEBUG true #else false #endif }()")
    {
      offenders.append("\(flavorFile): `isDevelopment` is not `true` under `#if DEBUG` only")
    }
    if try !compact(helperFile).contains("static let isHonored = DebugLaunchFlags.isHonored") {
      offenders.append("\(helperFile): `isHonored` is not the one compiled-in switch")
    }
    let code = try compact(service)
    if let early = code.range(of: "guard HelperOverride.isHonored else { return bundled }"),
      let read = code.range(of: "HelperOverride.paths(in: CommandLine.arguments)[host]")
    {
      if read.lowerBound < early.upperBound {
        offenders.append("\(service): the helper flags are read before the release guard")
      }
    } else {
      offenders.append("\(service): `resolveHelperPath` no longer returns early in a release build")
    }
    #expect(offenders.isEmpty, Self.releaseInjectsTheBundledHelper.comment(offenders))
  }
}
