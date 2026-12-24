//  AddressExposureTests
//  Plain HTTP over the internet is warned about; plain HTTP that stays local, and HTTPS, are
//  not.

import BlueBubblesAppCore
import Testing

@Suite("Address exposure")
struct AddressExposureTests {

  @Test(
    "Plain HTTP to a host a phone reaches over the internet is warned about",
    arguments: [
      "http://203.0.113.7:1234", "http://example.com", "http://bb.example.com:1234/",
      "http://172.32.0.1", "http://100.128.0.1", "http://[2001:db8::1]:1234",
      "HTTP://example.com",
    ])
  func overTheInternet(_ address: String) {
    #expect(AddressExposure.of(address) == .plainOverInternet)
    #expect(AddressExposure.of(address).warning != nil)
  }

  @Test(
    "Plain HTTP on this Mac, the home network or a tailnet is not",
    arguments: [
      "http://localhost:1234", "http://127.0.0.1:1234", "http://10.0.0.5",
      "http://192.168.1.42:1234", "http://172.16.0.1", "http://172.31.255.254",
      "http://169.254.10.10", "http://100.64.0.1", "http://100.127.255.254",
      "http://my-mac.local:1234", "http://my-mac.tail1234.ts.net", "http://[::1]:1234",
      "http://[fd00::1]:1234", "http://[fe80::1]:1234",
    ])
  func local(_ address: String) {
    #expect(AddressExposure.of(address) == .plainLocal)
    #expect(AddressExposure.of(address).warning == nil)
  }

  @Test(
    "HTTPS, and anything that is not an address, has nothing to warn about",
    arguments: ["https://example.com", "https://203.0.113.7:1234", "", "not a url", "http://"])
  func nothingToWarnAbout(_ address: String) {
    #expect(AddressExposure.of(address) == .encrypted)
  }

  @Test("A host that only looks like a private address is judged on what it is")
  func lookalikes() {
    // A name beginning with a private range's digits is a name, and could resolve anywhere.
    #expect(AddressExposure.of("http://192.168.example.com") == .plainOverInternet)
    #expect(AddressExposure.of("http://10.0.0.256") == .plainOverInternet)
  }
}
