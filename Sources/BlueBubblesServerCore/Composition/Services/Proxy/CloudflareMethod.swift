//  CloudflareMethod
//  Cloudflare quick and named tunnels, driven through the managed `cloudflared` binary.

import BBBuiltIns
import BBCore
import BBProxy
import BBServiceKit
import BBSettings
import Foundation
import Logging

enum CloudflareMethod: ProxyMethod {
  static var manifest: ServiceManifest { BuiltInManifests.cloudflare }
  typealias Fields = CloudflareFields

  static func makeProvider(_ host: ProxyHost<Fields>) async -> ProxyStart {
    guard let path = await host.toolExecutable() else { return await host.toolMissing() }

    let mode =
      CloudflareOptions.Mode(rawValue: await host.ownOrDefault(\.mode, "quick"))
      ?? .quick
    let hostname = await host.own(\.hostname).trimmingCharacters(in: .whitespaces)
    let imported = await host.own(\.configFile).trimmingCharacters(in: .whitespaces)
    if let refusal = missingHostname(mode: mode, hostname: hostname) {
      return await host.needsAttention(title: refusal.title, body: refusal.body, key: refusal.key)
    }
    // Read from the Keychain, because the field is declared `isSecret`, and only once the
    // hostname is known to be there. It goes no further than `CloudflareOptions.environment`.
    let token =
      mode == .token ? await host.own(\.token).trimmingCharacters(in: .whitespaces) : ""
    if let refusal = missingInput(mode: mode, token: token, imported: imported) {
      return await host.needsAttention(title: refusal.title, body: refusal.body, key: refusal.key)
    }

    // Their file when they supplied one; ours otherwise. Never cloudflared's own default
    // location; see `CloudflareConfigFile`.
    let configFile =
      mode == .configuration ? imported : Self.generatedConfigFile(logger: host.logger)
    guard let configFile else {
      return await host.needsAttention(
        title: "Cloudflare's configuration file could not be written",
        body: "This server could not write the empty config.yml it hands cloudflared under "
          + "\(ApplicationSupport.cloudflared.path). Check that the folder is "
          + "writable, then start the tunnel again.",
        key: "config-write"
      )
    }

    return .ready(
      Tunnels.cloudflare(
        identifier: host.manifest.id,
        executablePath: path,
        port: await host.forwardedPort(),
        options: await options(
          host, mode: mode, token: token, hostname: hostname, configFile: configFile),
        ledger: host.daemonLedger
      ))
  }

  /// A step only a person can take before the tunnel can start.
  private struct Refusal {
    let title: String
    let body: String
    let key: String
  }

  /// The hostname a named mode needs, or nil when it has one or the mode needs none.
  private static func missingHostname(mode: CloudflareOptions.Mode, hostname: String) -> Refusal? {
    // Both named modes route a hostname the user owns, and cloudflared never prints it;
    // so without being told, there is nothing to publish to clients. Refusing here beats
    // starting a tunnel whose address this server cannot name.
    if mode != .quick, hostname.isEmpty {
      return Refusal(
        title: "Cloudflare needs the hostname your tunnel uses",
        body: "cloudflared does not report the address of a tunnel you configured "
          + "yourself. Enter it as the Public Hostname on the Cloudflare Tunnel page.",
        key: "hostname-missing"
      )
    }
    return nil
  }

  /// The token or configuration file the chosen mode still needs, or nil when it has it.
  private static func missingInput(
    mode: CloudflareOptions.Mode, token: String, imported: String
  ) -> Refusal? {
    if mode == .token, token.isEmpty {
      return Refusal(
        title: "Cloudflare has no tunnel token",
        body: "Paste the token from your tunnel's page in the Cloudflare Zero "
          + "Trust dashboard on the Cloudflare Tunnel page.",
        key: "token-missing"
      )
    }
    // A file the user pointed at but which is no longer there is reported, not silently
    // swapped for the generated one. Falling back quietly would start a quick tunnel under
    // a configuration the user believes is running theirs, publish a trycloudflare address
    // nobody expects, and give no hint why.
    if mode == .configuration,
      imported.isEmpty || !FileManager.default.isReadableFile(atPath: imported)
    {
      return Refusal(
        title: "The Cloudflare configuration file cannot be read",
        body: imported.isEmpty
          ? "Choose the `config.yml` for your tunnel on the Cloudflare Tunnel page."
          : "This server cannot read \(imported). Choose the file again on the "
            + "Cloudflare Tunnel page, or switch back to a quick tunnel.",
        key: "config-unreadable"
      )
    }
    return nil
  }

  private static func options(
    _ host: ProxyHost<Fields>, mode: CloudflareOptions.Mode, token: String, hostname: String,
    configFile: String
  ) async -> CloudflareOptions {
    CloudflareOptions(
      configFile: configFile,
      mode: mode,
      token: token,
      hostname: hostname,
      transportProtocol: await host.ownOrDefault(
        \.transportProtocol, CloudflareOptions.Default.transportProtocol
      ),
      edgeIPVersion: await host.ownOrDefault(
        \.edgeIPVersion, CloudflareOptions.Default.edgeIPVersion
      ),
      region: await host.ownOrDefault(\.region, CloudflareOptions.Default.region),
      verboseLogging: await host.own(\.verboseLogging),
      // Declared on the manifest, so this read is allowed and is on the permissions list.
      // Not a Cloudflare option and not offered as one; see `CloudflareOptions`.
      originUsesTLS: await host.originUsesTLS()
    )
  }

  /// This service's own cloudflared configuration file, written for this start, or nil
  /// when it could not be.
  ///
  /// Not silent: cloudflared started without it reads `~/.cloudflared/config.yml`, which is the
  /// failure the file exists to prevent, so the caller declines with a notice.
  private static func generatedConfigFile(logger: Logger) -> String? {
    do {
      return try CloudflareConfigFile.write(in: ApplicationSupport.cloudflared)
    } catch {
      logger.warning(
        "Could not write the cloudflared configuration file",
        metadata: ["error": .string(String(describing: error))])
      return nil
    }
  }
}
