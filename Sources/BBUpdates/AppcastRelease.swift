//  AppcastRelease
//  What the release pipeline decides about the feed: extending it, and checking an entry.
//
//  Every installed copy finds its next version here, and every failure is silent: a feed that
//  lost its history, a duplicate entry Sparkle picks between arbitrarily, a feed that does not
//  parse back, a length or signature Sparkle refuses. The release looks fine to whoever cut
//  it, and installs stop updating. So the decisions are functions in this module, under
//  test, and `bb-appcast` only parses arguments and reads and writes the files.

import BBCore
import Crypto
import Foundation

/// Why a release step refused to write or to pass a feed.
package enum AppcastReleaseError: BBError, Equatable, LocalizedError {
  /// A feed file exists and could not be read. Never treated as "no feed yet".
  case unreadableFeed(path: String, reason: String)
  /// The rendered feed did not parse back to the entries it was rendered from.
  case renderedFeedDoesNotParse(expected: Int, parsed: Int)
  case missingEntry(shortVersion: String)
  case versionMismatch(shortVersion: String, inFeed: String, built: String)
  case lengthMismatch(inFeed: Int, artifact: Int)
  case invalidSignature(shortVersion: String)
  /// A freshly made signature did not verify against its own key.
  case signatureDoesNotVerify

  package var code: String {
    switch self {
    case .unreadableFeed: "appcast.unreadable_feed"
    case .renderedFeedDoesNotParse: "appcast.rendered_feed_does_not_parse"
    case .missingEntry: "appcast.missing_entry"
    case .versionMismatch: "appcast.version_mismatch"
    case .lengthMismatch: "appcast.length_mismatch"
    case .invalidSignature: "appcast.invalid_signature"
    case .signatureDoesNotVerify: "appcast.signature_does_not_verify"
    }
  }

  package var domain: Subsystem { .updates }
  package var title: String { "The appcast was not written" }

  package var body: String {
    switch self {
    case .unreadableFeed(let path, let reason):
      "\(path) exists and could not be read (\(reason)). Refusing to start a new feed over "
        + "it, which would drop every earlier release."
    case .renderedFeedDoesNotParse(let expected, let parsed):
      "The generated appcast does not parse back to \(expected) items (got \(parsed)). "
        + "Refusing to write it."
    case .missingEntry(let shortVersion):
      "The appcast has no entry for \(shortVersion)."
    case .versionMismatch(let shortVersion, let inFeed, let built):
      "\(shortVersion) carries sparkle:version \(inFeed), but the build is \(built). Sparkle "
        + "compares that against CFBundleVersion and would not offer it."
    case .lengthMismatch(let inFeed, let artifact):
      "Length mismatch: the appcast says \(inFeed) bytes, the artifact is \(artifact). "
        + "Sparkle rejects a size mismatch."
    case .invalidSignature(let shortVersion):
      "The signature on \(shortVersion) does not verify against that public key. Shipped "
        + "installs would silently refuse this update."
    case .signatureDoesNotVerify:
      "The signature did not verify against its own key."
    }
  }

  package var errorDescription: String? { body }
}

package enum AppcastRelease {

  /// The feed a release extends: the one at `url`, or a new one when there is no file.
  ///
  /// ABSENT and UNREADABLE are different answers. Absent is the first release, before the
  /// root `appcast.xml` exists. A file that is there and cannot be read is not: starting a
  /// new feed over it would publish one entry and cut every installed client off from the
  /// history Sparkle uses to say what changed. A file that reads and does not parse throws
  /// the parser's error for the same reason.
  package static func feed(extending url: URL) throws -> Appcast {
    guard FileManager.default.fileExists(atPath: url.path) else {
      return Appcast(
        title: "BlueBubbles Server",
        link: "https://bluebubbles.app",
        description: "Updates for the BlueBubbles Server."
      )
    }
    let data: Data
    do {
      data = try Data(contentsOf: url)
    } catch {
      throw AppcastReleaseError.unreadableFeed(
        path: url.path, reason: DiagnosticText.sentence(for: error))
    }
    return try AppcastParser.parse(data)
  }

  /// What the feed says about a release, apart from what its artifact decides: the length
  /// and the signature, which `entry(for:artifact:signedWith:)` adds.
  package struct Listing: Sendable {
    package var shortVersion: String
    package var version: String
    package var downloadURL: String
    package var publishedAt: Date
    package var releaseNotesHTML: String?
    package var minimumSystemVersion: String
    package var fullReleaseNotesLink: String?
    package var channel: String?

    package init(
      shortVersion: String,
      version: String,
      downloadURL: String,
      publishedAt: Date = Date(),
      releaseNotesHTML: String? = nil,
      minimumSystemVersion: String = "14.0",
      fullReleaseNotesLink: String? = nil,
      channel: String? = nil
    ) {
      self.shortVersion = shortVersion
      self.version = version
      self.downloadURL = downloadURL
      self.publishedAt = publishedAt
      self.releaseNotesHTML = releaseNotesHTML
      self.minimumSystemVersion = minimumSystemVersion
      self.fullReleaseNotesLink = fullReleaseNotesLink
      self.channel = channel
    }
  }

  /// One release's entry, signed over the artifact's bytes and checked against its own key.
  ///
  /// The check is cheap and catches a key loaded from the wrong secret, the one way signing
  /// can go wrong without failing.
  package static func entry(
    for listing: Listing,
    artifact: Data,
    signedWith key: Curve25519.Signing.PrivateKey
  ) throws -> AppcastItem {
    let signature = try AppcastSigning.signature(for: artifact, privateKey: key)
    guard AppcastSigning.isValid(signature: signature, for: artifact, publicKey: key.publicKey)
    else { throw AppcastReleaseError.signatureDoesNotVerify }
    return AppcastItem(
      shortVersion: listing.shortVersion,
      version: listing.version,
      title: listing.shortVersion,
      publishedAt: listing.publishedAt,
      releaseNotesHTML: listing.releaseNotesHTML,
      downloadURL: listing.downloadURL,
      lengthInBytes: artifact.count,
      edSignature: signature,
      minimumSystemVersion: listing.minimumSystemVersion,
      fullReleaseNotesLink: listing.fullReleaseNotesLink,
      channel: listing.channel
    )
  }

  /// `feed` with `item` in it, replacing any entry for the same marketing version.
  ///
  /// Replaced rather than appended: re-running a release for the same version is a normal
  /// thing to do after a failed publish, and two entries for one version make Sparkle's
  /// choice arbitrary. Compared as `SemanticVersion`, so `1.2` and `1.2.0` are one release.
  /// Every other entry is kept: Sparkle uses older ones to say what changed since an
  /// install's version.
  package static func adding(_ item: AppcastItem, to feed: Appcast) -> Appcast {
    var extended = feed
    extended.items.removeAll {
      SemanticVersion($0.shortVersion) == SemanticVersion(item.shortVersion)
    }
    extended.items.append(item)
    return extended
  }

  /// The feed as it will be written, refused unless it parses back to every entry.
  ///
  /// Writing a feed that cannot be read back is the one failure that would reach users, and
  /// it costs nothing to rule out before the file is touched.
  package static func rendered(_ feed: Appcast) throws -> String {
    let rendered = feed.xmlString()
    let reparsed = try AppcastParser.parse(Data(rendered.utf8))
    guard reparsed.items.count == feed.items.count else {
      throw AppcastReleaseError.renderedFeedDoesNotParse(
        expected: feed.items.count, parsed: reparsed.items.count)
    }
    return rendered
  }

  /// The entry for `shortVersion`, checked against the artifact it should describe.
  ///
  /// Named, never taken to be the newest: the newest on the DEFAULT channel is the previous
  /// release whenever the one just added is a beta, so checking that one failed every beta
  /// release and would have passed a stale entry that happened to fit.
  ///
  /// - Parameter version: the `CFBundleVersion` the entry must carry, when given. Sparkle
  ///   compares that, not the marketing version, against the installed build.
  @discardableResult
  package static func verify(
    _ feed: Appcast,
    shortVersion: String,
    version: String? = nil,
    artifact: Data,
    publicKey: Curve25519.Signing.PublicKey
  ) throws -> AppcastItem {
    guard let entry = feed.item(shortVersion: shortVersion) else {
      throw AppcastReleaseError.missingEntry(shortVersion: shortVersion)
    }
    if let version, entry.version != version {
      throw AppcastReleaseError.versionMismatch(
        shortVersion: shortVersion, inFeed: entry.version, built: version)
    }
    guard entry.lengthInBytes == artifact.count else {
      throw AppcastReleaseError.lengthMismatch(
        inFeed: entry.lengthInBytes, artifact: artifact.count)
    }
    guard AppcastSigning.isValid(signature: entry.edSignature, for: artifact, publicKey: publicKey)
    else { throw AppcastReleaseError.invalidSignature(shortVersion: entry.shortVersion) }
    return entry
  }
}
