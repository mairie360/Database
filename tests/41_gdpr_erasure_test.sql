BEGIN;
SELECT plan(22);

-- Erasure and export of a user's data (MAIR-289, epic MAIR-284): anonymize_user(),
-- the archived accounts past the `users` retention policy (fn_archived_overdue_users), export_user_data().
-- The inventory is loaded into gdpr_test.inventory (tests/gdpr/inventory_to_sql.py).

-- A marker user with unique values, an administrator to hand its objects over to, a colleague.
INSERT INTO users (id, first_name, last_name, email, password, phone_number, phone_country, biography, photo)
VALUES (9800, 'Markerqzxwv', 'Tracerjkplm', 'gdpr.erasure.qzxwv@example.com',
        '$argon2id$v=19$m=16,t=2,p=1$c2FsdHNhbHQ$aGFzaGhhc2g', '612987654', 'FR',
        'Bio of Markerqzxwv', '\x89504e47'::bytea),
       (9801, 'Admin', 'Erasure', 'admin.erasure@example.com', NULL, NULL, NULL, NULL, NULL),
       (9802, 'Colleague', 'Erasure', 'colleague.erasure@example.com', NULL, NULL, NULL, NULL, NULL);
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO user_roles (user_id, role_id) SELECT 9801, id FROM roles WHERE name = 'Admin';
UPDATE users SET first_name = 'Markerqzxwv' WHERE id = 9800; -- one more audit row

-- What the marker owns or belongs to.
INSERT INTO sessions (id, user_id, token_hash, device_info) VALUES
    ('7a1f0000-0000-4000-8000-000000009800', 9800, 'erasure-session', 'Firefox 140 on Linux');
-- connection_logs (security log, kept) copies the device: a user agent, never the identity.
-- Second factor (MAIR-805): sealed secret and hashed backup codes are erased with the account.
INSERT INTO user_totp (user_id, secret_encrypted, confirmed_at) VALUES (9800, '\xdeadbeef'::bytea, now());
INSERT INTO user_backup_codes (user_id, code_hash) VALUES (9800, '$argon2id$v=19$m=16,t=2,p=1$c2FsdHNhbHQ$aGFzaGhhc2g');
-- Passkey (MAIR-810): the credential is erased with the account.
INSERT INTO user_passkeys (user_id, credential_id, passkey, label) VALUES (9800, '\xc0ffee9800'::bytea, '{"cred":"x"}'::jsonb, 'Laptop');
INSERT INTO groups (id, name, owner_id) VALUES (9800, 'Group of the marker', 9800);
-- The owner becomes a member by trigger (fn_add_owner_to_group).
INSERT INTO group_members (group_id, user_id) VALUES (9800, 9802);
INSERT INTO projects (id, title, owner_id) VALUES (9800, 'Project of the marker', 9800);
INSERT INTO events (id, name, start_date, end_date, owner_id, visibility) VALUES
    (9800, 'Private appointment', now(), now() + interval '1 hour', 9800, 'private'),
    (9801, 'Public meeting', now(), now() + interval '1 hour', 9800, 'public');
INSERT INTO conversations (id, kind, direct_user_low, direct_user_high, created_by)
VALUES (9800, 'direct', 9800, 9802, 9800);
INSERT INTO conversation_members (conversation_id, user_id) VALUES (9800, 9800), (9800, 9802);
INSERT INTO messages (conversation_id, owner_id, content) VALUES (9800, 9800, 'Hello there'), (9800, 9802, 'Hi');
INSERT INTO message_reactions (message_id, user_id, emoji)
SELECT id, 9800, '👍' FROM messages WHERE conversation_id = 9800 AND owner_id = 9802;
INSERT INTO user_courses (user_id, course_id, status)
SELECT 9800, id, 'completed' FROM courses ORDER BY id LIMIT 1;
-- Actions of the marker on someone else: the colleague's data must not reach the marker's export.
INSERT INTO users_audit_log (user_id, action_type, action_by, previous_data, new_data)
VALUES (9802, 'UPDATE', 9800, '{"email": "colleague.before@example.com"}', '{"email": "colleague.after@example.com"}');
INSERT INTO messaging_moderation_log (action, conversation_id, message_id, target_user_id, content, performed_by)
VALUES ('DELETE_MESSAGE', 9800, 1, 9802, 'Text written by the colleague', 9800);

---
--- 1. EXPORT (before the erasure)
---
CREATE TEMP TABLE export AS SELECT export_user_data(9800) AS doc;

-- Test 1: the identity is exported, the password is not.
SELECT ok(
    (SELECT doc -> 'user' ->> 'email' = 'gdpr.erasure.qzxwv@example.com' AND NOT (doc -> 'user' ? 'password') FROM export),
    'the export holds the identity, without the password hash'
);

-- Test 2: every identifier column of the inventory that holds a user id is a key of the export.
SELECT is_empty(
    $$SELECT i.table_name || '.' || i.column_name
        FROM gdpr_test.inventory i
        JOIN information_schema.columns c
          ON c.table_schema = 'public' AND c.table_name = i.table_name AND c.column_name = i.column_name
       WHERE i.category = 'identifier' AND i.column_name <> 'id'
         AND c.data_type IN ('integer', 'bigint')
         AND NOT ((SELECT doc -> 'data' FROM export) ? (i.table_name || '.' || i.column_name))$$,
    'the export covers every column of the inventory that references the user'
);

-- Test 3: the rows are there, credentials left out.
SELECT ok(
    (SELECT jsonb_array_length(doc -> 'data' -> 'sessions.user_id') = 1
            AND NOT (doc -> 'data' -> 'sessions.user_id' -> 0 ? 'token_hash')
            AND jsonb_array_length(doc -> 'data' -> 'messages.owner_id') = 1
            AND jsonb_array_length(doc -> 'data' -> 'users_audit_log.user_id') >= 2
       FROM export),
    'the export holds the sessions (without token hash), the messages and the audit rows'
);

---
--- 2. ERASURE
---
CREATE TEMP TABLE result AS SELECT anonymize_user(9800) AS r;

-- Test 4: the result tells what Core must do next.
SELECT ok(
    (SELECT is_admin((r ->> 'handed_over_to')::int) AND (r ->> 'deleted_private_events')::int = 1
            AND r -> 'revoked_sessions' ? '7a1f0000-0000-4000-8000-000000009800' FROM result),
    'anonymize_user() returns the administrator, the deleted events and the sessions to revoke'
);

-- Test 5: no value of the marker remains in any text or JSON column of the schema.
CREATE TEMP TABLE leftovers (table_name TEXT, column_name TEXT, rows BIGINT);
DO $$
DECLARE
    v_col RECORD;
    v_rows BIGINT;
BEGIN
    FOR v_col IN
        SELECT c.table_name, c.column_name
        FROM information_schema.columns c
        JOIN pg_class t ON t.relname = c.table_name AND t.relnamespace = 'public'::regnamespace
        WHERE c.table_schema = 'public' AND t.relkind IN ('r', 'p') AND NOT t.relispartition
          AND c.data_type IN ('text', 'character varying', 'character', 'jsonb', 'json', 'bytea')
          AND c.table_name NOT IN ('databasechangelog', 'databasechangeloglock')
    LOOP
        EXECUTE format(
            'SELECT count(*) FROM public.%I WHERE %I::text ~* $1', v_col.table_name, v_col.column_name)
        INTO v_rows USING 'markerqzxwv|tracerjkplm|gdpr\.erasure\.qzxwv|612987654|kc-gdpr-erasure-qzxwv|89504e47';
        IF v_rows > 0 THEN
            INSERT INTO leftovers VALUES (v_col.table_name, v_col.column_name, v_rows);
        END IF;
    END LOOP;
END;
$$;
SELECT is_empty('SELECT * FROM leftovers', 'no value of the anonymized user remains in a text, JSON or binary column');

-- Test 6: the users row stays, anonymized and archived.
SELECT results_eq(
    $$SELECT first_name::text, email::text, password IS NULL, phone_number IS NULL, is_archived FROM users WHERE id = 9800$$,
    $$VALUES ('Anonymized', 'anonymized-9800@anonymized.invalid', TRUE, TRUE, TRUE)$$,
    'the users row is kept without identity, archived'
);

-- Tests 7-8 (review of #166, CWE-359): the rows where the marker is only the author of the
-- action keep the action, not the other person's data.
SELECT ok(
    (SELECT bool_and(NOT (r ? 'previous_data') AND NOT (r ? 'new_data')) AND count(*) >= 1
       FROM export, jsonb_array_elements(doc -> 'data' -> 'users_audit_log.action_by') r),
    'the audit rows the user wrote about someone else are exported without their snapshots'
);
SELECT ok(
    (SELECT bool_and(NOT (r ? 'content')) AND count(*) = 1
       FROM export, jsonb_array_elements(doc -> 'data' -> 'messaging_moderation_log.performed_by') r)
    AND position('colleague.after@example.com' IN (SELECT doc::TEXT FROM export)) = 0
    AND position('Text written by the colleague' IN (SELECT doc::TEXT FROM export)) = 0,
    'no data of another user reaches the export (moderated content, audit snapshots)'
);

-- Test 9: the audit rows are kept, without a clear identity (not copied since MAIR-1423, hashed in
-- the rows written before).
SELECT ok(
    (SELECT bool_and(coalesce(new_data ->> 'email', 'sha256:') LIKE 'sha256:%') AND count(*) >= 3 FROM users_audit_log WHERE user_id = 9800),
    'the audit rows stay, without the identity in clear'
);
-- Test 10 (review of #166, CWE-759): the hash is salted, so the identity cannot be found back by
-- hashing a guess with the public inputs (user id, key).
SELECT is(
    (SELECT count(*) FROM users_audit_log
      WHERE user_id = 9800
        AND (new_data ->> 'first_name' = 'sha256:' || encode(sha256(convert_to('9800:first_name:Markerqzxwv', 'UTF8')), 'hex')
          OR new_data ->> 'email' = 'sha256:' || encode(sha256(convert_to('9800:email:gdpr.erasure.qzxwv@example.com', 'UTF8')), 'hex'))),
    0::bigint,
    'the identity hashes of the audit rows are salted: a guessed value does not match'
);

-- Tests 11-13: owned objects.
SELECT is((SELECT count(*) FROM events WHERE id = 9800), 0::bigint, 'the private event of the user is deleted');
SELECT is((SELECT owner_id FROM events WHERE id = 9801), (SELECT (r ->> 'handed_over_to')::int FROM result),
          'the public event is handed over to the administrator');
SELECT ok((SELECT owner_id = (SELECT (r ->> 'handed_over_to')::int FROM result) FROM groups WHERE id = 9800)
          AND (SELECT owner_id = (SELECT (r ->> 'handed_over_to')::int FROM result) FROM projects WHERE id = 9800),
          'the group and the project are handed over to the administrator');

-- Test 14: the direct conversation stays for the other participant, messages included.
SELECT ok(
    (SELECT count(*) = 2 FROM messages WHERE conversation_id = 9800)
    AND EXISTS (SELECT 1 FROM conversation_members WHERE conversation_id = 9800 AND user_id = 9802)
    AND NOT EXISTS (SELECT 1 FROM conversation_members WHERE user_id = 9800),
    'the direct conversation and its messages stay for the other participant'
);

-- Test 15: the rows marked erasure: delete are gone.
SELECT ok(
    NOT EXISTS (SELECT 1 FROM sessions WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM user_totp WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM user_backup_codes WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM user_passkeys WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM message_reactions WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM group_members WHERE user_id = 9800)
    AND NOT EXISTS (SELECT 1 FROM user_roles WHERE user_id = 9800),
    'sessions, identities, second factor, memberships, reactions and roles of the user are deleted'
);

-- Test 16: the training record is kept.
SELECT ok(
    NOT EXISTS (SELECT 1 FROM courses) OR EXISTS (SELECT 1 FROM user_courses WHERE user_id = 9800),
    'the training record is kept'
);

-- Tests 17-19: idempotent, not restorable, the seeded administrator is protected.
SELECT is((SELECT anonymize_user(9800) ->> 'already_anonymized'), 'true', 'a second call does nothing');
SELECT throws_ok('SELECT restore_user(9800)', '23001', NULL, 'an anonymized account cannot be restored');
SELECT throws_ok('SELECT anonymize_user(1)', '23001', NULL, 'the seeded administrator cannot be anonymized');

---
--- 3. ARCHIVED ACCOUNTS: listed for the compliance service past the retention policy
---
INSERT INTO users (id, first_name, last_name, email, password)
VALUES (9803, 'Oldarchivedzz', 'Account', 'old.archived.zz@example.com', NULL),
       (9804, 'Recentarchivedzz', 'Account', 'recent.archived.zz@example.com', NULL);
DELETE FROM v_users_active WHERE id IN (9803, 9804);
-- Back-date the archiving of 9803 past the period (the audit log is append-only: the row is
-- rewritten under the pseudonymization flag, as the owner would).
ALTER TABLE users_audit_log DISABLE TRIGGER tr_immutable_audit;
UPDATE users_audit_log SET action_date = now() - interval '2 years' WHERE user_id = 9803 AND action_type = 'ARCHIVE';
ALTER TABLE users_audit_log ENABLE TRIGGER tr_immutable_audit;

-- Test 20: the policy is configuration (1 year by default).
SELECT is((SELECT retention_period FROM retention_policies WHERE table_name = 'users'), interval '1 year',
          'archived accounts are anonymized after 1 year by default, read from retention_policies');

-- Tests 21-22: the retention run leaves them to the compliance service, which reads the old
-- archive only from fn_archived_overdue_users().
SELECT is(
    (SELECT count(*)::INT FROM fn_apply_retention_policies() WHERE table_name = 'users'),
    0,
    'the retention run no longer anonymizes archived accounts itself'
);
SELECT ok(
    NOT is_user_anonymized(9803) AND NOT is_user_anonymized(9804)
    AND 9803 IN (SELECT fn_archived_overdue_users()) AND 9804 NOT IN (SELECT fn_archived_overdue_users()),
    'only the account archived for longer than the period is listed for the compliance service'
);

SELECT * FROM finish();
ROLLBACK;
