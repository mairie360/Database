BEGIN;
SELECT plan(8);

-- MAIR-1467: the rows written before MAIR-1423 hold the clear identity of the account. The shipped
-- changeset is replayed on such rows (the migration ran on an empty table here).

INSERT INTO users (id, first_name, last_name, email) VALUES (9891, 'Purge', 'Target', 'purge.target@example.com');

INSERT INTO users_audit_log (user_id, action_type, action_by, previous_data, new_data, reason) VALUES
    (9891, 'UPDATE', 1,
     '{"id": 9891, "status": "offline", "first_name": "Oldqzxwv", "last_name": "Namejkplm", "email": "old.qzxwv@example.com",
       "phone_number": "612345678", "phone_country": "FR", "biography": "Bio qzxwv", "job_title": "Clerk qzxwv",
       "password": "hash qzxwv", "photo": "photo qzxwv"}',
     '{"id": 9891, "status": "active", "first_name": "Newqzxwv", "email": "sha256:qzxwv", "redacted_changes": ["email", "last_name"]}',
     'legacy row'),
    (9891, 'CREATE', 1, NULL, '{"id": 9891, "status": "offline", "job_title": null}', 'legacy creation'),
    (9891, 'UPDATE', 1, '{"id": 9891, "status": "active"}', '{"id": 9891, "status": "away"}', 'clean row');

SELECT is(
    (SELECT count(*)::INT FROM users_audit_log WHERE user_id = 9891 AND previous_data::TEXT ~ 'qzxwv'),
    1, 'a row written before MAIR-1423 holds the identity');

\ir ../liquibase/releases/v4.2.0/15__purge_audit_log_identity.sql

SELECT is_empty(
    $$SELECT audit_id FROM users_audit_log
       WHERE previous_data ?| ARRAY['password', 'photo', 'first_name', 'last_name', 'email', 'phone_number', 'phone_country', 'biography', 'job_title']
          OR new_data ?| ARRAY['password', 'photo', 'first_name', 'last_name', 'email', 'phone_number', 'phone_country', 'biography', 'job_title']$$,
    'no audit row holds an identity key after the purge');
SELECT results_eq(
    $$SELECT previous_data, new_data, action_by FROM users_audit_log WHERE user_id = 9891 AND reason = 'legacy row'$$,
    $$VALUES ('{"id": 9891, "status": "offline"}'::JSONB,
              '{"id": 9891, "status": "active", "redacted_changes": ["email", "last_name"]}'::JSONB, 1)$$,
    'the other keys and the author are kept, redacted_changes included');
SELECT results_eq(
    $$SELECT previous_data, new_data FROM users_audit_log WHERE user_id = 9891 AND reason = 'legacy creation'$$,
    $$VALUES (NULL::JSONB, '{"id": 9891, "status": "offline"}'::JSONB)$$,
    'a creation keeps its NULL previous_data');
SELECT results_eq(
    $$SELECT previous_data, new_data FROM users_audit_log WHERE user_id = 9891 AND reason = 'clean row'$$,
    $$VALUES ('{"id": 9891, "status": "active"}'::JSONB, '{"id": 9891, "status": "away"}'::JSONB)$$,
    'a row without identity is left as it was');

SELECT is(
    (SELECT tgenabled FROM pg_trigger WHERE tgrelid = 'users_audit_log'::REGCLASS AND tgname = 'tr_immutable_audit'),
    'O'::"char", 'the append-only guard is enabled again');
SELECT throws_ok(
    $$UPDATE users_audit_log SET reason = 'x' WHERE user_id = 9891$$,
    'P0001', 'users_audit_log is append-only', 'an audit row cannot be updated after the purge');
SELECT throws_ok(
    $$DELETE FROM users_audit_log WHERE user_id = 9891$$,
    'P0001', 'users_audit_log is append-only', 'an audit row cannot be deleted after the purge');

SELECT * FROM finish();
ROLLBACK;
