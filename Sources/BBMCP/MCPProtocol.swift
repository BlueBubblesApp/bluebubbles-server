//  MCPProtocol
//  The protocol revisions this server speaks, and the names the protocol gives things.
//
//  Two eras share one endpoint. The MODERN era (2026-07-28) has no handshake and no session:
//  every request states its version and capabilities in `params._meta` and mirrors them in
//  headers, and every result says what kind of result it is. The LEGACY era (2025-11-25 and
//  2025-06-18) opens with `initialize`. Both are served statelessly, which the legacy
//  revisions allow: a session id is something a server MAY assign, and this one does not.
//
//  2025-03-26 is not offered. It required a server to accept batches, and serving it buys
//  only clients that predate June 2025.
//
//  The keys here are the specification's spelling, camelCase included. They are not this
//  server's to restyle; the keys a tool invents are snake_case and are in `MCPReadTools`.

import BBCore
import Foundation

/// Which framing a request is answered in.
package enum MCPEra: String, Sendable, Equatable {
  case modern
  case legacy
}

package enum MCPProtocolVersion {
  package static let modern = ["2026-07-28"]
  /// Newest first: the first is what an `initialize` asking for anything else is answered with.
  package static let legacy = ["2025-11-25", "2025-06-18"]
  package static let supported = modern + legacy

  /// The era a declared version belongs to, or nil for one this server does not speak.
  static func era(of version: String) -> MCPEra? {
    if modern.contains(version) { return .modern }
    if legacy.contains(version) { return .legacy }
    return nil
  }
}

enum MCPMetaKey {
  static let protocolVersion = "io.modelcontextprotocol/protocolVersion"
  static let clientCapabilities = "io.modelcontextprotocol/clientCapabilities"
  static let serverInfo = "io.modelcontextprotocol/serverInfo"
}

enum MCPHeader {
  static let protocolVersion = "mcp-protocol-version"
  static let method = "mcp-method"
  static let name = "mcp-name"

  /// A header value as the client meant it: the Base64 sentinel form decoded, anything else
  /// as written. Nil for a sentinel that does not decode, which matches nothing.
  static func decoded(_ value: String) -> String? {
    let prefix = "=?base64?"
    let suffix = "?="
    guard value.hasPrefix(prefix), value.hasSuffix(suffix),
      value.count >= prefix.count + suffix.count
    else { return value }
    let encoded = String(value.dropFirst(prefix.count).dropLast(suffix.count))
    guard let data = Data(base64Encoded: encoded) else { return nil }
    return String(data: data, encoding: .utf8)
  }

  /// A value as a client sends it: as written when it is printable ASCII with no space at
  /// either end, and otherwise in the Base64 sentinel form `decoded` reads back.
  static func encoded(_ value: String) -> String {
    let plain =
      value.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) }
      && value.first != " " && value.last != " "
    guard !plain else { return value }
    return "=?base64?" + Data(value.utf8).base64EncodedString() + "?="
  }
}

enum MCPMethod {
  static let initialize = "initialize"
  static let discover = "server/discover"
  static let ping = "ping"
  static let toolsList = "tools/list"
  static let toolsCall = "tools/call"
  static let eventsList = "events/list"
  static let eventsPoll = "events/poll"
  static let promptsList = "prompts/list"
  static let promptsGet = "prompts/get"

  /// The methods whose `Mcp-Name` header repeats `params.name`.
  static let named: Set<String> = [toolsCall, eventsPoll, promptsGet]
}
