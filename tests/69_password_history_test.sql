BEGIN;
SELECT plan(33);

-- MAIR-1415: password history (releases/v4.2.0/02, repeatable/users/trigger_password_history.sql).
-- Every change of users.password keeps the argon2id hash it replaces, whichever API role writes
-- it; only the five most recent are kept per account; only auth_api reads them; the erasure
-- deletes them and the export leaves the hashes out.

-- Runs `p_sql` as `p_role` and returns 'ok' or the SQLSTATE it raised.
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

-- A well-formed argon2id hash, distinct per `p_n`.
CREATE FUNCTION pg_temp.h(p_n INT) RETURNS TEXT AS $$
    SELECT '$argon2id$v=19$m=19456,t=2,p=1$bWFpcjE0MTU$aGlzdG9yeQ' || p_n;
$$ LANGUAGE sql IMMUTABLE;

-- The history of `p_user_id`, most recent first.
CREATE FUNCTION pg_temp.history(p_user_id INT) RETURNS SETOF TEXT AS $$
    SELECT password FROM password_history WHERE user_id = p_user_id ORDER BY created_at DESC, id DESC;
$$ LANGUAGE sql;

INSERT INTO users (id, first_name, last_name, email, password)
VALUES (9880, 'History', 'Core', 'history.core@example.com', pg_temp.h(0)),
       (9881, 'History', 'Auth', 'history.auth@example.com', pg_temp.h(0)),
       (9882, 'History', 'Business', 'history.business@example.com', pg_temp.h(0)),
       (9883, 'History', 'Nopassword', 'history.nopassword@example.com', NULL),
       (9885, 'History', 'Purge', 'history.purge@example.com', pg_temp.h(0)),
       (9886, 'History', 'Checks', 'history.checks@example.com', NULL);

---
--- 1. TABLE AND CONSTRAINTS
---

SELECT has_table('password_history', 'password_history exists');
SELECT has_pk('password_history', 'password_history has a primary key');
SELECT col_type_is('password_history', 'id', 'bigint', 'its id is a BIGINT');
SELECT col_type_is('password_history', 'user_id', 'integer', 'user_id is an INT, like users.id');
SELECT col_not_null('password_history', 'user_id', 'a history row belongs to an account');
SELECT col_type_is('password_history', 'password', 'text', 'password is TEXT');
SELECT col_not_null('password_history', 'password', 'a history row holds a hash');
SELECT col_type_is('password_history', 'created_at', 'timestamp with time zone', 'created_at is a TIMESTAMPTZ');
SELECT col_default_is('password_history', 'created_at', 'now()', 'created_at defaults to now()');
SELECT is(
    (SELECT confdeltype::TEXT FROM pg_constraint
     WHERE conrelid = 'password_history'::regclass AND contype = 'f' AND confrelid = 'users'::regclass),
    'c',
    'the history goes with the account (ON DELETE CASCADE)'
);
SELECT ok(
    EXISTS (SELECT 1 FROM pg_indexes
            WHERE tablename = 'password_history' AND indexname = 'idx_password_history_user_created'
              AND indexdef LIKE '%(user_id, created_at DESC, id DESC)'),
    'the history of an account is indexed most recent first'
);
SELECT throws_ok(
    $$INSERT INTO password_history (user_id, password) VALUES (9886, 'not-a-hash')$$,
    '23514', NULL, 'a clear value is refused: argon2id hashes only'
);
SELECT lives_ok(
    $$INSERT INTO password_history (user_id, password) VALUES (9886, pg_temp.h(99))$$,
    'an argon2id hash is accepted'
);
SELECT throws_ok(
    $$INSERT INTO password_history (user_id, password) VALUES (9999999, pg_temp.h(1))$$,
    '23503', NULL, 'a history row needs an existing account'
);

---
--- 2. RIGHTS: auth_api reads it, nobody writes it
---

SELECT is(
    pg_temp.run_as('auth_api', $$SELECT user_id, password, created_at FROM password_history$$),
    'ok',
    'auth_api reads the history'
);
SELECT is(
    pg_temp.run_as('auth_api', $$INSERT INTO password_history (user_id, password) VALUES (9886, '$argon2id$v=19$m=1,t=1,p=1$YQ$Yg')$$)
        || ' ' || pg_temp.run_as('auth_api', $$UPDATE password_history SET password = password$$)
        || ' ' || pg_temp.run_as('auth_api', $$DELETE FROM password_history$$),
    '42501 42501 42501',
    'auth_api cannot insert, update nor delete a history row'
);
SELECT is(
    (SELECT string_agg(pg_temp.run_as(r, $$SELECT password FROM password_history$$), ' ' ORDER BY r)
     FROM unnest(ARRAY['calendar_api', 'compliance_api', 'core_api', 'elearning_api', 'mairie360_api',
                       'message_api', 'project_api']) AS r),
    '42501 42501 42501 42501 42501 42501 42501',
    'every other API role, mairie360_api included, is refused the history'
);

---
--- 3. THE TRIGGER
---

SELECT has_trigger('users', 'tr_users_password_history', 'users has the password history trigger');
SELECT ok(
    (SELECT prosecdef AND 'search_path=public, pg_temp' = ANY (proconfig)
     FROM pg_proc WHERE proname = 'fn_users_password_history'),
    'the trigger function runs with its owner''s rights and a fixed search_path'
);

-- whichever role writes users.password, the replaced hash is kept.
SELECT is(
    pg_temp.run_as('core_api', format('UPDATE users SET password = %L WHERE id = 9880', pg_temp.h(1))),
    'ok', 'core_api changes a password');
SELECT results_eq($$SELECT pg_temp.history(9880)$$, ARRAY[pg_temp.h(0)],
                  'the hash core_api replaced is in the history');
SELECT is(
    pg_temp.run_as('auth_api', format('UPDATE users SET password = %L WHERE id = 9881', pg_temp.h(1))),
    'ok', 'auth_api changes a password');
SELECT results_eq($$SELECT pg_temp.history(9881)$$, ARRAY[pg_temp.h(0)],
                  'the hash auth_api replaced is in the history');
SELECT is(
    pg_temp.run_as('mairie360_api', format('UPDATE users SET password = %L WHERE id = 9882', pg_temp.h(1))),
    'ok', 'mairie360_api changes a password');
SELECT results_eq($$SELECT pg_temp.history(9882)$$, ARRAY[pg_temp.h(0)],
                  'the hash mairie360_api replaced is in the history');

-- the same password written again, or another column, keeps nothing more.
UPDATE users SET password = pg_temp.h(1) WHERE id = 9880;
UPDATE users SET first_name = 'Historic' WHERE id = 9880;
SELECT is((SELECT count(*)::INT FROM password_history WHERE user_id = 9880), 1,
          'an unchanged password or a change of another column adds nothing');

-- an account without a password gets one: nothing to keep.
UPDATE users SET password = pg_temp.h(1) WHERE id = 9883;
SELECT is((SELECT count(*)::INT FROM password_history WHERE user_id = 9883), 0,
          'a first password keeps nothing (the old value is NULL)');

-- a legacy plaintext password migrated to a hash is never copied into the history.
SET CONSTRAINTS ALL IMMEDIATE;
ALTER TABLE users DROP CONSTRAINT chk_users_password_hashed;
INSERT INTO users (id, first_name, last_name, email, password)
VALUES (9884, 'History', 'Legacy', 'history.legacy@example.com', 'mair-1415-plaintext');
ALTER TABLE users ADD CONSTRAINT chk_users_password_hashed
    CHECK (password ~ '^\$argon2id\$v=\d+\$m=\d+,t=\d+,p=\d+\$[A-Za-z0-9+/]+\$[A-Za-z0-9+/]+$')
    NOT VALID;
SET CONSTRAINTS ALL IMMEDIATE;
SELECT migrate_legacy_password(9884, pg_temp.h(1));
SELECT is(
    (SELECT count(*)::INT FROM password_history WHERE user_id = 9884 OR password = 'mair-1415-plaintext'),
    0,
    'a plaintext password replaced by its hash is not kept'
);

-- seven changes keep the last five replaced hashes, the most recent first.
DO $$
BEGIN
    FOR i IN 1..7 LOOP
        UPDATE users SET password = pg_temp.h(i) WHERE id = 9885;
    END LOOP;
END;
$$;
SELECT results_eq($$SELECT pg_temp.history(9885)$$,
                  ARRAY[pg_temp.h(6), pg_temp.h(5), pg_temp.h(4), pg_temp.h(3), pg_temp.h(2)],
                  'only the five most recent replaced hashes are kept');
SELECT is((SELECT count(*)::INT FROM password_history WHERE user_id = 9880), 1,
          'the purge only touches the history of the account that changed');

-- no hash reaches the audit log of users.
SELECT is_empty(
    $$SELECT audit_id FROM users_audit_log
      WHERE user_id BETWEEN 9880 AND 9886
        AND (coalesce(previous_data::TEXT, '') LIKE '%argon2id%' OR coalesce(new_data::TEXT, '') LIKE '%argon2id%'
             OR coalesce(previous_data::TEXT, '') LIKE '%mair-1415-plaintext%')$$,
    'the audit log holds none of the password hashes'
);

---
--- 4. EXPORT AND ERASURE
---

-- the export lists the changes of the account without their hashes.
SELECT ok(
    (SELECT jsonb_array_length(d -> 'data' -> 'password_history.user_id') = 5
            AND NOT d::TEXT LIKE '%argon2id%'
     FROM export_user_data(9885) AS d),
    'export_user_data lists the password changes without any hash'
);

-- the erasure deletes the history, including the hash its own clearing of the password
-- would have kept; a row left behind is reported by the compliance scan.
SELECT anonymize_user(9885);
INSERT INTO password_history (user_id, password) VALUES (9885, pg_temp.h(42));
SELECT ok(
    (SELECT count(*) FROM password_history WHERE user_id = 9885 AND password <> pg_temp.h(42)) = 0
    AND EXISTS (SELECT 1 FROM fn_compliance_scan()
                WHERE kind = 'erased_user_data' AND location = 'password_history.user_id'),
    'anonymize_user() deletes the history, and the compliance scan reports a row left on an anonymized account'
);

SELECT * FROM finish();
ROLLBACK;
