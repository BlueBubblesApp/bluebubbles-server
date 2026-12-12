//  RowMapping
//  Each chat.db row type read from a statement's cells.
//
//  The types are `BBIMessageModel`'s, so a module that only reads a row can name one without
//  linking GRDB or a reader. Building one from cells is this module's, because the cells come
//  from a statement only a reader runs: each initializer here is the one place its type's
//  columns are named, and it hands them to the type's package-visible memberwise initializer.
//
//  An optional is NOT a statement about the schema (see the header of `Rows.swift`): a
//  column only some schemas have is read through `schemaColumn`, which records whether the
//  statement selected it, and the serializer emits its key exactly when it did.

import BBCore
import BBIMessageModel
import BBPersistence
import Foundation
import GRDB

extension RowSource {
  /// Messages' own database. A bad cell is logged with its row's `ROWID` when the result
  /// carries one.
  static let chatDatabase = RowSource(
    file: "chat.db", summary: "the message database", keyColumn: "ROWID")
}

extension MessageFingerprint {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) {
    self.init(
      date: AppleTimestamp.column(r.optional("date"), unit: dateUnit),
      dateRead: AppleTimestamp.column(r.optional("date_read"), unit: dateUnit),
      dateDelivered: AppleTimestamp.column(r.optional("date_delivered"), unit: dateUnit),
      datePlayed: AppleTimestamp.column(r.optional("date_played"), unit: dateUnit),
      dateEdited: AppleTimestamp.column(r.optional("date_edited"), unit: dateUnit),
      dateRetracted: AppleTimestamp.column(r.optional("date_retracted"), unit: dateUnit),
      didNotifyRecipient: r.boolIfPresent("did_notify_recipient"),
      error: r.optional("error") ?? 0,
      associatedMessageType: r.optional("associated_message_type") ?? 0)
  }
}

extension MessageFingerprintRow {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) throws {
    self.init(
      rowID: try r.required("ROWID"),
      guid: try r.required("guid"),
      fingerprint: MessageFingerprint(r, dateUnit: dateUnit))
  }
}

extension ChatReadMark {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) throws {
    self.init(
      rowID: try r.required("ROWID"),
      guid: try r.required("guid"),
      lastRead: AppleTimestamp(
        rawValue: try r.required("last_read_message_timestamp"), unit: dateUnit))
  }
}

extension IMessageRow {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) throws {
    self.init(
      rowID: try r.required("ROWID"),
      guid: try r.required("guid"),
      text: r.optional("text"),
      attributedBody: r.optional("attributedBody"),
      subject: r.optional("subject"),
      handleID: r.optional("handle_id"),
      otherHandle: r.optional("other_handle"),
      country: r.optional("country"),
      service: r.optional("service"),
      error: r.optional("error") ?? 0,
      date: AppleTimestamp.column(r.optional("date"), unit: dateUnit),
      dateRead: AppleTimestamp.column(r.optional("date_read"), unit: dateUnit),
      dateDelivered: AppleTimestamp.column(r.optional("date_delivered"), unit: dateUnit),
      datePlayed: AppleTimestamp.column(r.optional("date_played"), unit: dateUnit),
      timeExpressiveSendPlayed: AppleTimestamp.column(
        r.optional("time_expressive_send_played"), unit: dateUnit
      ),
      isDelivered: r.bool("is_delivered"),
      isFromMe: r.bool("is_from_me"),
      isRead: r.bool("is_read"),
      isSent: r.bool("is_sent"),
      isEmpty: r.bool("is_empty"),
      isDelayed: r.bool("is_delayed"),
      isAutoReply: r.bool("is_auto_reply"),
      isSystemMessage: r.bool("is_system_message"),
      isServiceMessage: r.bool("is_service_message"),
      isForward: r.bool("is_forward"),
      isArchived: r.bool("is_archive"),
      isAudioMessage: r.bool("is_audio_message"),
      isPlayed: r.bool("is_played"),
      isCorrupt: r.bool("is_corrupt"),
      isSpam: r.bool("is_spam"),
      isExpirable: r.bool("is_expirable"),
      hasDDResults: r.bool("has_dd_results"),
      wasDataDetected: r.bool("was_data_detected"),
      wasDeduplicated: r.bool("was_deduplicated"),
      cacheHasAttachments: r.bool("cache_has_attachments"),
      cacheRoomnames: r.optional("cache_roomnames"),
      itemType: r.optional("item_type") ?? 0,
      groupTitle: r.optional("group_title"),
      groupActionType: r.optional("group_action_type") ?? 0,
      shareStatus: r.optional("share_status"),
      shareDirection: r.optional("share_direction"),
      balloonBundleID: r.optional("balloon_bundle_id"),
      expressiveSendStyleID: r.optional("expressive_send_style_id"),
      associatedMessageGUID: r.optional("associated_message_guid"),
      associatedMessageType: r.optional("associated_message_type") ?? 0,
      associatedMessageEmoji: r.optional("associated_message_emoji"),
      scheduleType: r.optional("schedule_type") ?? 0,
      scheduleState: r.optional("schedule_state") ?? 0,
      threadOriginatorGUID: r.optional("thread_originator_guid"),
      threadOriginatorPart: r.optional("thread_originator_part"),
      replyToGUID: r.optional("reply_to_guid"),
      schemaVariant: SchemaVariant(
        payloadData: r.schemaColumn("payload_data"),
        messageSummaryInfo: r.schemaColumn("message_summary_info"),
        dateEdited: r.schemaDate("date_edited", unit: dateUnit),
        dateRetracted: r.schemaDate("date_retracted", unit: dateUnit),
        partCount: r.schemaColumn("part_count"),
        wasDeliveredQuietly: r.schemaFlag("was_delivered_quietly"),
        didNotifyRecipient: r.schemaFlag("did_notify_recipient")))
  }
}

extension ChatRow {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) throws {
    self.init(
      rowID: try r.required("ROWID"),
      guid: try r.required("guid"),
      // `style` is nullable in every sampled schema (`docs/database/samples/*/chat.sql`), and a
      // NULL is read as a direct chat. That is a DIVERGENCE: the reference passes the column
      // through (`style: chat.style`, from a column it declares `nullable: true`), so it would
      // emit `style: null`. 45 is kept because everything here branches on `isGroup`,
      // and a chat that does not say it is a group is handled as a direct one throughout.
      // `RowLiteralTests` pins it.
      style: r.optional("style") ?? Self.directStyle,
      chatIdentifier: r.optional("chat_identifier"),
      serviceName: r.optional("service_name"),
      displayName: r.optional("display_name"),
      roomName: r.optional("room_name"),
      isArchived: r.bool("is_archived"),
      isFiltered: r.bool("is_filtered"),
      groupID: r.optional("group_id"),
      lastAddressedHandle: r.optional("last_addressed_handle"),
      lastReadMessageTimestamp: (r.optional("last_read_message_timestamp") as Int64?).map {
        AppleTimestamp(rawValue: $0, unit: dateUnit)
      },
      properties: r.optional("properties"))
  }
}

extension HandleRow {
  init(_ r: MappedRow) throws {
    self.init(
      rowID: try r.required("ROWID"),
      id: try r.required("id"),
      country: r.optional("country"),
      // Unreachable from a real chat.db: `handle.service` is `TEXT NOT NULL` in every sampled
      // schema (`docs/database/samples/*/handle.sql`), and `RowLiteralTests` holds the samples
      // to that. The fallback exists so a schema that broke the rule would degrade rather than
      // trap, and it is the reference's own declared default.
      service: r.optional("service") ?? "iMessage",
      uncanonicalizedID: r.optional("uncanonicalized_id"),
      personCentricID: r.optional("person_centric_id"))
  }
}

extension AttachmentRow {
  init(_ r: MappedRow, dateUnit: AppleTimestamp.Unit) throws {
    self.init(
      rowID: try r.required("ROWID"),
      guid: try r.required("guid"),
      filename: r.optional("filename"),
      uti: r.optional("uti"),
      mimeType: r.optional("mime_type"),
      transferName: r.optional("transfer_name"),
      totalBytes: r.optional("total_bytes") ?? 0,
      transferState: r.optional("transfer_state") ?? 0,
      isOutgoing: r.bool("is_outgoing"),
      isSticker: r.bool("is_sticker"),
      hideAttachment: r.bool("hide_attachment"),
      originalGUID: r.optional("original_guid"),
      createdDate: AppleTimestamp.column(r.optional("created_date"), unit: dateUnit),
      stickerPlacement: (r.optional("sticker_user_info") as Data?).flatMap {
        StoredStickerPlacement(stickerUserInfo: $0)
      })
  }
}

extension MappedRow {
  /// A schema-variant column: `absent` when the statement did not select it, its cell read
  /// through `optional` when it did.
  ///
  /// Present by the same rule `MappedRow` reads a cell by: the column index first, then the
  /// row's own case-insensitive lookup.
  func schemaColumn<Value: DatabaseValueConvertible & Sendable>(
    _ column: String
  ) -> SchemaColumn<Value> {
    guard columns.position(column) != nil || row.hasColumn(column) else { return .absent }
    return .present(optional(column))
  }

  /// A schema-variant flag: `absent` when the statement did not select it, and otherwise
  /// what `boolIfPresent` reads.
  func schemaFlag(_ column: String) -> SchemaColumn<Bool> {
    (schemaColumn(column) as SchemaColumn<Int64>).map { $0 == 1 }
  }

  /// A schema-variant date: `absent` when the statement did not select it, and otherwise
  /// what `AppleTimestamp.column` reads, so a zero is `present(nil)`.
  func schemaDate(_ column: String, unit: AppleTimestamp.Unit) -> SchemaColumn<AppleTimestamp> {
    (schemaColumn(column) as SchemaColumn<Int64>).map { AppleTimestamp.column($0, unit: unit) }
  }
}
