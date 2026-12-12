//  AddressSelection
//  What a stored listen or publish address means, and which address it comes to now.
//
//  `bind_address` and the Local Network method's `address` each hold one of four things, and
//  the difference is whether the value follows the network:
//
//  - every interface (`0.0.0.0`, `::`, or empty) and loopback (`127.0.0.1`, `::1`), which are
//    not interface addresses and are always there;
//  - an INTERFACE NAME (`en0`), which the pickers store: "my Wi-Fi" is what the person chose,
//    and the address DHCP happened to give it that day was never part of the choice. It comes
//    to whatever IPv4 address the interface holds NOW, so a new lease moves it;
//  - an IP ADDRESS, which is held to the letter: typed with `--set`, or a VPN's, whose
//    interface name is not stable. One this Mac no longer has comes to nothing, and the
//    reader refuses rather than substituting, because the person named that address.
//
//  Storing the address for a picked interface is the failure this prevents: a new lease
//  leaves the listener pinned to an address the Mac no longer has, refused, while the Wi-Fi
//  the person picked is right there with a new one.
//
//  Pure over the interface list it is handed, so a test writes the list out. `SystemInfo`
//  supplies the live one.

import Foundation

package enum AddressSelection: Sendable, Equatable {
  /// Every interface. `0.0.0.0`, `::`, or an empty value.
  case everyInterface(String)
  /// This Mac only. `127.0.0.1` or `::1`.
  case loopback(String)
  /// One interface, by name, wherever its address moves.
  case interface(String)
  /// One address, exactly. Also what any value that is neither an address nor an
  /// interface name becomes, so it is refused as an address this Mac does not have rather
  /// than guessed at.
  case address(String)

  package init(stored: String) {
    let value = stored.trimmingCharacters(in: .whitespaces)
    switch value {
    case "", "0.0.0.0", "::": self = .everyInterface(value)
    case "127.0.0.1", "::1": self = .loopback(value)
    default:
      if Self.isIPAddress(value) {
        self = .address(value)
      } else if Self.isInterfaceName(value) {
        self = .interface(value)
      } else {
        self = .address(value)
      }
    }
  }

  /// The address to bind or publish now, or nil when there is none: an interface with no
  /// IPv4 address, or an address this Mac does not hold.
  ///
  /// - Parameter interfaces: this Mac's addresses with their interfaces, both families,
  ///   as `SystemInfo.interfaces` gives them. An interface comes to its FIRST IPv4 address
  ///   in that order; an address is matched in either family.
  package func resolve(in interfaces: [(name: String, address: String)]) -> String? {
    switch self {
    case .everyInterface(let value): value.isEmpty ? "0.0.0.0" : value
    case .loopback(let value): value
    case .interface(let name):
      interfaces.first { $0.name == name && Self.isIPv4($0.address) }?.address
    case .address(let value):
      interfaces.contains { $0.address == value } ? value : nil
    }
  }

  /// Whether the value names one interface or one address, rather than every interface or
  /// loopback: the cases that can stop existing.
  package var isSpecific: Bool {
    switch self {
    case .interface, .address: true
    case .everyInterface, .loopback: false
    }
  }

  /// What a picker stores for one interface's entry.
  ///
  /// The interface's name, except for a VPN (`utun`, `ipsec`): macOS numbers those in the
  /// order they come up, so `utun3` can be a different VPN after a reboot, while the address
  /// a VPN hands out (Tailscale's `100.x`) is the stable part. There the address is stored,
  /// and held to the letter.
  package static func storedValue(interface name: String, address: String) -> String {
    isRenumbered(name) ? address : name
  }

  /// An interface whose number macOS hands out as it comes up.
  package static func isRenumbered(_ name: String) -> Bool {
    name.hasPrefix("utun") || name.hasPrefix("ipsec")
  }

  // MARK: - Parsing

  private static func isIPAddress(_ value: String) -> Bool {
    isIPv4(value) || isIPv6(value)
  }

  private static func isIPv4(_ value: String) -> Bool {
    var address = in_addr()
    return inet_pton(AF_INET, value, &address) == 1
  }

  private static func isIPv6(_ value: String) -> Bool {
    var address = in6_addr()
    return inet_pton(AF_INET6, value, &address) == 1
  }

  /// A BSD interface name: lowercase letters, then a unit number (`en0`, `bridge100`).
  private static func isInterfaceName(_ value: String) -> Bool {
    guard let firstDigit = value.firstIndex(where: \.isNumber), firstDigit != value.startIndex
    else { return false }
    let letters = value[..<firstDigit]
    let digits = value[firstDigit...]
    return letters.allSatisfy { $0.isASCII && $0.isLowercase }
      && digits.allSatisfy { $0.isASCII && $0.isNumber }
      && value.count <= 15  // IFNAMSIZ less the terminator
  }
}
