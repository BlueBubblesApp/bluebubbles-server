//  ManifestFields
//  The typed handles for each built-in manifest's own fields.
//
//  A service reads its own field by key path into its set (`await host.own(\.region)`
//  through `ProxyHost`, `await scoped.own(\NtfyFields.topic)` elsewhere), so a field that is not
//  declared here is not a property and the read does not compile. Each manifest's form builds
//  its descriptors from the same key paths (`FieldDescriptor(\ZrokFields.accountToken, …)`),
//  so the storage suffix is spelled once, and the manifest names its set (`fields:`), which is
//  how `ManifestValidator` holds the two together in both directions at launch. See
//  `ManifestField` for why each of those is the check it is.
//
//  The handle's type is what the service acts on: `Bool` for a toggle, `Int?` for a number
//  (nil when empty or not an integer, so the service says what unset means), `String` for
//  everything else, as stored. The value a select names (an exposure, a region) is the
//  service's to interpret, because the enum it becomes lives in the module that drives it.
//
//  The audit log's are `AuditLogFields`, beside its manifest.

import BBServiceKit
import Foundation

/// `BuiltInManifests.zrok`.
package struct ZrokFields: ServiceFields {
  package let accountToken: ManifestField<String> = .text("account_token")
  package let reserveTunnel: ManifestField<Bool> = .flag("reserve_tunnel")
  package let reservedName: ManifestField<String> = .text("reserved_name")
  package let reservedToken: ManifestField<String> = .text("reserved_token")
  package let apiEndpoint: ManifestField<String> = .text("api_endpoint")
  package let keepShare: ManifestField<Bool> = .flag("keep_share")
  package let verboseLogging: ManifestField<Bool> = .flag("verbose_logging")
  package init() {}
}

/// `BuiltInManifests.ngrok`.
package struct NgrokFields: ServiceFields {
  package let authToken: ManifestField<String> = .text("auth_token")
  package let customDomain: ManifestField<String> = .text("custom_domain")
  package let region: ManifestField<String> = .text("region")
  package let hostHeader: ManifestField<String> = .text("host_header")
  /// Declared `.toggle(default: true)` and read OFF when unset, as every flag is: the seed
  /// fills it in on first run. `ManifestFieldParseTests` pins both halves.
  package let disableInspection: ManifestField<Bool> = .flag("disable_inspection")
  package let trafficPolicyFile: ManifestField<String> = .text("traffic_policy_file")
  package let verboseLogging: ManifestField<Bool> = .flag("verbose_logging")
  package init() {}
}

/// `BuiltInManifests.cloudflare`.
package struct CloudflareFields: ServiceFields {
  package let mode: ManifestField<String> = .text("mode")
  package let token: ManifestField<String> = .text("token")
  package let configFile: ManifestField<String> = .text("config_file")
  package let hostname: ManifestField<String> = .text("hostname")
  /// `protocol`, which is a keyword.
  package let transportProtocol: ManifestField<String> = .text("protocol")
  package let edgeIPVersion: ManifestField<String> = .text("edge_ip_version")
  package let region: ManifestField<String> = .text("region")
  package let verboseLogging: ManifestField<Bool> = .flag("verbose_logging")
  package init() {}
}

/// `BuiltInManifests.tailscale`.
package struct TailscaleFields: ServiceFields {
  package let authKey: ManifestField<String> = .text("auth_key")
  package let hostname: ManifestField<String> = .text("hostname")
  package let exposure: ManifestField<String> = .text("exposure")
  /// A select of the three ports Funnel serves, read as the number it names.
  package let httpsPort: ManifestField<Int?> = .integer("https_port")
  package let controlURL: ManifestField<String> = .text("control_url")
  package let sendLogs: ManifestField<Bool> = .flag("send_logs")
  package let verboseLogging: ManifestField<Bool> = .flag("verbose_logging")
  package init() {}
}

/// `BuiltInManifests.lan`.
package struct LANFields: ServiceFields {
  package let address: ManifestField<String> = .text("address")
  package init() {}
}

/// `BuiltInManifests.dynamicDNS`.
package struct DynamicDNSFields: ServiceFields {
  package let address: ManifestField<String> = .text("address")
  package init() {}
}

/// `BuiltInManifests.ntfy`. Also the keys the one-time adoption of the old core ntfy settings
/// writes, which is why the composition root names them too.
package struct NtfyFields: ServiceFields {
  package let topic: ManifestField<String> = .text("topic")
  package let server: ManifestField<String> = .text("server")
  package let token: ManifestField<String> = .text("token")
  package let events: ManifestField<String> = .text("events")
  package init() {}
}

/// `BuiltInManifests.mcp`.
package struct MCPFields: ServiceFields {
  /// Who may reach the endpoint: an `MCPExposure` raw value.
  package let exposure: ManifestField<String> = .text("exposure")
  /// Whether the endpoint answers `bluebubbles-server mcp stdio`, the bridge a client that
  /// can only launch a program (Claude Desktop) connects through. Off unless switched on.
  package let allowStdioBridge: ManifestField<Bool> = .flag("allow_stdio_bridge")
  package let allowSending: ManifestField<Bool> = .flag("allow_sending")
  package let sendsPerHour: ManifestField<Int?> = .integer("sends_per_hour")
  /// On unless the field says off: its default is on, and a store that has not been seeded
  /// yet reads as empty, which must not be the quieter answer.
  package let notifyOnSend: ManifestField<Bool> = .flag("notify_on_send", whenUnreadable: true)
  package init() {}
}

/// What identifies the alerts the MCP service raises.
///
/// Here, beside the service's fields, because two modules have to agree on it: the service
/// raises a send's alert under this code, and the app posts a banner for exactly the alerts
/// that carry it. A literal on each side would be two spellings of one identity.
package enum MCPAlertCode {
  /// An assistant sent a message or a reaction, or scheduled a message.
  package static let sent = "mcp.sent"
}
