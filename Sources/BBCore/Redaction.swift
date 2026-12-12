//  Redaction
//  What an address looks like once it is allowed into a log line.
//
//  The log is the one artifact a person pastes into a public issue, so a phone number or
//  an email in it is a leak the moment the report is filed. Fully hiding them makes the log
//  useless for the question it is usually answering ("did the message to THAT chat go
//  out?"), so each is trimmed to what a reader can match against Messages.app and no more:
//  the country code and the last four digits of a phone number, the first two letters and
//  the domain of an email.
//
//  A chat GUID carries an address in its third field (`iMessage;-;+12025550143`), so it
//  gets the same treatment on that field alone; a group GUID (`iMessage;+;chat123`) names
//  a room, not a person, and passes through. A message GUID, an attachment GUID, a room
//  name, a transaction id and an event name are opaque and never need this.
//
//  These are the ONLY forms an address may take in log metadata. `LogRedactionPolicyTests`
//  scans the source for a metadata key that names an address and fails the build when its
//  value is not wrapped here. See `.claude/docs/architecture.md` § Diagnostics.

import Foundation

package enum Redaction {

  /// The ellipsis every redacted form carries, so a reader can tell "redacted" from "short".
  static let mask = "…"

  /// `+12025550143` → `+1…0143`; `someone@example.com` → `so…@example.com`.
  ///
  /// Anything too short to leave a useful remainder (fewer than six characters) becomes
  /// the bare mask: keeping four of five digits would not be redaction.
  package static func address(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespaces)
    if let at = trimmed.lastIndex(of: "@"), at != trimmed.startIndex {
      let local = trimmed[..<at]
      let domain = trimmed[at...]
      return String(local.prefix(2)) + mask + domain
    }
    guard trimmed.count >= 6 else { return mask }

    var prefix = ""
    var digits = Substring(trimmed)
    if digits.first == "+" {
      prefix = "+"
      digits = digits.dropFirst()
      // The country code: one digit, which is what "+1" and "+4…" both leave readable
      // without narrowing a number to its region.
      if let first = digits.first, first.isNumber {
        prefix.append(first)
      }
    }
    return prefix + mask + trimmed.suffix(4)
  }

  /// A chat GUID with its address field redacted; a group GUID or an unparseable string
  /// comes back unchanged.
  package static func chatGUID(_ raw: String) -> String {
    guard let parsed = ChatGUID(raw), !parsed.isGroup else { return raw }
    return "\(parsed.servicePrefix);\(parsed.separator.rawValue);\(address(parsed.address))"
  }

  /// Redacts every URL found INSIDE a larger string.
  ///
  /// For a URL embedded in prose somebody else wrote: a `URLError`'s description carries
  /// `NSErrorFailingURLKey=https://…` with the whole query string in it, and that description
  /// is stored on an alert and printed verbatim into the diagnostic bundle people paste into
  /// chat and issue trackers.
  package static func urls(in text: String) -> String {
    guard text.contains("://") else { return text }
    // A URL runs to the first whitespace or one of the few characters that reliably end one
    // in prose. Deliberately greedy about what it treats as part of the URL: over-redacting
    // a trailing bracket costs nothing, and stopping early would leave the query string.
    let pattern = /[a-zA-Z][a-zA-Z0-9+.-]*:\/\/[^\s"'<>]+/
    var result = ""
    var index = text.startIndex
    for match in text.matches(of: pattern) {
      result += text[index..<match.range.lowerBound]
      result += url(String(text[match.range]))
      index = match.range.upperBound
    }
    result += text[index...]
    return result
  }

  /// Redacts every address and home-directory path found INSIDE a larger string.
  ///
  /// For prose this server did not write: a Private API helper's refusal ("no iMessage
  /// handle for someone@example.com"), an AppleScript error quoting the chat it could not
  /// find, a file-system error naming `/Users/<name>/…`. Those sentences are what a client is
  /// sent, which is right, and what the server logs, which is where an address must not go.
  /// Each address becomes its `address(_:)` form, so the line still says which one; a home
  /// directory keeps everything but the account name.
  ///
  /// Over-redacting is the safe failure. A run of seven or more digits is treated as a phone
  /// number whether or not it is one, because a transaction id that loses its middle costs a
  /// log reader nothing and a phone number that keeps it is the leak.
  package static func identifiers(in text: String) -> String {
    var result = text
    result.replace(/\/Users\/[^\/\s"'`]+/) { _ in "/Users/" + mask }
    result.replace(/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/) { address(String($0.output)) }
    result.replace(/\+?\d[\d\- ().]{5,}\d/) { match in
      let raw = String(match.output)
      return raw.filter(\.isNumber).count >= 7 ? address(raw) : raw
    }
    return result
  }

  /// An error's description with its addresses and home paths redacted: `identifiers(in:)`
  /// over `String(describing:)`, for log metadata whose error came from somebody else's prose.
  package static func error(_ error: any Error) -> String {
    identifiers(in: String(describing: error))
  }

  /// Query-name fragments that mean the value is a credential. Matched as SUBSTRINGS, so
  /// `access_token`, `apiKey`, `X-Auth` and `signature` are all caught by one entry each.
  /// A false positive costs a blanked value in a log; a false negative publishes a secret.
  private static let credentialNameFragments = [
    "password", "passwd", "secret", "token", "key", "auth", "sig", "credential", "session",
    "guid",
  ]

  /// A URL reduced to scheme, host and the FIRST path component, with everything that can
  /// carry a credential gone.
  ///
  /// **The path is a credential too.** A Discord webhook is
  /// `https://discord.com/api/webhooks/<id>/<token>`, Slack's is the same shape, and neither
  /// carries a query string, so blanking named query values alone returns them unredacted.
  /// Clients also put the server password in a webhook's query string. This is not confined
  /// to debug logging: `WebhookSink` logs the URL at WARNING after repeated failures and puts
  /// it in the alert body and the diagnostic context, which `Diagnostics.redactedReport()`
  /// prints into the bundle people paste into chat and issue trackers.
  package static func url(_ raw: String) -> String {
    // A scheme AND a host, or this is not a URL and rewriting it would only mangle it.
    // `URLComponents` happily parses "not a url" as a relative path and then re-serializes
    // it percent-encoded, which is a worse log line than the one we were given.
    guard var components = URLComponents(string: raw),
      components.scheme != nil, components.host != nil
    else { return raw }

    // Userinfo is a credential by construction and identifies nothing.
    components.user = nil
    components.password = nil

    if let items = components.queryItems {
      components.queryItems = items.map { item in
        let name = item.name.lowercased()
        return credentialNameFragments.contains(where: name.contains)
          ? URLQueryItem(name: item.name, value: "***")
          : item
      }
    }

    // The first path component is kept and the rest replaced. `/api/webhooks/<id>/<token>`
    // becomes `/api/...`, which still says which endpoint this is.
    //
    // ASCII in the placeholder on purpose: `percentEncodedPath` traps on a character it
    // would have to encode, so an ellipsis here is a crash in the logging path.
    let segments = components.percentEncodedPath.split(
      separator: "/", omittingEmptySubsequences: true)
    if segments.count > 1 {
      components.percentEncodedPath = "/" + segments[0] + "/..."
    }

    // A fragment is never needed to identify an endpoint and can carry anything.
    if components.fragment != nil { components.percentEncodedFragment = "..." }

    return components.string ?? raw
  }
}
