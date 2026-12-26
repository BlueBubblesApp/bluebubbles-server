//  AddressSelectionTests
//  What a stored listen or publish value means, and what it comes to.
//
//  The case that matters is the interface: a picker stores `en0`, DHCP moves its lease, and
//  the value has to come to the NEW address. An address, by contrast, is held to the letter
//  and comes to nothing once this Mac no longer has it. The addresses here are from the
//  documentation ranges, so none of them is anybody's network.

import Testing

@testable import BBHostInfo

@Suite("Address selection")
struct AddressSelectionTests {

  private static let interfaces: [(name: String, address: String)] = [
    (name: "en0", address: "192.0.2.10"),
    (name: "en0", address: "2001:db8::10"),
    (name: "bridge100", address: "198.51.100.1"),
    (name: "utun3", address: "100.64.0.7"),
  ]

  @Test(
    "Each stored spelling parses to what it means",
    arguments: [
      ("", AddressSelection.everyInterface("")),
      ("0.0.0.0", .everyInterface("0.0.0.0")),
      ("::", .everyInterface("::")),
      ("127.0.0.1", .loopback("127.0.0.1")),
      ("::1", .loopback("::1")),
      ("en0", .interface("en0")),
      ("bridge100", .interface("bridge100")),
      ("192.0.2.10", .address("192.0.2.10")),
      ("2001:db8::10", .address("2001:db8::10")),
      // Neither an address nor an interface name: refused as an address this Mac lacks,
      // never guessed at.
      ("localhost", .address("localhost")),
      ("EN0", .address("EN0")),
    ])
  func parses(stored: String, expected: AddressSelection) {
    #expect(AddressSelection(stored: stored) == expected)
  }

  @Test("An interface comes to its first IPv4 address, wherever its lease has moved")
  func interfaceFollowsItsLease() {
    let selection = AddressSelection(stored: "en0")
    #expect(selection.resolve(in: Self.interfaces) == "192.0.2.10")

    let moved: [(name: String, address: String)] = [(name: "en0", address: "192.0.2.77")]
    #expect(selection.resolve(in: moved) == "192.0.2.77")
  }

  @Test("An interface with no IPv4 address comes to nothing, not to its IPv6 one")
  func interfaceWithoutAnAddress() {
    #expect(AddressSelection(stored: "en1").resolve(in: Self.interfaces) == nil)
    let ipv6Only: [(name: String, address: String)] = [(name: "en0", address: "2001:db8::10")]
    #expect(AddressSelection(stored: "en0").resolve(in: ipv6Only) == nil)
  }

  @Test("An address is held to the letter: it comes to itself only while this Mac has it")
  func addressIsHeldExactly() {
    #expect(AddressSelection(stored: "192.0.2.10").resolve(in: Self.interfaces) == "192.0.2.10")
    #expect(AddressSelection(stored: "2001:db8::10").resolve(in: Self.interfaces) == "2001:db8::10")
    #expect(AddressSelection(stored: "192.0.2.99").resolve(in: Self.interfaces) == nil)
  }

  @Test("Every interface and loopback come to themselves, with or without a network")
  func wildcardsAlwaysResolve() {
    #expect(AddressSelection(stored: "").resolve(in: []) == "0.0.0.0")
    #expect(AddressSelection(stored: "0.0.0.0").resolve(in: []) == "0.0.0.0")
    #expect(AddressSelection(stored: "127.0.0.1").resolve(in: []) == "127.0.0.1")
    #expect(!AddressSelection(stored: "0.0.0.0").isSpecific)
    #expect(AddressSelection(stored: "en0").isSpecific)
  }

  /// A VPN's interface is numbered as it comes up, so `utun3` can be another VPN after a
  /// reboot; its address is the stable part.
  @Test("A picker stores an interface's name, and a VPN's address")
  func storedValue() {
    #expect(AddressSelection.storedValue(interface: "en0", address: "192.0.2.10") == "en0")
    #expect(
      AddressSelection.storedValue(interface: "bridge100", address: "198.51.100.1")
        == "bridge100")
    #expect(AddressSelection.storedValue(interface: "utun3", address: "100.64.0.7") == "100.64.0.7")
    #expect(
      AddressSelection.storedValue(interface: "ipsec0", address: "198.51.100.9") == "198.51.100.9")
  }
}
