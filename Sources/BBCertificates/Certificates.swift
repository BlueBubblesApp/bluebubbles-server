//  Certificates
//  The self-signed certificate for the HTTPS listener.
//
//  `swift-certificates` is Apple-maintained and the key generation goes through
//  `swift-crypto`, so no key material is produced by hand.
//
//  What this certificate is and is not
//  -----------------------------------
//  It is self-signed, so no client will trust it without being told to. That is fine for its
//  actual job (encrypting a LAN connection between a user's own devices) and it is why the
//  tunnels exist for anything reachable from the internet, since they terminate TLS with a
//  real certificate.
//
//  See `docs/agents/performance.md`.

import BBCore
import Crypto
import Darwin
import Foundation
import Logging
import SwiftASN1
import X509

package enum CertificateError: BBError, Equatable {
  case generationFailed(reason: String)
  case notFound
}

package struct GeneratedCertificate: Sendable {
  /// PEM, for handing to a TLS configuration.
  package let certificatePEM: String
  package let privateKeyPEM: String
  package let notValidAfter: Date

  package init(certificatePEM: String, privateKeyPEM: String, notValidAfter: Date) {
    self.certificatePEM = certificatePEM
    self.privateKeyPEM = privateKeyPEM
    self.notValidAfter = notValidAfter
  }
}

package enum CertificateAuthority {

  /// A year. Long enough not to be a recurring chore, short enough that a leaked key has a
  /// bounded life, and the server regenerates automatically, so expiry costs the user
  /// nothing.
  package static let validity: TimeInterval = 365 * 24 * 60 * 60
  /// Regenerated this far before expiry, so a certificate never actually expires in use.
  package static let renewalWindow: TimeInterval = 30 * 24 * 60 * 60

  /// Generates a self-signed certificate for the given hostnames.
  ///
  /// - Parameter hostnames: Every name and address a client might use. All of them go in
  ///   the SAN extension, because a certificate valid only for the name in its subject
  ///   fails for the IP address a LAN client actually connects to, and modern clients
  ///   ignore the common name entirely.
  package static func selfSigned(
    commonName: String = "BlueBubbles Server",
    hostnames: [String] = [],
    addresses: [String] = [],
    now: Date = Date()
  ) throws -> GeneratedCertificate {
    // P-256 rather than RSA: smaller, faster to generate, and universally supported by
    // anything that speaks modern TLS.
    let key = P256.Signing.PrivateKey()
    let certificateKey = Certificate.PrivateKey(key)

    let name = try DistinguishedName {
      CommonName(commonName)
      OrganizationName("BlueBubbles")
    }

    var alternativeNames: [GeneralName] = hostnames.map { .dnsName($0) }
    // `localhost` is always included: the UI and the helper both reach the server that
    // way, and a certificate without it breaks them on a LAN-only install.
    if !hostnames.contains("localhost") {
      alternativeNames.append(.dnsName("localhost"))
    }
    for address in Array(Set(addresses + ["127.0.0.1"])).sorted() {
      guard let bytes = Self.ipAddressBytes(address) else { continue }
      // An IP SAN is 4 (IPv4) or 16 (IPv6) raw bytes, never the text form: encoding the
      // string would produce a certificate that silently fails to match the address.
      alternativeNames.append(.ipAddress(ASN1OctetString(contentBytes: bytes[...])))
    }

    let notValidAfter = now.addingTimeInterval(validity)

    do {
      let certificate = try Certificate(
        version: .v3,
        serialNumber: Certificate.SerialNumber(),
        publicKey: certificateKey.publicKey,
        // Backdated slightly. A client whose clock is a few minutes behind the
        // server's would otherwise reject a certificate issued moments ago, which is
        // a genuinely baffling failure to debug.
        notValidBefore: now.addingTimeInterval(-3600),
        notValidAfter: notValidAfter,
        issuer: name,
        subject: name,
        signatureAlgorithm: .ecdsaWithSHA256,
        extensions: try Certificate.Extensions {
          Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
          Critical(KeyUsage(digitalSignature: true, keyEncipherment: true))
          try ExtendedKeyUsage([.serverAuth])
          SubjectAlternativeNames(alternativeNames)
        },
        issuerPrivateKey: certificateKey
      )

      return GeneratedCertificate(
        certificatePEM: try certificate.serializeAsPEM().pemString,
        privateKeyPEM: key.pemRepresentation,
        notValidAfter: notValidAfter
      )
    } catch {
      throw CertificateError.generationFailed(reason: String(describing: error))
    }
  }

  /// Whether a certificate should be replaced.
  /// The DNS names and IP addresses a certificate covers.
  ///
  /// Exists so the SAN can be ASSERTED rather than assumed. A certificate whose names are
  /// wrong is indistinguishable from a correct one everywhere except at a client: it parses,
  /// it binds, the server logs success, and every connection fails to verify. The renewal
  /// path dropped the published address for exactly that reason and nothing noticed.
  ///
  /// IP addresses come back in their textual form, matching how they were put in.
  package static func subjectAlternativeNames(certificatePEM: String) throws -> [String] {
    let certificate = try Certificate(pemEncoded: certificatePEM)
    guard let extensions = try certificate.extensions.subjectAlternativeNames else { return [] }
    return extensions.compactMap { name in
      switch name {
      case .dnsName(let value): value
      case .ipAddress(let bytes): Self.textualAddress(bytes)
      default: nil
      }
    }
  }

  /// An ASN.1 SAN IP address as text. Four bytes is IPv4, sixteen is IPv6.
  private static func textualAddress(_ value: ASN1OctetString) -> String? {
    let bytes = Array(value.bytes)
    switch bytes.count {
    case 4: return bytes.map(String.init).joined(separator: ".")
    case 16:
      return stride(from: 0, to: 16, by: 2)
        .map { String(format: "%02x%02x", bytes[$0], bytes[$0 + 1]) }
        .joined(separator: ":")
    default: return nil
    }
  }

  package static func needsRenewal(
    notValidAfter: Date,
    now: Date = Date()
  ) -> Bool {
    notValidAfter.timeIntervalSince(now) < renewalWindow
  }

  /// Checks a certificate and key a person supplied before anything stores them, and
  /// answers when the certificate stops being valid.
  ///
  /// Three questions, each a failure that otherwise surfaces only as a handshake no client
  /// completes, with nothing on the server saying why: is the first `CERTIFICATE` block a
  /// certificate, is there a private key, and is it THE certificate's key. A fourth
  /// refuses one already expired, which binds and then fails every client at once.
  ///
  /// A chain after the leaf is allowed and not inspected: the listener presents it as it
  /// is. The key may be PKCS#8, SEC1 or PKCS#1, and may be preceded by the
  /// `EC PARAMETERS` block `openssl ecparam` writes.
  package static func validate(
    certificatePEM: String, privateKeyPEM: String, now: Date = Date()
  ) throws -> Date {
    let leaf: Certificate
    do {
      guard
        let block = try PEMDocument.parseMultiple(pemString: certificatePEM)
          .first(where: { $0.discriminator == "CERTIFICATE" })
      else {
        throw CertificateValidationError.notACertificate(reason: "it has no CERTIFICATE block")
      }
      leaf = try Certificate(derEncoded: block.derBytes)
    } catch let error as CertificateValidationError {
      throw error
    } catch {
      throw CertificateValidationError.notACertificate(reason: String(describing: error))
    }

    let key: Certificate.PrivateKey
    do {
      guard
        let block = try PEMDocument.parseMultiple(pemString: privateKeyPEM)
          .first(where: { $0.discriminator.hasSuffix("PRIVATE KEY") })
      else {
        throw CertificateValidationError.notAPrivateKey(reason: "it has no PRIVATE KEY block")
      }
      key = try Certificate.PrivateKey(pemDocument: block)
    } catch let error as CertificateValidationError {
      throw error
    } catch {
      throw CertificateValidationError.notAPrivateKey(reason: String(describing: error))
    }

    guard key.publicKey == leaf.publicKey else {
      throw CertificateValidationError.keyDoesNotMatch
    }
    guard leaf.notValidAfter > now else {
      throw CertificateValidationError.expired(leaf.notValidAfter)
    }
    return leaf.notValidAfter
  }

  /// Parses dotted-quad IPv4 into its four bytes.
  static func ipv4Octets(_ address: String) -> [UInt8]? {
    IPv4.octets(address)
  }

  /// Parses an IPv4 (4 bytes) or IPv6 (16 bytes) literal into raw bytes for an `iPAddress` SAN.
  static func ipAddressBytes(_ address: String) -> [UInt8]? {
    if let octets = IPv4.octets(address) { return octets }
    var v6 = in6_addr()
    guard inet_pton(AF_INET6, address, &v6) == 1 else { return nil }
    return withUnsafeBytes(of: &v6) { Array($0) }
  }
}

/// Why supplied TLS material was refused before it was stored. See
/// `CertificateAuthority.validate`.
package enum CertificateValidationError: BBError, Equatable {
  case notACertificate(reason: String)
  case notAPrivateKey(reason: String)
  case keyDoesNotMatch
  case expired(Date)

  package var code: String {
    switch self {
    case .notACertificate: "certificate.not_a_certificate"
    case .notAPrivateKey: "certificate.not_a_private_key"
    case .keyDoesNotMatch: "certificate.key_does_not_match"
    case .expired: "certificate.expired"
    }
  }

  package var domain: Subsystem { .tls }

  package var title: String { "That certificate cannot be used" }

  package var body: String {
    switch self {
    case .notACertificate(let reason):
      "The certificate could not be read: \(reason)"
    case .notAPrivateKey(let reason):
      "The private key could not be read: \(reason)"
    case .keyDoesNotMatch:
      "The private key does not belong to this certificate, so no client could complete a "
        + "connection with them. Choose the key that was issued with it."
    case .expired(let date):
      "This certificate expired on "
        + date.formatted(date: .abbreviated, time: .omitted)
        + ", so every client would refuse it. Renew it with whoever issued it."
    }
  }
}

extension CertificateError {
  package var code: String {
    switch self {
    case .generationFailed: "certificate.generation_failed"
    case .notFound: "certificate.not_found"
    }
  }

  package var domain: Subsystem { .tls }

  package var title: String { "The server's certificate is unavailable" }

  package var body: String {
    switch self {
    case .generationFailed(let reason):
      "A self-signed certificate could not be generated: \(reason)"
    case .notFound:
      "No certificate was found, so this server cannot serve over HTTPS."
    }
  }
}
