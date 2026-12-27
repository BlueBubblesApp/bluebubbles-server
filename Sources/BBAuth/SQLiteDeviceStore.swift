//  SQLiteDeviceStore
//  Persistent storage for enrolled token-auth devices, backed by `app.db`'s `paired_client`.
//
//  Without this, `TokenAuthService` falls back to `InMemoryDeviceStore`, so every enrolled
//  device vanishes on server restart and every client has to re-enroll.

import BBCore
import BBPersistence
import Foundation
import GRDB

/// SQLite-backed `DeviceStoring` over the `paired_client` table owned by `AccessControlSchema`.
package actor SQLiteDeviceStore: DeviceStoring {

  private let database: AppDatabase
  private let clock: any BBClock

  package init(database: AppDatabase, clock: any BBClock = SystemClock()) {
    self.database = database
    self.clock = clock
  }

  package func device(clientId: String) async throws -> EnrolledDevice? {
    try await database.read { db in
      try PairedClientRow.fetchOne(db, key: clientId)?.toDevice()
    }
  }

  package func allDevices() async throws -> [EnrolledDevice] {
    try await database.read { db in
      let rows = try PairedClientRow.order(Column("created_at").asc).fetchAll(db)
      return try rows.map { try $0.toDevice() }
    }
  }

  package func save(_ device: EnrolledDevice) async throws {
    let now = clock.now
    try await database.write { db in
      let existingRevokedAt = try PairedClientRow.fetchOne(db, key: device.clientId)?.revokedAt
      let revokedAt: Date? = device.isRevoked ? (existingRevokedAt ?? now) : nil
      let row = try PairedClientRow(from: device, revokedAt: revokedAt)
      try row.save(db)
    }
  }
}

private struct PairedClientRow: Codable, FetchableRecord, PersistableRecord {
  static let databaseTableName = "paired_client"

  var clientId: String
  var deviceId: String?
  var secretHash: String
  var deviceName: String
  var platform: String?
  var scopes: String
  var publicKey: Data?
  var supportedCodecs: String?
  var createdAt: Date
  var lastSeenAt: Date?
  var revokedAt: Date?

  enum CodingKeys: String, CodingKey {
    case clientId = "client_id"
    case deviceId = "device_id"
    case secretHash = "secret_hash"
    case deviceName = "device_name"
    case platform
    case scopes
    case publicKey = "public_key"
    case supportedCodecs = "supported_codecs"
    case createdAt = "created_at"
    case lastSeenAt = "last_seen_at"
    case revokedAt = "revoked_at"
  }

  init(from device: EnrolledDevice, revokedAt: Date?) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .sortedKeys
    self.clientId = device.clientId
    self.deviceId = device.id.rawValue
    self.secretHash = String(decoding: try encoder.encode(device.secret), as: UTF8.self)
    self.deviceName = device.name
    self.platform = device.platform
    let scopeNames = device.scopes.map(\.rawValue).sorted()
    self.scopes = String(decoding: try encoder.encode(scopeNames), as: UTF8.self)
    self.publicKey = device.publicKey
    self.supportedCodecs = String(
      decoding: try encoder.encode(device.supportedCodecs), as: UTF8.self)
    self.createdAt = device.enrolledAt
    self.lastSeenAt = device.lastSeenAt
    self.revokedAt = revokedAt
  }

  func toDevice() throws -> EnrolledDevice {
    let decoder = JSONDecoder()
    let secret = try decoder.decode(SecretHash.self, from: Data(secretHash.utf8))
    let scopeNames = try decoder.decode([String].self, from: Data(scopes.utf8))
    let decodedScopes = Set(scopeNames.compactMap(Scope.init(rawValue:)))
    let codecs =
      if let supportedCodecs {
        try decoder.decode([String].self, from: Data(supportedCodecs.utf8))
      } else {
        [String]()
      }
    return EnrolledDevice(
      id: DeviceID(deviceId ?? clientId),
      clientId: clientId,
      secret: secret,
      name: deviceName,
      platform: platform ?? "unknown",
      scopes: decodedScopes,
      publicKey: publicKey,
      supportedCodecs: codecs,
      enrolledAt: createdAt,
      lastSeenAt: lastSeenAt,
      isRevoked: revokedAt != nil
    )
  }
}
