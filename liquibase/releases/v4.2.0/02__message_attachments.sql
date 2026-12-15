-- Attachments of the messages. The file itself is in the object storage of the API (the
-- `messages/` prefix of its bucket): a member of a conversation asks the API for a presigned PUT,
-- sends the file straight to the bucket, then names the attachment when they send their message.
-- Until then the row is pending (`message_id` NULL). Readers of the conversation only get the
-- file through a presigned GET the API signs for its members.
--
-- `(conversation_id, message_id)` references the message within the same conversation, so a file
-- uploaded for a conversation is never shown in another one; the key carries no personal data
-- (`messages/<conversation>/<uuid>`).
CREATE TABLE IF NOT EXISTS message_attachments (
    id BIGSERIAL PRIMARY KEY,
    conversation_id INT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
    uploader_id INT REFERENCES users(id) ON DELETE SET NULL,
    message_id BIGINT,
    object_key VARCHAR(512) NOT NULL,
    file_name VARCHAR(255) NOT NULL,
    content_type VARCHAR(100) NOT NULL,
    size_bytes BIGINT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT uq_message_attachments_object_key UNIQUE (object_key),
    CONSTRAINT fk_message_attachments_message FOREIGN KEY (conversation_id, message_id)
        REFERENCES messages (conversation_id, id) ON DELETE CASCADE,
    CONSTRAINT chk_message_attachments_file_name CHECK (file_name ~ '[^[:space:]]'),
    CONSTRAINT chk_message_attachments_size CHECK (size_bytes > 0)
);

-- Attachments of a message (thread reads), and the pending uploads of a conversation.
CREATE INDEX IF NOT EXISTS idx_message_attachments_message
    ON message_attachments (conversation_id, message_id);
CREATE INDEX IF NOT EXISTS idx_message_attachments_uploader
    ON message_attachments (uploader_id);
