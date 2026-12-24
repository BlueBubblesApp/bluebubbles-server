//  TLSHostnameTests
//  Which names the generated certificate covers.
//
//  A client connects by the published address, `localhost` or the Mac's Bonjour name, and a
//  certificate that omits the one it used fails verification with nothing on the server side
//  to say why. A name that is not a valid DNS name fails generation outright, so each is
//  cleaned or dropped, never passed through.

import BBCertificates
import Testing

@testable import BBSystem

@Suite("TLS hostname selection")
struct TLSHostnameTests {

  @Test("The published address is included, without scheme or port")
  func publishedAddressIsIncluded() {
    // A certificate valid only for "localhost" is rejected by every client that is not on
    // this machine, which is all of them.
    let names = TLSProvisioning.hostnames(publishedAddress: "https://mac.example.com:1234")
    #expect(names.contains("mac.example.com"))
    #expect(!names.contains { $0.contains(":") })
    #expect(!names.contains { $0.contains("/") })
  }

  @Test("Localhost is always present")
  func localhostAlwaysPresent() {
    #expect(TLSProvisioning.hostnames().contains("localhost"))
  }

  @Test("An empty published address contributes nothing")
  func emptyAddressIsIgnored() {
    let names = TLSProvisioning.hostnames(publishedAddress: "")
    #expect(!names.contains(""))
  }

  /// The bug that made HTTPS fail to start on a default macOS install.
  ///
  /// A SAN dNSName is an ASN.1 IA5String (ASCII only) so one non-ASCII byte makes the
  /// whole certificate unencodable and generation throws. The macOS default computer name
  /// is "<Name>’s MacBook Pro" with a U+2019 apostrophe, so a freshly installed server with
  /// HTTPS switched on could not generate a certificate at all and silently served
  /// plaintext. Nothing in the unit tests could see it; it took booting the server.
  @Test("Every produced hostname is a valid DNS name")
  func hostnamesAreAlwaysValidDNS() {
    let candidates = [
      "Alex’s MacBook Pro",  // the real default, with a smart apostrophe
      "Alex's MacBook Pro",  // and with a straight one
      "café.example.com",
      "🎉.example.com",
      "MAC.EXAMPLE.COM",
      "-leading-hyphen.example.com",
      "trailing-hyphen-.example.com",
      String(repeating: "a", count: 300),
    ]

    for candidate in candidates {
      for name in TLSProvisioning.hostnames(publishedAddress: candidate) {
        #expect(
          name.allSatisfy { $0.isASCII },
          "\(name.debugDescription) from \(candidate.debugDescription) is not ASCII"
        )
        #expect(!name.hasPrefix("-") && !name.hasSuffix("-"))
        #expect(!name.isEmpty)
        #expect(name.count <= 253)
      }
    }
  }

  @Test("A certificate generates for every one of those names")
  func certificateGeneratesForAwkwardNames() throws {
    // The end of the same story: the names have to be usable, not merely well-formed.
    for candidate in ["Alex’s MacBook Pro", "café.example.com", "🎉"] {
      let names = TLSProvisioning.hostnames(publishedAddress: candidate)
      #expect(throws: Never.self) {
        _ = try CertificateAuthority.selfSigned(hostnames: names)
      }
    }
  }

  @Test("The Bonjour name matches what macOS derives")
  func bonjourNameMatchesMacOS() {
    // macOS REMOVES the apostrophe rather than hyphenating it: "Alex's MacBook Pro"
    // resolves as `alexs-macbook-pro.local`, not `alex-s-macbook-pro.local`. Getting it
    // wrong produces a certificate for a name nothing resolves.
    #expect(TLSProvisioning.bonjourName("Alex’s MacBook Pro") == "alexs-macbook-pro")
    #expect(TLSProvisioning.bonjourName("Alex's MacBook Pro") == "alexs-macbook-pro")
    #expect(TLSProvisioning.bonjourName("Mac mini") == "mac-mini")
  }

  @Test("A name with nothing usable in it is dropped, not substituted")
  func unusableNamesAreDropped() {
    // A name nobody can connect by is worth nothing in a certificate, and an invalid one
    // costs the entire certificate.
    #expect(TLSProvisioning.dnsName("🎉") == nil)
    #expect(TLSProvisioning.dnsName("") == nil)
    #expect(TLSProvisioning.dnsName("---") == nil)
  }
}
