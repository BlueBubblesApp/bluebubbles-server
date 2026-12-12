//  NgrokMethod
//  The ngrok tunnel, driven through the managed `ngrok` binary.

import BBBuiltIns
import BBProxy
import BBServiceKit
import BBSettings

enum NgrokMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.ngrok }
  typealias Fields = NgrokFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    guard let path = await host.toolExecutable() else { return await host.toolMissing() }

    let token = await host.own(\.authToken).trimmingCharacters(in: .whitespaces)
    // ngrok refuses to open any tunnel without one, and it says so in output nobody
    // reads. Reported here, where the remedy is a field on this page.
    guard !token.isEmpty else {
      return await host.needsAttention(
        title: "ngrok has no auth token",
        body: "ngrok will not open a tunnel without one. Paste the authtoken "
          + "from your ngrok dashboard on the ngrok page.",
        key: "token-missing"
      )
    }

    return .ready(
      Tunnels.ngrok(
        identifier: host.manifest.id,
        executablePath: path,
        port: await host.forwardedPort(),
        options: NgrokOptions(
          authToken: token,
          region: await host.ownOrDefault(\.region, NgrokOptions.Default.region),
          domain: await host.own(\.customDomain),
          hostHeader: await host.own(\.hostHeader),
          disableInspection: await host.own(\.disableInspection),
          trafficPolicyFile: await host.own(\.trafficPolicyFile),
          verboseLogging: await host.own(\.verboseLogging),
          // Declared on the manifest, so this read is allowed and is on the permissions
          // list. Not an ngrok option; it is a fact about the origin ngrok forwards to.
          originUsesTLS: await host.originUsesTLS()
        ),
        ledger: host.daemonLedger
      ))
  }
}
