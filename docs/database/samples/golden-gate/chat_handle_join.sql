CREATE TABLE chat_handle_join (chat_id INTEGER REFERENCES chat (ROWID) ON DELETE CASCADE, handle_id INTEGER REFERENCES handle (ROWID) ON DELETE CASCADE, UNIQUE(chat_id, handle_id));
CREATE INDEX chat_handle_join_idx_handle_id ON chat_handle_join(handle_id);
CREATE TRIGGER after_delete_on_chat_handle_join
AFTER DELETE ON chat_handle_join
BEGIN
    DELETE FROM handle
        WHERE handle.ROWID = OLD.handle_id
    AND
        (SELECT 1 from chat_handle_join WHERE handle_id = OLD.handle_id LIMIT 1) IS NULL
    AND
        (SELECT 1 from message WHERE handle_id = OLD.handle_id LIMIT 1) IS NULL
    AND
        (SELECT 1 from message WHERE other_handle = OLD.handle_id LIMIT 1) IS NULL;
END;
