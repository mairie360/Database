BEGIN;
SELECT plan(14);

-- Attachments of the messages (releases/v4.2.0/02): one row per file signed for a conversation,
-- named by a message of that conversation only, removed at erasure while still pending.

CREATE FUNCTION pg_temp.run_as(p_role TEXT, p_sql TEXT) RETURNS TEXT AS $$
DECLARE
    v_result TEXT := 'ok';
BEGIN
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    BEGIN
        EXECUTE p_sql;
    EXCEPTION WHEN OTHERS THEN
        v_result := SQLSTATE;
    END;
    RESET ROLE;
    RETURN v_result;
END;
$$ LANGUAGE plpgsql;

INSERT INTO users (id, first_name, last_name, email, password)
VALUES
    (5300, 'Ada', 'Sender', 'ada.sender@attachments.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g'),
    (5301, 'Ben', 'Reader', 'ben.reader@attachments.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g');

-- anonymize_user() hands the objects of the erased user over to another administrator.
INSERT INTO user_roles (user_id, role_id) SELECT 5301, id FROM roles WHERE name = 'Admin';

INSERT INTO conversations (id, title, group_id, kind, direct_user_low, direct_user_high, created_by) VALUES
    (5300, 'Direct', NULL, 'direct', 5300, 5301, 5300);
INSERT INTO conversations (id, title, kind, created_by) VALUES (5301, 'Other', 'group', 5300);
INSERT INTO conversation_members (conversation_id, user_id) VALUES (5300, 5300), (5300, 5301), (5301, 5300);
INSERT INTO messages (id, conversation_id, owner_id, content) VALUES
    (5300001, 5300, 5300, 'Le compte rendu'),
    (5300002, 5301, 5300, 'Ailleurs');

SELECT has_table('message_attachments');

SELECT lives_ok(
    $$INSERT INTO message_attachments (id, conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
      VALUES (5300, 5300, 5300, 'messages/5300/0b9f5c5e-pending', 'Compte rendu été.pdf', 'application/pdf', 2048)$$,
    'MAIR-1321 a signed upload is a pending attachment of its conversation'
);

SELECT lives_ok(
    $$UPDATE message_attachments SET message_id = 5300001 WHERE id = 5300$$,
    'MAIR-1321 the message of the same conversation names it'
);

SELECT throws_ok(
    $$INSERT INTO message_attachments (conversation_id, uploader_id, message_id, object_key, file_name, content_type, size_bytes)
      VALUES (5300, 5300, 5300002, 'messages/5300/other-conversation', 'a.pdf', 'application/pdf', 1)$$,
    '23503', NULL,
    'MAIR-1321 a message of another conversation cannot name a file of this one'
);

SELECT throws_ok(
    $$INSERT INTO message_attachments (conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
      VALUES (5300, 5300, 'messages/5300/0b9f5c5e-pending', 'b.pdf', 'application/pdf', 1)$$,
    '23505', NULL,
    'MAIR-1321 an object key is used once'
);

SELECT throws_ok(
    $$INSERT INTO message_attachments (conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
      VALUES (5300, 5300, 'messages/5300/blank', '   ', 'application/pdf', 1)$$,
    '23514', NULL,
    'MAIR-1321 a file name holds a visible character'
);

SELECT throws_ok(
    $$INSERT INTO message_attachments (conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
      VALUES (5300, 5300, 'messages/5300/empty', 'c.pdf', 'application/pdf', 0)$$,
    '23514', NULL,
    'MAIR-1321 an empty file is refused'
);

SELECT is(
    pg_temp.run_as('mairie360_api',
        $$INSERT INTO message_attachments (id, conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
          VALUES (5301, 5300, 5300, 'messages/5300/by-the-api', 'd.png', 'image/png', 10)$$),
    'ok',
    'MAIR-1321 mairie360_api signs an upload'
);

SELECT is(
    pg_temp.run_as('mairie360_api', $$UPDATE message_attachments SET message_id = 5300001 WHERE id = 5301$$),
    'ok',
    'MAIR-1321 mairie360_api attaches it to the message'
);

SELECT is(
    pg_temp.run_as('mairie360_api', $$DELETE FROM message_attachments WHERE id = 5301$$),
    'ok',
    'MAIR-1321 mairie360_api removes an attachment'
);

-- A hard-deleted message takes its files with it.
INSERT INTO messages (id, conversation_id, owner_id, content) VALUES (5300003, 5300, 5300, 'Brouillon');
INSERT INTO message_attachments (id, conversation_id, uploader_id, message_id, object_key, file_name, content_type, size_bytes)
VALUES (5302, 5300, 5300, 5300003, 'messages/5300/with-message', 'e.pdf', 'application/pdf', 5);
DELETE FROM messages WHERE id = 5300003;
SELECT is(
    (SELECT count(*)::INT FROM message_attachments WHERE id = 5302),
    0,
    'MAIR-1321 the attachments of a deleted message are removed'
);

-- Erasure: the pending upload goes, the sent file stays for the other member.
INSERT INTO message_attachments (id, conversation_id, uploader_id, object_key, file_name, content_type, size_bytes)
VALUES (5303, 5300, 5300, 'messages/5300/never-sent', 'f.pdf', 'application/pdf', 5);
SELECT is(
    anonymize_user(5300) -> 'deleted_attachment_keys',
    '["messages/5300/never-sent"]'::JSONB,
    'MAIR-1321 the erasure returns the keys of the files it removed, not of the sent ones'
);
SELECT is(
    (SELECT count(*)::INT FROM message_attachments WHERE id = 5303),
    0,
    'MAIR-1321 a file the erased user never sent is removed'
);
SELECT is(
    (SELECT uploader_id FROM message_attachments WHERE id = 5300),
    5300,
    'MAIR-1321 a sent file stays, its uploader now names the anonymized account'
);

SELECT * FROM finish();
ROLLBACK;
