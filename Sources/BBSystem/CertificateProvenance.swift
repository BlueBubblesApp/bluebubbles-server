//  CertificateProvenance
//  Where the installed TLS material came from, recorded where a person can read it.
//
//  Both the start's adoption (`TLSProvisioning`) and the migration from an Electron install
//  read the legacy files' marker and write the same two settings rows, so the decision is here,
//  once, below both.

import Foundation

/// Where the installed TLS material came from.
///
/// The Electron server encodes this by a file's ABSENCE: `Certs/expiration.txt` is written
/// only when it generated the certificate, so no file means the user installed their own and
/// it must never be regenerated. Correct, unreadable, and impossible to carry into the
/// Keychain, which has no files.
///
/// Anything unrecognized, including absent, reads as `.imported`. That is the fail-safe
/// direction: the cost of wrongly believing a certificate is the user's is that a self-signed
/// one is never renewed and eventually expires loudly. The cost of the opposite is silently
/// replacing a certificate somebody paid for.
package enum TLSCertificateOrigin: String, Sendable, Equatable, CaseIterable {
  case selfSigned = "self-signed"
  case imported

  package init(rawValue: String) {
    switch rawValue {
    case Self.selfSigned.rawValue: self = .selfSigned
    default: self = .imported
    }
  }
}

/// What adopting certificate FILES records about where they came from: one decision for the
/// two paths that adopt them, the start (`TLSProvisioning`) and the migration
/// (`MigrationRunner`), which had come apart on whether to overwrite a record that exists.
package enum CertificateProvenance {

  /// The origin and expiry to record, or nil when an origin is already recorded.
  ///
  /// An existing record wins: one written by the import view or an earlier run is better
  /// evidence than files that may predate both. "Recorded" is the ORIGIN, not the expiry: an
  /// imported certificate records an expiry of 0, so asking for a positive expiry could not
  /// see one, and replaced the user's own certificate's record with whatever the files said.
  ///
  /// The marker file's absence means "the user installed this", so absent is `.imported`,
  /// the value that stops the renewer touching it.
  package static func toRecord(marker: Date?, recordedOrigin: String)
    -> (origin: TLSCertificateOrigin, expiresAt: Int)?
  {
    guard recordedOrigin.isEmpty else { return nil }
    return (
      marker == nil ? .imported : .selfSigned,
      marker.map { Int($0.timeIntervalSince1970) } ?? 0
    )
  }
}
