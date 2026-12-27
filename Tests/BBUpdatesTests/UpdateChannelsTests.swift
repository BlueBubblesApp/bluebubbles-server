//  UpdateChannelsTests
//  Pre-release builds automatically follow their own update track and graduate toward stable.

import BBCore
import BBTestCore
import BBUpdates
import Foundation
import Testing

@Suite("UpdateChannels")
struct UpdateChannelsTests {

  @Test("stable build reads no named channels unless beta updates are enabled")
  func stableBuild() {
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0", receiveBetaUpdates: false).isEmpty)
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0", receiveBetaUpdates: true)
        == ["beta", "rc"])
  }

  @Test("beta build automatically reads beta and rc without requiring the beta toggle")
  func betaBuild() {
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-beta.1", receiveBetaUpdates: false)
        == ["beta", "rc"])
    #expect(
      UpdateChannels.allowed(currentVersion: "v2.0.0-BETA.2", receiveBetaUpdates: false)
        == ["beta", "rc"])
  }

  @Test("alpha build reads alpha, beta, and rc so it graduates through the ladder")
  func alphaBuild() {
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-alpha.1", receiveBetaUpdates: false)
        == ["alpha", "beta", "rc"])
  }

  @Test("rc build reads rc only unless beta updates are explicitly enabled")
  func rcBuild() {
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-rc.1", receiveBetaUpdates: false)
        == ["rc"])
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-rc.1", receiveBetaUpdates: true)
        == ["beta", "rc"])
  }

  @Test("custom pre-release tracks stay on their own track")
  func customTrack() {
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-canary.1", receiveBetaUpdates: false)
        == ["canary"])
    #expect(
      UpdateChannels.allowed(currentVersion: "2.0.0-canary.1", receiveBetaUpdates: true)
        == ["canary", "beta", "rc"])
  }

  @Test("development marker is not treated as a named release track")
  func developmentMarker() {
    #expect(
      UpdateChannels.allowed(
        currentVersion: AppVersion.developmentMarker, receiveBetaUpdates: false
      ).isEmpty)
    #expect(
      UpdateChannels.allowed(
        currentVersion: AppVersion.developmentMarker, receiveBetaUpdates: true
      ) == ["beta", "rc"])
  }

  @Test("beta build receives newer betas and ignores alphas on the same feed")
  func checkerFollowsActiveTrack() async throws {
    let appcast = Appcast(items: [
      AppcastItem(
        shortVersion: "2.0.0-alpha.5",
        version: "500",
        publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
        downloadURL: "https://example.com/BlueBubbles-2.0.0-alpha.5.dmg",
        lengthInBytes: 2048,
        edSignature: "sig",
        channel: "alpha"
      ),
      AppcastItem(
        shortVersion: "2.0.0-beta.2",
        version: "450",
        publishedAt: Date(timeIntervalSince1970: 1_700_000_000),
        downloadURL: "https://example.com/BlueBubbles-2.0.0-beta.2.dmg",
        lengthInBytes: 2048,
        edSignature: "sig",
        channel: "beta"
      ),
    ])
    let feedData = Data(appcast.xmlString().utf8)

    let betaChecker = UpdateChecker(
      feedURL: "https://example.invalid/appcast.xml",
      currentVersion: "2.0.0-beta.1",
      allowedChannels: UpdateChannels.allowed(
        currentVersion: "2.0.0-beta.1", receiveBetaUpdates: false),
      transport: FakeHTTPTransport(status: 200, body: feedData)
    )
    let betaResult = try await betaChecker.check()
    #expect(betaResult.isAvailable)
    #expect(betaResult.item?.shortVersion == "2.0.0-beta.2")

    let alphaChecker = UpdateChecker(
      feedURL: "https://example.invalid/appcast.xml",
      currentVersion: "2.0.0-alpha.1",
      allowedChannels: UpdateChannels.allowed(
        currentVersion: "2.0.0-alpha.1", receiveBetaUpdates: false),
      transport: FakeHTTPTransport(status: 200, body: feedData)
    )
    let alphaResult = try await alphaChecker.check()
    #expect(alphaResult.isAvailable)
    #expect(alphaResult.item?.shortVersion == "2.0.0-alpha.5")
  }
}
