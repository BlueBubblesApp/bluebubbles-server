//  ServerInfoResponse
//  The `GET /api/v1/server/info` payload, as a value rather than a dictionary literal.
//
//  This is the first route every client calls and what it branches on to decide which
//  features to offer, so its field set IS an API. As an inline `[String: JSONValue]` inside a
//  handler it would be neither reviewable nor testable: a missing field, a hardcoded
//  `null` or an invented key has nothing to be compared against.
//
//  Modeling it makes the contract a thing that exists. `ServerInfoParityTests` builds one of
//  these and asserts its keys equal an independent transcription of Node's
//  `ServerMetadataResponse`, which needs no server, no database and no network.
//
//  See `.claude/docs/decisions/compatibility.md`.

import BBCore
import BBSerialization
import Foundation

package struct ServerInfoResponse: Sendable, Equatable {

  package var computerIdentifier: String
  package var osVersion: String
  package var serverVersion: String
  package var privateAPIEnabled: Bool
  package var proxyService: String
  package var helperConnected: Bool
  package var icloudAccount: String?
  package var iMessageAccount: String?
  package var timeSync: Double?
  package var localIPv4: [String]
  package var localIPv6: [String]

  package init(
    computerIdentifier: String,
    osVersion: String,
    serverVersion: String,
    privateAPIEnabled: Bool,
    proxyService: String,
    helperConnected: Bool,
    icloudAccount: String? = nil,
    iMessageAccount: String? = nil,
    timeSync: Double? = nil,
    localIPv4: [String] = [],
    localIPv6: [String] = []
  ) {
    self.computerIdentifier = computerIdentifier
    self.osVersion = osVersion
    self.serverVersion = serverVersion
    self.privateAPIEnabled = privateAPIEnabled
    self.proxyService = proxyService
    self.helperConnected = helperConnected
    self.icloudAccount = icloudAccount
    self.iMessageAccount = iMessageAccount
    self.timeSync = timeSync
    self.localIPv4 = localIPv4
    self.localIPv6 = localIPv6
  }

  /// The wire shape.
  ///
  /// Note what is NOT conditional: a field whose value is unknown is emitted as `null`, never
  /// omitted. To a client those are different answers: `undefined` reads as "this server is
  /// too old to tell me" and `null` as "there is no iCloud account", and the fixture harness
  /// asserts key presence for exactly that reason.
  package func json() -> JSONValue { .object(fields()) }

  /// The fields, keyed. Exposed separately because the one thing allowed to extend this
  /// response (the codec advertisement, and only when a non-legacy codec is enabled)
  /// merges into it, and unwrapping a `.object` back out to do that would be silly.
  package func fields() -> [String: JSONValue] {
    [
      "computer_id": .string(computerIdentifier),
      "os_version": .string(osVersion),
      "server_version": .string(serverVersion),
      "private_api": .bool(privateAPIEnabled),
      "proxy_service": .string(proxyService),
      "helper_connected": .bool(helperConnected),
      "detected_icloud": icloudAccount.map(JSONValue.string) ?? .null,
      "detected_imessage": iMessageAccount.map(JSONValue.string) ?? .null,
      "macos_time_sync": timeSync.map(JSONValue.double) ?? .null,
      // Always arrays. A host with no routable IPv6 is ordinary, and returning null
      // there breaks every client that iterates the list without a guard.
      "local_ipv4s": .array(localIPv4.map(JSONValue.string)),
      "local_ipv6s": .array(localIPv6.map(JSONValue.string)),
    ]
  }
}
