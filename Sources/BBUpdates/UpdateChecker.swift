//  UpdateChecker
//  Backs `GET /api/v1/server/update/check`.
//
//  The response shape is FROZEN: `available`, `current`, and a `metadata` object that is
//  explicitly `null` when there is nothing to offer, not absent. Clients read all four
//  metadata fields. See `CONTRIBUTING.md`: Sparkle replaces the update mechanism, and
//  this endpoint keeps returning what it always returned.

import BBCore
import BBHTTPClient
import Foundation
import Logging

/// What the hosting app is doing about an update it has already found.
///
/// Reported on `GET /server/update/check` as `install`, so a client that asked for the
/// install (or one that opens the app the morning after a scheduled one) sees "downloading"
/// or "scheduled for 3am" rather than the same "available" it saw before it asked.
package enum UpdateInstallState: Sendable, Equatable {
  case downloading(version: String)
  case scheduled(version: String, at: Date)
  case installing(version: String)

  package var version: String {
    switch self {
    case .downloading(let v), .scheduled(let v, _), .installing(let v): v
    }
  }

  package var json: JSONValue {
    var object = JSONObjectBuilder()
    object.set("version", .string(version))
    switch self {
    case .downloading:
      object.set("state", .string("downloading"))
    case .scheduled(_, let at):
      object.set("state", .string("scheduled"))
      // Epoch milliseconds, like every other date the API sends except `release_date`.
      object.set("scheduled_for", .int64(at.epochMilliseconds(rounded: .toNearestOrAwayFromZero)))
    case .installing:
      object.set("state", .string("installing"))
    }
    return object.build()
  }
}

package struct UpdateCheckResult: Sendable, Equatable {
  package let isAvailable: Bool
  package let currentVersion: String
  package let item: AppcastItem?
  /// Additive to the frozen v1 shape; see `json`.
  package var install: UpdateInstallState?

  package init(
    isAvailable: Bool, currentVersion: String, item: AppcastItem?,
    install: UpdateInstallState? = nil
  ) {
    self.isAvailable = isAvailable
    self.currentVersion = currentVersion
    self.item = item
    self.install = install
  }

  /// The wire shape, unchanged from the Electron server.
  package var json: JSONValue {
    var object = JSONObjectBuilder()
    object.set("available", .bool(isAvailable))
    object.set("current", .string(currentVersion))
    // ADDITIVE, and listed in `acceptedDifferences`: the reference had no notion of an
    // install in progress, so it had no field. Explicit null when nothing is pending, for
    // the same reason `metadata` is.
    object.setOrNull("install", install.map(\.json))

    guard isAvailable, let item else {
      // Explicit null, not omitted. A strict client distinguishes the two, and the
      // current server emits null here.
      object.setOrNull("metadata", nil)
      return object.build()
    }

    var metadata = JSONObjectBuilder()
    metadata.set("version", .string(item.shortVersion))
    // ISO 8601 here specifically, matching electron-updater's `releaseDate`. Note this
    // is the ONE date on the wire that is not epoch milliseconds; the rest of the API
    // uses those, and changing this one to match would break the clients that parse it.
    metadata.set("release_date", .string(ISO8601DateFormatter().string(from: item.publishedAt)))
    metadata.set("release_name", .string(item.title))
    metadata.setOrNull("release_notes", item.releaseNotesHTML.map(JSONValue.string))
    object.set("metadata", metadata.build())

    return object.build()
  }
}

/// The public pages a person is sent to read about a release.
package enum ReleasePages {
  package static let history = "https://github.com/BlueBubblesApp/bluebubbles-server/releases"
  /// The notes for one release, by the tag the workflow cuts: `v` plus the version.
  package static func notes(forVersion version: String) -> String {
    "\(history)/tag/v\(version)"
  }
}

/// Fetches and evaluates the appcast.
package struct UpdateChecker: Sendable {

  /// Where shipped installs look. Overridable so tests do not reach the network and a
  /// beta channel can point elsewhere.
  package static let defaultFeedURL =
    "https://raw.githubusercontent.com/BlueBubblesApp/bluebubbles-server/appcast/appcast.xml"

  private let feedURL: String
  private let currentVersion: String
  /// Named channels this install reads besides the default. Resolved through `UpdateChannels`,
  /// the same set the app hands Sparkle, so the API and the installer agree.
  private let allowedChannels: Set<String>
  /// Handed in by whoever composes the checker, so a test never reaches the network.
  private let transport: any HTTPTransport
  private let logger: Logger

  package init(
    feedURL: String = UpdateChecker.defaultFeedURL,
    currentVersion: String,
    allowedChannels: Set<String> = [],
    transport: any HTTPTransport,
    logger: Logger = Logger(label: "bluebubbles.updates")
  ) {
    self.feedURL = feedURL
    self.currentVersion = currentVersion
    self.allowedChannels = allowedChannels
    self.transport = transport
    self.logger = logger
  }

  package func check() async throws -> UpdateCheckResult {
    let appcast: Appcast
    do {
      appcast = try AppcastParser.parse(try await fetchFeed())
    } catch {
      logger.warning(
        "Update check failed",
        metadata: ["error": .string(String(describing: error))])
      throw error
    }

    let os = ProcessInfo.processInfo.operatingSystemVersion
    let currentOS = SemanticVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")
    guard
      let newest = appcast.newestItem(
        allowingChannels: allowedChannels, compatibleWithOSVersion: currentOS)
    else {
      logger.debug("Checked for updates; the feed lists no release")
      return UpdateCheckResult(
        isAvailable: false, currentVersion: currentVersion, item: nil
      )
    }

    // Compared numerically. String comparison would report 1.9.0 as newer than 1.10.0
    // and leave a server unpatched with no symptom. See SemanticVersion.
    let available = SemanticVersion(newest.shortVersion) > SemanticVersion(currentVersion)
    logger.debug(
      "Checked for updates",
      metadata: [
        "current": .string(currentVersion),
        "latest": .string(newest.shortVersion),
        "available": .stringConvertible(available),
      ])
    return UpdateCheckResult(
      isAvailable: available,
      currentVersion: currentVersion,
      item: available ? newest : nil
    )
  }

  private func fetchFeed() async throws -> Data {
    guard let url = URL(string: feedURL), HTTPRequest.isSecureOrDebugLoopback(url) else {
      throw AppcastParser.ParseError.malformedXML("bad feed URL: \(feedURL)")
    }
    let response = try await transport.send(
      HTTPRequest(
        url: url,
        // Short. This backs a synchronous-looking API call, and a client waiting on an
        // update check is a client whose UI is stuck.
        timeout: .seconds(15),
        redirects: .followDroppingCredentialsOffHost,
        // The feed keeps every release's notes, so it grows; this is room for years of them,
        // and still a bound on what a wrong URL can make the server hold.
        maximumResponseBytes: 16 * 1024 * 1024))
    // The status, before the body is read as a feed. A 503 page or a 404 was handed to the
    // XML parser and reported as "malformed XML", which sent people looking at the feed's
    // contents for a problem that was the host's.
    guard response.isSuccess else { throw FeedUnavailable(status: response.status) }
    return response.body
  }
}

/// The update feed answered, and not with a feed.
package struct FeedUnavailable: BBError, Equatable {
  package let status: Int
  package var code: String { "updates.feed_unavailable" }
  package var domain: Subsystem { .updates }
  package var title: String { "The update feed could not be read" }
  package var body: String { "The update feed answered with HTTP \(status) rather than a feed." }
}
