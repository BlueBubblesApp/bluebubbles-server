//  FixedEndpointTests
//  Where updates come from and where a license key goes are fixed in a release build.
//
//  Neither is a setting (`FixedEndpoints`): a release build takes the feed from its signed
//  bundle and the issuer from a constant, and only a debug build reads a launch flag for
//  either. These hold the three spellings of the published feed together, the order a feed is
//  chosen in, and the flag parsing a release build refuses. A release build's own answer
//  cannot be observed from a debug test run, so the compiled-in switch is held by
//  `BundledHelperPathTests.theSwitchIsDebugOnly`, which reads its source.

import BBCore
import BBSettings
import BBTestCore
import BBUpdates
import Foundation
import Testing

@Suite("Fixed endpoints")
struct FixedEndpointTests {

  /// Three spellings of one address drift the first time one is edited alone, and the one
  /// that drifts is the one nothing fetches, so nothing fails until a release points people
  /// at the wrong feed.
  @Test("The published feed is spelled once in code, once in the checker and once in Info.plist")
  func publishedFeedAgrees() throws {
    #expect(UpdateFeed.defaultURL == UpdateChecker.defaultFeedURL)
    let data = try Data(contentsOf: Repository.url("Packaging/Info.plist"))
    // The template carries placeholders (`__VERSION__`) that are still valid strings.
    let plist = try #require(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    #expect(plist["SUFeedURL"] as? String == UpdateFeed.defaultURL)
  }

  @Test("A flag wins, then the bundle's feed, then the published one")
  func feedOrder() {
    let flag = "file:///tmp/appcast.xml"
    let bundled = "https://example.invalid/appcast.xml"
    #expect(UpdateFeed.resolve(flag: flag, bundled: bundled) == flag)
    #expect(UpdateFeed.resolve(flag: nil, bundled: bundled) == bundled)
    #expect(UpdateFeed.resolve(flag: nil, bundled: "") == UpdateFeed.defaultURL)
    #expect(UpdateFeed.resolve(flag: nil, bundled: nil) == UpdateFeed.defaultURL)
  }

  @Test("The issuer the client reaches is the host the manifest declares")
  func issuerIsTheDeclaredHost() throws {
    let url = try #require(URL(string: LicenseIssuer.defaultEndpoint))
    #expect(url.scheme == "https")
    #expect(url.host == LicenseIssuer.host)
  }

  @Test("A flag is read as --flag value or --flag=value, never from the program name")
  func flagParsing() {
    let program = "/usr/local/bin/bluebubbles-server"
    let flag = LicenseIssuer.flag
    #expect(DebugLaunchFlags.value(of: flag, in: [program, flag, "http://a"]) == "http://a")
    #expect(DebugLaunchFlags.value(of: flag, in: [program, "\(flag)=http://b"]) == "http://b")
    #expect(
      DebugLaunchFlags.value(of: flag, in: [program, flag, "http://a", flag, "http://c"])
        == "http://c")
    #expect(DebugLaunchFlags.value(of: flag, in: [program, flag, "--headless"]) == nil)
    #expect(DebugLaunchFlags.value(of: flag, in: [program, "\(flag)="]) == nil)
    #expect(DebugLaunchFlags.value(of: flag, in: [flag, "http://a"]) == nil)
    // A setting of the old name is not the flag.
    #expect(
      DebugLaunchFlags.value(of: flag, in: [program, "--set", "license_endpoint=http://a"]) == nil)
  }

  @Test("A build that does not honor the flags reads none and reports each one given")
  func unhonoredFlags() {
    let arguments = ["bluebubbles-server", UpdateFeed.flag, "file:///tmp/appcast.xml"]
    #expect(DebugLaunchFlags.honored(UpdateFeed.flag, in: arguments, isHonored: false) == nil)
    #expect(
      DebugLaunchFlags.honored(UpdateFeed.flag, in: arguments, isHonored: true)
        == "file:///tmp/appcast.xml")
    #expect(
      DebugLaunchFlags.ignored(EndpointFlags.all, in: arguments, isHonored: false)
        == [UpdateFeed.flag])
    #expect(DebugLaunchFlags.ignored(EndpointFlags.all, in: arguments, isHonored: true).isEmpty)
  }

  @Test("Neither endpoint is a setting, so no file, row or archive can name one")
  func neitherIsASetting() {
    #expect(!Settings.allKeys.contains("update_feed_url"))
    #expect(!Settings.allKeys.contains("license_endpoint"))
  }
}
