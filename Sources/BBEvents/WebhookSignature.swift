//  WebhookSignature
//  HMAC-SHA256 over each webhook delivery, so a receiver can tell a POST from this server
//  apart from one anybody else sent to the same URL.
//
//  A webhook URL is a bearer capability: whoever learns it can post to it. Most receivers
//  are reachable from the internet (a home-automation hook, a serverless function), and the
//  workaround in use today, the server password in the query string, hands that password to
//  every proxy and log in between. A shared secret that never travels fixes both.
//
//  **The scheme, and why it is this one.** Two headers on every signed POST:
//
//      x-bluebubbles-timestamp: <unix seconds>
//      x-bluebubbles-signature: sha256=<lowercase hex HMAC-SHA256(secret, "<timestamp>.<body>")>
//
//  The shape GitHub, Stripe and Slack converged on, so a receiver can verify it with code its
//  author has already seen. The timestamp is INSIDE the signed bytes, which is what lets a
//  receiver refuse a replay: a captured request re-sent an hour later still verifies, and only
//  the timestamp says it is stale. Checking it is the receiver's job; this server cannot.
//
//  **The signature covers the bytes on the wire, not a re-encoding of them.** The body is
//  serialized once, signed, and those same bytes are posted. A receiver that verifies
//  against a re-serialization of its parsed JSON will fail on key order and escaping, and
//  that is the receiver's mistake to fix: the raw body is the only thing both sides agree on.
//
//  The same names and canonicalization as the Electron server's proposal for the same
//  feature, so a receiver written against either verifies against both.
//
//  See `docs/EVENTS.md` § "Signed webhooks".

import BBCore
import Crypto
import Foundation

package enum WebhookSignature {

  /// The header carrying `sha256=<hex>`.
  package static let signatureHeader = "x-bluebubbles-signature"
  /// The header carrying the signing time in Unix seconds, which is part of the signed bytes.
  package static let timestampHeader = "x-bluebubbles-timestamp"

  /// The two headers for one delivery.
  ///
  /// - Parameter timestamp: injectable so a test can pin the signature to a known vector.
  package static func headers(
    secret: String, body: Data, timestamp: Date = Date()
  ) -> [String: String] {
    let seconds = String(Int64(timestamp.timeIntervalSince1970.rounded(.down)))
    return [
      timestampHeader: seconds,
      signatureHeader: "sha256=" + signature(secret: secret, body: body, timestamp: seconds),
    ]
  }

  /// HMAC-SHA256 of `"<timestamp>.<body>"`, lowercase hex.
  static func signature(secret: String, body: Data, timestamp: String) -> String {
    var signed = Data(timestamp.utf8)
    signed.append(UInt8(ascii: "."))
    signed.append(body)
    let mac = HMAC<SHA256>.authenticationCode(
      for: signed, using: SymmetricKey(data: Data(secret.utf8)))
    return mac.hexString()
  }

  /// A new secret: 256 random bits as 64 hex characters.
  ///
  /// Hex rather than base64 so it survives being pasted into a shell, a YAML file or an
  /// environment variable without quoting. The receiver uses it as an opaque string, so the
  /// encoding is the key: it is never decoded back to bytes on either side.
  package static func generateSecret() -> String {
    SymmetricKey(size: .bits256).withUnsafeBytes { $0.hexString() }
  }
}

/// How one webhook target's deliveries are signed.
///
/// `unavailable` is distinct from `unsigned` on purpose: a webhook somebody configured with a
/// secret whose Keychain item cannot be read must NOT fall back to posting unsigned. A
/// receiver that verifies would reject every request with nothing on this side saying why,
/// and one that does not verify would be quietly downgraded. It fails the delivery instead,
/// and the webhooks page shows the reason.
package enum WebhookSigning: Sendable, Equatable, CustomStringConvertible {
  case unsigned
  case secret(String)
  /// A secret is configured and could not be read. The string says why, for the list row.
  case unavailable(String)

  /// Never the secret: this is what a log line or a debugger shows.
  package var description: String {
    switch self {
    case .unsigned: "unsigned"
    case .secret: "signed"
    case .unavailable(let reason): "signing unavailable (\(reason))"
    }
  }
}

/// A delivery refused because the target's signing secret could not be read.
package struct WebhookSigningUnavailable: BBError, Equatable {
  package let reason: String
  package init(reason: String) { self.reason = reason }

  package var code: String { "webhook.signing_unavailable" }
  package var domain: Subsystem { .webhooks }
  package var title: String { "A webhook could not be signed" }
  package var body: String {
    "\(reason). Generate a new secret for this webhook and give it to the endpoint."
  }
}

/// What a create or an update does to a webhook's signing secret. Nil, where one is
/// accepted, leaves it as it is.
package enum WebhookSigningSecretChange: Sendable, Equatable, CustomStringConvertible {
  /// Sign with this secret from now on, replacing any other.
  case set(String)
  /// Stop signing.
  case remove

  /// Never the secret.
  package var description: String {
    switch self {
    case .set: "set"
    case .remove: "remove"
    }
  }
}
