//  SchemaProfile
//  What exists in THIS machine's chat.db.
//
//  Apple owns this schema and changes it per release, in both directions. Verified against
//  the dumps in docs/database/samples:
//
//    Sonoma adds 6 message columns  (is_critical, is_kt_verified, is_sos, is_stewie,
//                                    bia_reference_id, fallback_hash)
//    Sequoia adds 6 more            (schedule_state, schedule_type, associated_message_emoji,
//                                    needs_relay, is_pending_satellite_send,
//                                    sent_or_received_off_grid)
//    By macOS 27, the sr_* CloudKit columns Sequoia's dump has on message, chat and
//    attachment are GONE (measured on 27.0.1; with no Tahoe dump, which release dropped
//    them is unmeasured).
//
//  `message_processing_task` is NOT one of them, though the Sequoia dump lacks it: that
//  dump's file of that name holds `recoverable_message_part`, and macOS 27 has the table.
//  No read names it either way (`SchemaProfileWireTests`).
//
//  So a profile cannot be a version number alone, and `SELECT *` is out: a column that
//  vanished takes the query with it. Columns are introspected at runtime and every query
//  names what it wants.
//
//  This also drives the serializer contract: a field absent from the schema must be ABSENT
//  from the JSON, not null. Clients distinguish the two. The introspection itself is
//  `IntrospectedSchema`, which the sticker store uses too, with the opposite answer to what
//  an absent column becomes; its header says why each is right for its wire.
//
//  See `docs/agents/database.md`.

import BBCore
import BBPersistence
import Foundation
import Logging

package struct SchemaProfile: Sendable {

  /// What the file carries, read once at open.
  package let schema: IntrospectedSchema

  package var messageColumns: Set<String> { schema.columns(of: SchemaTable.message.rawValue) }
  package var attachmentColumns: Set<String> {
    schema.columns(of: SchemaTable.attachment.rawValue)
  }

  /// Which scale the date columns use. High Sierra switched chat.db from seconds to
  /// nanoseconds; getting this wrong yields dates that look plausible and are decades off.
  package let dateUnit: AppleTimestamp.Unit

  private let logger = Logger(label: "bluebubbles.schema")

  package init(
    tables: Set<String>,
    messageColumns: Set<String>,
    chatColumns: Set<String>,
    handleColumns: Set<String>,
    attachmentColumns: Set<String>,
    dateUnit: AppleTimestamp.Unit
  ) {
    self.init(
      schema: IntrospectedSchema(
        tables: tables,
        columns: [
          SchemaTable.message.rawValue: messageColumns, SchemaTable.chat.rawValue: chatColumns,
          SchemaTable.handle.rawValue: handleColumns,
          SchemaTable.attachment.rawValue: attachmentColumns,
        ]),
      dateUnit: dateUnit)
  }

  package init(schema: IntrospectedSchema, dateUnit: AppleTimestamp.Unit) {
    self.schema = schema
    self.dateUnit = dateUnit
  }

  /// Introspects the live database.
  ///
  /// Deliberately not derived from the OS version: a restored or migrated database can
  /// disagree with the running system, and the schema is the authority on itself.
  package static func detect(
    in database: ReadOnlyDatabase,
    osMajorVersion: Int
  ) async throws -> SchemaProfile {
    let schema = try await IntrospectedSchema.detect(
      in: database, tables: SchemaTable.allCases.map(\.rawValue))
    guard schema.tables.contains("message"), schema.tables.contains("chat") else {
      throw ReadOnlyDatabaseError.tableMissing("message/chat")
    }

    return SchemaProfile(
      schema: schema,
      // High Sierra is 10.13; macOS 11+ reports its major directly.
      dateUnit: osMajorVersion >= 11 ? .nanoseconds : .seconds
    )
  }

  // MARK: - Capability queries
  //
  // Named after the FEATURE rather than the column, so call sites read as intent and one
  // schema change touches one place.

  /// Ventura introduced edit and unsend.
  package var supportsEditedMessages: Bool {
    messageColumns.contains("date_edited") && messageColumns.contains("date_retracted")
  }

  /// Ventura: a message can have multiple parts, and reactions target one.
  package var supportsMessageParts: Bool { messageColumns.contains("part_count") }

  /// Monterey: Focus-aware delivery.
  package var supportsQuietDelivery: Bool {
    messageColumns.contains("was_delivered_quietly")
      && messageColumns.contains("did_notify_recipient")
  }

  /// High Sierra: richer payloads.
  package var supportsPayloadData: Bool { messageColumns.contains("payload_data") }
  package var supportsMessageSummaryInfo: Bool { messageColumns.contains("message_summary_info") }

  /// Sequoia moved scheduled messages into chat.db.
  package var supportsScheduledMessages: Bool { messageColumns.contains("schedule_state") }

  // MARK: - Column selection

  /// Builds a SELECT list from the requested columns, keeping only those present.
  ///
  /// This is the mechanism that makes one query work across three schema versions, and
  /// the reason we never write `SELECT *`. An absent column is LEFT OUT, never selected as
  /// NULL; see the header.
  package func select(
    _ requested: [String],
    from table: SchemaTable,
    alias: String? = nil
  ) -> String {
    let (list, missing) = schema.select(requested, from: table.rawValue, alias: alias)
    if !missing.isEmpty {
      logger.debug(
        "Columns absent from this schema",
        metadata: [
          "table": .string(table.rawValue),
          "missing": .string(missing.joined(separator: ", ")),
        ])
    }
    return list
  }

  package func has(_ column: String, on table: SchemaTable) -> Bool {
    schema.has(column, on: table.rawValue)
  }
}

package enum SchemaTable: String, Sendable, CaseIterable {
  case message, chat, handle, attachment
}
