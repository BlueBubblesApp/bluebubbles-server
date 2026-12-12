//  LANMethod
//  Local network: no tunnel, this Mac's own address.

import BBBuiltIns
import BBHostInfo
import BBProxy
import BBServiceKit

enum LANMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.lan }
  typealias Fields = LANFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    let port = await host.forwardedPort()
    // A chosen interface or address wins; empty is the automatic pick. Resolved on every
    // CONNECT and every network change rather than captured, so a new lease is published
    // (`LANProxy.networkChanged`) instead of an address this Mac no longer has.
    let chosen = AddressSelection(stored: await host.own(\.address))
    return .ready(
      LANProxy(
        identifier: host.manifest.id,
        port: port,
        addressResolver: {
          publishedAddress(
            for: chosen, interfaces: SystemInfo.interfaces(.ipv4),
            automatic: SystemInfo.primaryIPv4())
        }
      ))
  }

  /// The address handed to clients.
  ///
  /// An interface comes to whatever address it holds now. One with none, or an address this
  /// Mac no longer has, falls back to the automatic pick, as the field's help says:
  /// publishing it would send every client to a server that is not there. A wildcard or
  /// loopback is no address to hand a client at all, so it is automatic too.
  static func publishedAddress(
    for chosen: AddressSelection, interfaces: [(name: String, address: String)],
    automatic: String?
  ) -> String? {
    guard chosen.isSpecific, let address = chosen.resolve(in: interfaces) else {
      return automatic
    }
    return address
  }
}
