CREATE TABLE chat (ROWID INTEGER PRIMARY KEY AUTOINCREMENT, guid TEXT UNIQUE NOT NULL, style INTEGER, state INTEGER, account_id TEXT, properties BLOB, chat_identifier TEXT, service_name TEXT, room_name TEXT, account_login TEXT, is_archived INTEGER DEFAULT 0, last_addressed_handle TEXT, display_name TEXT, group_id TEXT, is_filtered INTEGER, successful_query INTEGER, engram_id TEXT, server_change_token TEXT, ck_sync_state INTEGER DEFAULT 0, original_group_id TEXT, last_read_message_timestamp INTEGER DEFAULT 0, cloudkit_record_id TEXT, last_addressed_sim_id TEXT, is_blackholed INTEGER DEFAULT 0, syndication_date INTEGER DEFAULT 0, syndication_type INTEGER DEFAULT 0, is_recovered INTEGER DEFAULT 0, is_deleting_incoming_messages INTEGER DEFAULT 0, is_pending_review INTEGER DEFAULT 0);
CREATE INDEX chat_idx_is_filtered ON chat(is_filtered);
CREATE INDEX chat_idx_chat_room_name_service_name ON chat(room_name, service_name);
CREATE INDEX chat_idx_group_id ON chat(group_id);
CREATE INDEX chat_idx_ck_sync_state ON chat(ck_sync_state);
CREATE INDEX chat_idx_chat_identifier ON chat(chat_identifier);
CREATE INDEX chat_idx_chat_identifier_service_name ON chat(chat_identifier, service_name);
CREATE INDEX chat_idx_is_archived_is_filtered ON chat(is_archived, is_filtered) WHERE is_archived = 0;
CREATE INDEX chat_idx_is_archived ON chat(is_archived);
CREATE TRIGGER verify_chat_update BEFORE UPDATE OF guid ON chat BEGIN   SELECT verify_chat(NEW.guid); END;
CREATE TRIGGER verify_chat_insert BEFORE INSERT ON chat BEGIN   SELECT verify_chat(NEW.guid); END;
CREATE TRIGGER before_deleting_chat_delete_chat_background_trigger BEFORE DELETE ON chat BEGIN SELECT delete_chat_background_before_deleting_chat(OLD.guid, OLD.properties); END;
CREATE TRIGGER before_delete_chat_update_sync_chat_deletes
BEFORE DELETE ON chat WHEN is_mic_enabled() = 1
BEGIN
    INSERT INTO sync_deleted_chats (guid, recordID, timestamp)
    SELECT guid_for_chat(OLD.chat_identifier, scl.service_name, OLD.style, scl.filter_action, scl.filter_sub_action), scl.ck_record_id, m.date
    FROM sync_chat_slice scl
    INNER JOIN message m ON m.rowid = (
        SELECT m.rowid FROM chat_recoverable_message_join crmj
        INNER JOIN message m ON m.rowid = crmj.message_id
        WHERE chat_id = scl.chat
        ORDER BY m.date DESC
        LIMIT 1
    )
    WHERE OLD.rowid = scl.chat
    AND scl.ck_record_id IS NOT NULL;
END;
CREATE TRIGGER after_delete_on_chat
AFTER DELETE ON chat
BEGIN
    DELETE FROM chat_message_join WHERE chat_id = OLD.ROWID;
END;
