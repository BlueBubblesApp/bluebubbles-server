//  Appcast
//  The Sparkle appcast: the feed shipped installs read to discover updates.
//
//  Both directions live here, and deliberately so. The release pipeline WRITES an appcast and
//  `GET /api/v1/server/update/check` READS one; two implementations of the same XML would
//  drift, and the failure mode of that drift is silent: a feed the pipeline considers valid
//  and shipped clients ignore, which nobody notices until users stop receiving updates.
//
//  See `CONTRIBUTING.md`.

import BBCore
import Foundation

/// One release in the feed.
package struct AppcastItem: Sendable, Equatable {
  /// The marketing version: `CFBundleShortVersionString`, such as `1.2.3`.
  package var shortVersion: String
  /// The build number Sparkle actually compares: `CFBundleVersion`. Monotonic.
  package var version: String
  package var title: String
  package var publishedAt: Date
  package var releaseNotesHTML: String?
  package var downloadURL: String
  package var lengthInBytes: Int
  /// Base64 Ed25519 signature over the download's bytes.
  ///
  /// Sparkle refuses an update whose signature does not verify against the public key
  /// baked into the installed app, which is the whole security model: the download is
  /// served over HTTPS from GitHub, but the signature is what proves *we* built it.
  package var edSignature: String
  /// Minimum macOS. Sparkle hides the update from anything older rather than offering an
  /// install that would fail.
  package var minimumSystemVersion: String
  /// Where the whole history lives, for Sparkle's "Version History" button on the
  /// up-to-date alert. The GitHub releases page; one link for every item.
  package var fullReleaseNotesLink: String?
  /// Sparkle's `sparkle:channel`. Nil is the default channel every install reads; a named
  /// one (`beta`) is offered only to installs that opted in. See `Appcast.newestItem`.
  package var channel: String?

  package init(
    shortVersion: String,
    version: String,
    title: String? = nil,
    publishedAt: Date = Date(),
    releaseNotesHTML: String? = nil,
    downloadURL: String,
    lengthInBytes: Int,
    edSignature: String,
    minimumSystemVersion: String = "14.0",
    fullReleaseNotesLink: String? = nil,
    channel: String? = nil
  ) {
    self.fullReleaseNotesLink = fullReleaseNotesLink
    self.channel = channel
    self.shortVersion = shortVersion
    self.version = version
    self.title = title ?? shortVersion
    self.publishedAt = publishedAt
    self.releaseNotesHTML = releaseNotesHTML
    self.downloadURL = downloadURL
    self.lengthInBytes = lengthInBytes
    self.edSignature = edSignature
    self.minimumSystemVersion = minimumSystemVersion
  }
}

package struct Appcast: Sendable, Equatable {
  package var title: String
  package var link: String?
  package var description: String?
  /// Newest first. `newestItem` relies on this ordering being enforced, not assumed.
  package var items: [AppcastItem]

  package init(
    title: String = "BlueBubbles Server",
    link: String? = nil,
    description: String? = nil,
    items: [AppcastItem] = []
  ) {
    self.title = title
    self.link = link
    self.description = description
    self.items = items
  }

  /// The highest version in the feed, on the default channel.
  ///
  /// Compared by `version` (the build number) rather than by position: an appcast that
  /// accumulated items out of order would otherwise offer an older build as the update,
  /// and Sparkle would then refuse to install it, leaving users stuck with no explanation.
  package var newestItem: AppcastItem? { newestItem(allowingChannels: []) }

  /// The highest version an install reading `channels` as well as the default may take.
  ///
  /// The same rule Sparkle applies: an item with no channel is for everyone, an item on a
  /// named channel only for installs that allow it. A beta that is OLDER than the current
  /// release is never offered, because the comparison is by version across both.
  package func newestItem(
    allowingChannels channels: Set<String>,
    compatibleWithOSVersion osVersion: SemanticVersion? = nil
  ) -> AppcastItem? {
    items
      .filter { item in
        guard item.channel.map(channels.contains) ?? true else { return false }
        guard !item.edSignature.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
          return false
        }
        if let osVersion, !item.minimumSystemVersion.isEmpty {
          guard SemanticVersion(item.minimumSystemVersion) <= osVersion else { return false }
        }
        return true
      }
      .max { SemanticVersion($0.version) < SemanticVersion($1.version) }
  }

  /// The entry for one marketing version, on whichever channel it was published.
  ///
  /// What a release checks after adding itself. Not `newestItem`: a beta is on a named
  /// channel, so the newest DEFAULT-channel entry is the previous release.
  package func item(shortVersion: String) -> AppcastItem? {
    let wanted = SemanticVersion(shortVersion)
    return items.first { SemanticVersion($0.shortVersion) == wanted }
  }
}

// MARK: - Writing

extension Appcast {

  /// Renders the feed.
  ///
  /// Hand-written rather than built through a serializer because the namespace prefix
  /// matters: Sparkle looks for `sparkle:` bound to `http://www.andymatuschak.org/xml-namespaces/sparkle`
  /// exactly, and a generator that picked its own prefix would produce a feed that parses
  /// as XML and means nothing to Sparkle.
  package func xmlString() -> String {
    var lines: [String] = [
      #"<?xml version="1.0" encoding="utf-8"?>"#,
      #"<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">"#,
      "    <channel>",
      "        <title>\(Self.escape(title))</title>",
    ]
    if let link { lines.append("        <link>\(Self.escape(link))</link>") }
    if let description {
      lines.append("        <description>\(Self.escape(description))</description>")
    }

    // Newest first, so a client reading the feed top-down sees the current release
    // first even if it does not sort.
    let ordered = items.sorted { SemanticVersion($0.version) > SemanticVersion($1.version) }
    for item in ordered {
      lines.append("        <item>")
      lines.append("            <title>\(Self.escape(item.title))</title>")
      lines.append("            <pubDate>\(Self.rfc822.string(from: item.publishedAt))</pubDate>")
      lines.append("            <sparkle:version>\(Self.escape(item.version))</sparkle:version>")
      lines.append(
        "            <sparkle:shortVersionString>\(Self.escape(item.shortVersion))"
          + "</sparkle:shortVersionString>"
      )
      lines.append(
        "            <sparkle:minimumSystemVersion>\(Self.escape(item.minimumSystemVersion))"
          + "</sparkle:minimumSystemVersion>"
      )
      if let channel = item.channel, !channel.isEmpty {
        lines.append("            <sparkle:channel>\(Self.escape(channel))</sparkle:channel>")
      }
      if let link = item.fullReleaseNotesLink, !link.isEmpty {
        lines.append(
          "            <sparkle:fullReleaseNotesLink>\(Self.escape(link))"
            + "</sparkle:fullReleaseNotesLink>")
      }
      if let notes = item.releaseNotesHTML, !notes.isEmpty {
        // CDATA, not escaped: release notes are HTML and Sparkle renders them. The
        // guard below is what keeps a note containing `]]>` from ending the section
        // early and producing invalid XML.
        lines.append(
          "            <description><![CDATA[\(Self.sanitizeCDATA(notes))]]></description>")
      }
      lines.append("            <enclosure")
      lines.append("                url=\"\(Self.escape(item.downloadURL))\"")
      lines.append("                length=\"\(item.lengthInBytes)\"")
      lines.append("                type=\"application/octet-stream\"")
      lines.append("                sparkle:edSignature=\"\(Self.escape(item.edSignature))\" />")
      lines.append("        </item>")
    }

    lines.append("    </channel>")
    lines.append("</rss>")
    return lines.joined(separator: "\n") + "\n"
  }

  /// RFC 822, which is what RSS requires.
  ///
  /// Locale and time zone are PINNED. Without them the format follows the build machine's
  /// settings, so a release cut on a machine set to French produces `mer.` for Wednesday
  /// and every RSS reader rejects the date.
  package static var rfc822: DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss Z"
    return formatter
  }

  package static func escape(_ value: String) -> String {
    value
      .replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
      .replacingOccurrences(of: "'", with: "&apos;")
  }

  /// Splits any `]]>` so it cannot terminate the CDATA section it sits inside.
  package static func sanitizeCDATA(_ value: String) -> String {
    value.replacingOccurrences(of: "]]>", with: "]]]]><![CDATA[>")
  }
}
