CREATE TABLE chat_message_join (chat_id INTEGER REFERENCES chat (ROWID) ON DELETE CASCADE, message_id INTEGER REFERENCES message (ROWID) ON DELETE CASCADE, message_date INTEGER DEFAULT 0, index_state INTEGER NOT NULL DEFAULT 0, filter_action INTEGER NOT NULL DEFAULT 0, filter_sub_action INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (chat_id, message_id));
CREATE INDEX chat_message_join_idx_message_id_only ON chat_message_join(message_id);
CREATE INDEX chat_message_join_idx_message_date_only ON chat_message_join(message_date);
CREATE INDEX chat_message_join_idx_message_date_and_id ON chat_message_join(message_date,message_id);
CREATE INDEX chat_message_join_idx_message_date_id_chat_id ON chat_message_join(chat_id, message_date, message_id);
CREATE INDEX chat_message_join_idx_chat_id ON chat_message_join(chat_id);
CREATE INDEX chat_message_join_idx_chat_id_filter_action_filter_sub_action ON chat_message_join(chat_id, filter_action, filter_sub_action);
CREATE INDEX chat_message_join_idx_last_message ON chat_message_join(chat_id, filter_action, filter_sub_action, message_date DESC, message_id DESC);
CREATE INDEX chat_message_join_idx_chat_id_filter_action ON chat_message_join(chat_id, filter_action);
CREATE INDEX chat_message_join_idx_metrics_rebuild ON chat_message_join(index_state, message_date) WHERE index_state = 0 OR index_state = 1 OR index_state = 3;
CREATE TRIGGER chat_service_on_insert_chat_message_join
AFTER INSERT ON chat_message_join
BEGIN
    INSERT INTO chat_service (service, chat)
    SELECT m.service, NEW.chat_id FROM message m
    WHERE m.rowid = NEW.message_id
    ON CONFLICT (service, chat) DO NOTHING;
END;
CREATE TRIGGER message_index_state_clear
AFTER DELETE ON chat_message_join WHEN OLD.index_state = 1 OR OLD.index_state = 3
BEGIN
    UPDATE message SET index_state = 0 WHERE message.rowid = OLD.message_id;
END;
CREATE TRIGGER index_metrics_delete_propagation
AFTER DELETE ON chat_message_join WHEN OLD.index_state != 2
BEGIN
    UPDATE index_state_metrics SET
        pending_count = pending_count - CASE WHEN OLD.index_state = 0 THEN 1 ELSE 0 END,
        donated_count = donated_count - CASE WHEN OLD.index_state = 1 THEN 1 ELSE 0 END,
        redonation_count = redonation_count - CASE WHEN OLD.index_state = 3 THEN 1 ELSE 0 END
    WHERE id = 1;
END;
CREATE TRIGGER index_metrics_update_propagation
AFTER UPDATE OF index_state ON chat_message_join
BEGIN
    UPDATE index_state_metrics SET
        pending_count = pending_count +
            COALESCE(CASE WHEN NEW.index_state = 0 THEN 1 ELSE 0 END, 0) -
            COALESCE(CASE WHEN OLD.index_state = 0 THEN 1 ELSE 0 END, 0),
        donated_count = donated_count +
            COALESCE(CASE WHEN NEW.index_state = 1 THEN 1 ELSE 0 END, 0) -
            COALESCE(CASE WHEN OLD.index_state = 1 THEN 1 ELSE 0 END, 0),
        redonation_count = redonation_count +
            COALESCE(CASE WHEN NEW.index_state = 3 THEN 1 ELSE 0 END, 0) -
            COALESCE(CASE WHEN OLD.index_state = 3 THEN 1 ELSE 0 END, 0)
    WHERE id = 1;
END;
CREATE TRIGGER index_metrics_insert_propagation
AFTER INSERT ON chat_message_join WHEN NEW.index_state != 2
BEGIN
    UPDATE index_state_metrics SET
        pending_count = pending_count + CASE WHEN NEW.index_state = 0 THEN 1 ELSE 0 END,
        donated_count = donated_count + CASE WHEN NEW.index_state = 1 THEN 1 ELSE 0 END,
        redonation_count = redonation_count + CASE WHEN NEW.index_state = 3 THEN 1 ELSE 0 END
    WHERE id = 1;
END;
CREATE TRIGGER after_delete_on_chat_message_join
AFTER DELETE ON chat_message_join
BEGIN
    UPDATE message
      SET cache_roomnames = (
        SELECT group_concat(c.room_name)
        FROM chat c
        INNER JOIN chat_message_join j ON c.ROWID = j.chat_id
        WHERE
          j.message_id = OLD.message_id
      )
      WHERE
        message.ROWID = OLD.message_id;
    DELETE FROM message WHERE message.ROWID = OLD.message_id
      AND OLD.message_id NOT IN
        (SELECT chat_message_join.message_id from chat_message_join WHERE chat_message_join.message_id = OLD.message_id LIMIT 1)
      AND OLD.message_id NOT IN
        (SELECT chat_recoverable_message_join.message_id from chat_recoverable_message_join WHERE chat_recoverable_message_join.message_id = OLD.message_id LIMIT 1);
END;
CREATE TRIGGER after_insert_on_chat_message_join
AFTER INSERT ON chat_message_join
BEGIN
    UPDATE message
      SET cache_roomnames = (
        SELECT group_concat(c.room_name)
        FROM chat c
        INNER JOIN chat_message_join j ON c.ROWID = j.chat_id
        WHERE
          j.message_id = NEW.message_id
      )
      WHERE
        message.ROWID = NEW.message_id;
END;
