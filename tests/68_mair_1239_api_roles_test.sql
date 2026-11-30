BEGIN;
SELECT plan(38);

-- MAIR-1239: `mairie360_api` (the single business API) and `auth_api` (the authentication API),
-- security/api_roles.sql and security/api_grants.sql. A role only reaches its own perimeter.
-- The migration is run with -D<role>_password in docker-compose-test.yml.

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

-- Relations of `public` on which a role holds one of `p_table_privileges` on the table, or one of
-- `p_column_privileges` on any column (the objects of an extension left out).
CREATE FUNCTION pg_temp.reachable_by(p_role TEXT, p_table_privileges TEXT, p_column_privileges TEXT)
RETURNS SETOF TEXT AS $$
    SELECT c.relname::TEXT
    FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace
      AND c.relkind IN ('r', 'p', 'v')
      -- pgTAP installs its own views in `public`, readable by everyone, in the test database only.
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')
      AND (has_table_privilege(p_role, c.oid, p_table_privileges)
           OR has_any_column_privilege(p_role, c.oid, p_column_privileges))
    ORDER BY 1;
$$ LANGUAGE sql;

-- Columns of a table on which a role holds `p_privilege`.
CREATE FUNCTION pg_temp.columns_of(p_role TEXT, p_table TEXT, p_privilege TEXT) RETURNS SETOF TEXT AS $$
    SELECT a.attname::TEXT
    FROM pg_attribute a
    WHERE a.attrelid = ('public.' || p_table)::regclass
      AND a.attnum > 0 AND NOT a.attisdropped
      AND has_column_privilege(p_role, a.attrelid, a.attnum, p_privilege)
    ORDER BY 1;
$$ LANGUAGE sql;

---
--- 1. ROLES
---

-- Test 1
SELECT is(
    (SELECT count(*)::INT FROM pg_roles
     WHERE rolname IN ('mairie360_api', 'auth_api')
       AND rolcanlogin AND NOT rolinherit
       AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb
       AND NOT rolreplication AND NOT rolbypassrls),
    2,
    'mairie360_api and auth_api are login roles without any administration attribute'
);

-- Test 2
SELECT is(
    (SELECT count(*)::INT FROM pg_authid
     WHERE rolname IN ('mairie360_api', 'auth_api') AND rolpassword LIKE 'SCRAM-SHA-256$%'),
    2,
    'Both roles got the password of their -D<role>_password parameter'
);

-- Test 3: no membership in either direction (pg_read_all_data, another API role...)
SELECT is(
    (SELECT count(*)::INT FROM pg_auth_members m
     JOIN pg_roles r ON r.oid IN (m.roleid, m.member)
     WHERE r.rolname IN ('mairie360_api', 'auth_api')),
    0,
    'Neither role is a member of another role, nor has members'
);

-- Test 4
SELECT is(
    (SELECT count(*)::INT FROM pg_class c JOIN pg_roles r ON r.oid = c.relowner
     WHERE r.rolname IN ('mairie360_api', 'auth_api'))
    + (SELECT count(*)::INT FROM pg_proc p JOIN pg_roles r ON r.oid = p.proowner
       WHERE r.rolname IN ('mairie360_api', 'auth_api')),
    0,
    'Neither role owns a relation or a function'
);

-- Test 5
SELECT is(
    (SELECT count(*)::INT FROM unnest(ARRAY['mairie360_api', 'auth_api']) AS r(name)
     WHERE has_schema_privilege(r.name, 'public', 'CREATE')
        OR has_database_privilege(r.name, current_database(), 'CREATE')),
    0,
    'Neither role can create objects'
);

-- Test 6
SELECT is(
    pg_temp.run_as('auth_api', $$CREATE TABLE mair_1239_forbidden (id INT)$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$CREATE TABLE mair_1239_forbidden (id INT)$$),
    '42501 42501',
    'A CREATE TABLE is refused to both roles'
);

---
--- 2. AUTH_API: PRIVILEGE MATRIX
---

-- Test 7
SELECT results_eq(
    $$SELECT * FROM pg_temp.reachable_by('auth_api', 'SELECT', 'SELECT')$$,
    $$VALUES ('roles'), ('session_security_alerts'), ('sessions'), ('two_factor_policy'),
             ('user_backup_codes'), ('user_notification_settings'), ('user_passkeys'), ('user_roles'),
             ('user_totp'), ('users'), ('v_sessions'), ('v_users_active')$$,
    'auth_api reads accounts, sessions and second factors, and nothing else'
);

-- Test 8
SELECT results_eq(
    $$SELECT * FROM pg_temp.reachable_by('auth_api', 'INSERT, UPDATE, DELETE, TRUNCATE', 'INSERT, UPDATE')$$,
    $$VALUES ('session_security_alerts'), ('sessions'), ('user_backup_codes'), ('user_passkeys'),
             ('user_totp'), ('users')$$,
    'auth_api writes sessions, second factors and the account credentials, and nothing else'
);

-- Test 9
SELECT results_eq(
    $$SELECT * FROM pg_temp.columns_of('auth_api', 'users', 'SELECT')$$,
    $$VALUES ('email'), ('first_connect'), ('first_name'), ('id'), ('is_archived'), ('last_name'),
             ('password'), ('phone_country'), ('phone_number'), ('status')$$,
    'auth_api reads only the columns of users a sign-in and its e-mails need'
);

-- Test 10
SELECT results_eq(
    $$SELECT * FROM pg_temp.columns_of('auth_api', 'users', 'UPDATE')$$,
    $$VALUES ('email'), ('first_connect'), ('password')$$,
    'auth_api updates only the password, the first-connection flag and the confirmed address'
);

-- Test 11
SELECT ok(
    NOT has_table_privilege('auth_api', 'users', 'INSERT, DELETE, TRUNCATE')
        AND NOT has_any_column_privilege('auth_api', 'users', 'INSERT'),
    'auth_api cannot create nor delete accounts'
);

-- Test 12
SELECT results_eq(
    $$SELECT * FROM pg_temp.columns_of('auth_api', 'sessions', 'UPDATE')$$,
    $$VALUES ('previous_token_hash'), ('revoked_at'), ('rotated_at'), ('token_hash')$$,
    'auth_api only rotates and revokes a session'
);

-- Test 13
SELECT ok(
    NOT has_table_privilege('auth_api', 'sessions', 'DELETE, TRUNCATE')
        AND NOT has_column_privilege('auth_api', 'sessions', 'expires_at', 'INSERT, UPDATE'),
    'auth_api cannot delete a session nor choose its expiry'
);

-- Test 14
SELECT results_eq(
    $$SELECT * FROM pg_temp.columns_of('auth_api', 'v_users_active', 'SELECT')$$,
    $$VALUES ('id')$$,
    'auth_api reads only the id through v_users_active'
);

-- Test 15: no sequence but those of the tables it inserts into
SELECT results_eq(
    $$SELECT c.relname::TEXT FROM pg_class c
      WHERE c.relnamespace = 'public'::regnamespace
        AND CASE WHEN c.relkind = 'S' THEN has_sequence_privilege('auth_api', c.oid, 'USAGE') ELSE FALSE END
      ORDER BY 1$$,
    $$SELECT s.relname::TEXT FROM pg_class s
      JOIN pg_depend d ON d.objid = s.oid AND d.deptype IN ('a', 'i')
      JOIN pg_class t ON t.oid = d.refobjid
      WHERE s.relkind = 'S' AND t.relname IN ('user_totp', 'user_backup_codes', 'user_passkeys')
      ORDER BY 1$$,
    'auth_api uses only the sequences of the second-factor tables'
);

-- Test 16
SELECT ok(
    NOT has_function_privilege('auth_api', 'check_access(integer, character varying, character varying, integer)', 'EXECUTE')
        AND NOT has_function_privilege('auth_api', 'anonymize_user(integer)', 'EXECUTE')
        AND NOT has_function_privilege('auth_api', 'export_user_data(integer)', 'EXECUTE')
        AND NOT has_function_privilege('auth_api', 'project_visible_to_user(integer, integer)', 'EXECUTE'),
    'auth_api cannot call the business functions (resource access, erasure, export, project visibility)'
);

-- Test 17
SELECT ok(
    has_function_privilege('auth_api', 'session_state(uuid, integer)', 'EXECUTE')
        AND has_function_privilege('auth_api', 'report_suspicious_session_use(uuid, integer, text, inet, text)', 'EXECUTE')
        AND has_function_privilege('auth_api', 'report_refresh_token_reuse(text, integer, inet, text)', 'EXECUTE'),
    'auth_api can call the session functions of the JWT check and of the refresh'
);

---
--- 3. MAIRIE360_API: PRIVILEGE MATRIX
---

-- Tests 18-20: the business API serves the routes of the five former APIs, so it holds what their
-- roles held and nothing they did not have.
SELECT set_eq(
    $$SELECT table_name::TEXT, privilege_type::TEXT FROM information_schema.table_privileges
      WHERE grantee = 'mairie360_api' AND table_schema = 'public'$$,
    $$SELECT DISTINCT table_name::TEXT, privilege_type::TEXT FROM information_schema.table_privileges
      WHERE grantee IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api')
        AND table_schema = 'public'$$,
    'mairie360_api holds the table privileges of the five former roles, no more'
);
SELECT set_eq(
    $$SELECT table_name::TEXT, column_name::TEXT, privilege_type::TEXT FROM information_schema.column_privileges
      WHERE grantee = 'mairie360_api' AND table_schema = 'public'$$,
    $$SELECT DISTINCT table_name::TEXT, column_name::TEXT, privilege_type::TEXT
      FROM information_schema.column_privileges
      WHERE grantee IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api')
        AND table_schema = 'public'$$,
    'mairie360_api holds the column privileges of the five former roles, no more'
);
SELECT set_eq(
    $$SELECT routine_name::TEXT FROM information_schema.routine_privileges
      WHERE grantee = 'mairie360_api' AND routine_schema = 'public'$$,
    $$SELECT DISTINCT routine_name::TEXT FROM information_schema.routine_privileges
      WHERE grantee IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api')
        AND routine_schema = 'public'$$,
    'mairie360_api may call the functions of the five former roles, no more'
);

-- Test 21
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['mairie360_api', 'auth_api']) AS r(name)
     CROSS JOIN unnest(ARRAY['users_audit_log', 'connection_logs', 'access_logs', 'retention_policies',
                             'databasechangelog', 'databasechangeloglock', 'compliance_journal',
                             'erasure_steps']) AS t(name)
     WHERE (has_table_privilege(r.name, t.name, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
            OR has_any_column_privilege(r.name, t.name, 'SELECT, INSERT, UPDATE, REFERENCES'))
       AND NOT (r.name = 'mairie360_api' AND t.name = 'connection_logs'
                AND NOT has_table_privilege(r.name, t.name, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'))),
    0,
    'Logs, audit, Liquibase and compliance tables are out of reach (mairie360_api only reads connection_logs)'
);

-- Test 22
SELECT is(
    (SELECT count(*)::INT FROM unnest(ARRAY['mairie360_api', 'auth_api']) AS r(name)
     WHERE has_table_privilege(r.name, 'users', 'DELETE, TRUNCATE')),
    0,
    'Neither role can hard-delete users'
);

---
--- 4. SEED
---

INSERT INTO users (id, first_name, last_name, email, password, first_connect)
VALUES
    (3000, 'Nora', 'Agent', 'nora.agent@mair1239.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g', TRUE),
    (3001, 'Sami', 'Owner', 'sami.owner@mair1239.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g', FALSE);
INSERT INTO groups (id, name, owner_id) VALUES (3000, 'MAIR-1239 group', 3001);
INSERT INTO projects (id, title, owner_id) VALUES (3000, 'MAIR-1239 project', 3001);
INSERT INTO conversations (id, title, group_id, kind) VALUES (3000, 'MAIR-1239 chat', 3000, 'group');
INSERT INTO courses (id, title) VALUES (3000, 'MAIR-1239 course');

---
--- 5. AUTH_API: REFUSED OUTSIDE ITS PERIMETER
---

-- Test 23: no business table
SELECT is(
    (SELECT string_agg(pg_temp.run_as('auth_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$SELECT title FROM projects$$), (2, $$SELECT title FROM tasks$$),
                  (3, $$SELECT name FROM events$$), (4, $$SELECT content FROM messages$$),
                  (5, $$SELECT title FROM courses$$), (6, $$SELECT name FROM groups$$),
                  (7, $$SELECT user_id FROM group_members$$), (8, $$SELECT * FROM access_control$$),
                  (9, $$SELECT * FROM user_preferences$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501 42501 42501',
    'auth_api cannot read projects, tasks, events, messages, courses, groups, ACL nor preferences'
);

-- Test 24: the rest of the profile stays with the business API
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT * FROM users WHERE id = 3000$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT email FROM v_users_active WHERE id = 3000$$),
    '42501 42501',
    'auth_api cannot read a whole account, directly or through v_users_active'
);

-- Test 25: account management is not its business
SELECT is(
    (SELECT string_agg(pg_temp.run_as('auth_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$INSERT INTO users (first_name, last_name, email) VALUES ('X', 'Y', 'x.y@mair1239.test')$$),
                  (2, $$UPDATE users SET is_archived = TRUE WHERE id = 3000$$),
                  (3, $$UPDATE users SET status = 'suspended' WHERE id = 3000$$),
                  (4, $$UPDATE users SET first_name = 'Changed' WHERE id = 3000$$),
                  (5, $$DELETE FROM v_users_active WHERE id = 3000$$),
                  (6, $$UPDATE user_roles SET role_id = 1 WHERE user_id = 3000$$),
                  (7, $$INSERT INTO user_roles (user_id, role_id) VALUES (3000, 1)$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501',
    'auth_api cannot create, archive, suspend, rename an account nor change its role'
);

-- Test 26: what belongs to the account security pages of the business API
SELECT is(
    (SELECT string_agg(pg_temp.run_as('auth_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$UPDATE two_factor_policy SET required = TRUE WHERE id = 1$$),
                  (2, $$DELETE FROM user_totp WHERE user_id = 3000$$),
                  (3, $$DELETE FROM user_passkeys WHERE user_id = 3000$$),
                  (4, $$UPDATE user_passkeys SET label = 'Renamed' WHERE user_id = 3000$$),
                  (5, $$DELETE FROM sessions WHERE user_id = 3000$$),
                  (6, $$UPDATE sessions SET expires_at = now() + interval '10 years' WHERE user_id = 3000$$),
                  (7, $$UPDATE session_security_alerts SET acknowledged_at = now()$$),
                  (8, $$SELECT * FROM connection_logs$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501 42501',
    'auth_api cannot change the policy, remove a factor, rename a passkey, delete or extend a session, nor read the session log'
);

-- Test 27
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT check_access(3000, 'groups', 'read', 3000)$$),
    '42501',
    'auth_api cannot ask for a resource access'
);

---
--- 6. AUTH_API: THE JOURNEY OF AN AGENT, FROM THE FIRST SIGN-IN TO THE LOGOUT
---

-- Test 28: the credentials a sign-in checks
SELECT is(
    pg_temp.run_as('auth_api',
        $$SELECT id, password, first_connect FROM users
          WHERE lower(email) = lower('nora.agent@mair1239.test') AND NOT COALESCE(is_archived, FALSE)
            AND status IS DISTINCT FROM 'suspended'$$),
    'ok',
    'auth_api reads the credentials of the account that signs in'
);

-- Test 29: the role of the token, the policy and the factors of the account
SELECT is(
    pg_temp.run_as('auth_api',
        $$SELECT r.name FROM user_roles ur JOIN roles r ON r.id = ur.role_id WHERE ur.user_id = 3000$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT required, totp_allowed FROM two_factor_policy WHERE id = 1$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT user_id FROM user_totp WHERE user_id = 3000 FOR SHARE$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT login_alerts FROM user_notification_settings WHERE user_id = 3000$$),
    'ok ok ok ok',
    'auth_api reads the role, the second-factor policy, the factors and the alert setting of the account'
);

-- Test 30: forced password change of the first connection (the row is locked first)
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT 1 FROM users WHERE id = 3000 FOR UPDATE$$)
        || ' ' || pg_temp.run_as('auth_api',
            $$UPDATE users SET first_connect = FALSE,
                     password = '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$bmV3aGFzaA'
              WHERE id = 3000 AND first_connect = TRUE RETURNING id$$),
    'ok ok',
    'auth_api sets the password chosen at the first connection'
);

-- Test 31
SELECT is(
    (SELECT first_connect::TEXT || ' ' || (password LIKE '%bmV3aGFzaA')::TEXT FROM users WHERE id = 3000),
    'false true',
    'The new password is stored and the first-connection flag is cleared'
);

-- Test 32: the session, whose connection log is written by a SECURITY DEFINER trigger
SELECT is(
    pg_temp.run_as('auth_api',
        $$INSERT INTO sessions (user_id, token_hash, device_info, ip_address)
          VALUES (3000, 'mair-1239-token', 'pgTAP', '192.0.2.10')$$),
    'ok',
    'auth_api opens a session'
);

-- Test 33
SELECT ok(
    (SELECT expires_at > now() FROM sessions WHERE token_hash = 'mair-1239-token'),
    'The expiry of the session was computed by the database'
);

-- Test 34: refresh
SELECT is(
    pg_temp.run_as('auth_api',
        $$UPDATE sessions SET previous_token_hash = token_hash, token_hash = 'mair-1239-rotated', rotated_at = now()
          WHERE token_hash = 'mair-1239-token'
            AND id = (SELECT id FROM v_sessions WHERE token_hash = 'mair-1239-token' AND is_active = TRUE LIMIT 1)
          RETURNING id, user_id$$),
    'ok',
    'auth_api rotates the refresh token of the session'
);

-- Test 35: logout
SELECT is(
    pg_temp.run_as('auth_api',
        $$UPDATE sessions SET revoked_at = COALESCE(revoked_at, now()) WHERE token_hash = 'mair-1239-rotated'$$),
    'ok',
    'auth_api revokes the session at logout'
);

-- Test 36
SELECT is(
    (SELECT (revoked_at IS NULL)::TEXT || ' ' || previous_token_hash FROM sessions WHERE token_hash = 'mair-1239-rotated'),
    'false mair-1239-token',
    'The session is closed and keeps the token it replaced'
);

---
--- 7. MAIRIE360_API: ONE ROLE FOR EVERY MODULE
---

-- Test 37: one statement per module, under the same role
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$UPDATE users SET biography = 'Agent' WHERE id = 3000$$),
                  (2, $$INSERT INTO tasks (project_id, title) VALUES (3000, 'MAIR-1239 task')$$),
                  (3, $$INSERT INTO events (name, start_date, end_date, owner_group_id, created_by)
                        VALUES ('MAIR-1239 event', '2030-01-01 09:00+00', '2030-01-01 10:00+00', 3000, 3001)$$),
                  (4, $$INSERT INTO messages (conversation_id, owner_id, content) VALUES (3000, 3001, 'Hello')$$),
                  (5, $$UPDATE courses SET title = 'MAIR-1239 course, renamed' WHERE id = 3000$$),
                  (6, $$SELECT check_access(3001, 'groups', 'read', 3000), is_admin(3001)$$)) AS q(n, sql)),
    'ok ok ok ok ok ok',
    'mairie360_api serves the account, project, calendar, messaging and e-learning modules'
);

-- Test 38: outside the perimeter of the business API
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$DELETE FROM users WHERE id = 3000$$),
                  (2, $$SELECT * FROM users_audit_log$$),
                  (3, $$SELECT * FROM access_logs$$),
                  (4, $$INSERT INTO connection_logs (user_id) VALUES (3000)$$),
                  (5, $$SELECT * FROM compliance_journal$$),
                  (6, $$SELECT fn_compliance_scan()$$),
                  (7, $$SELECT * FROM databasechangelog$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501',
    'mairie360_api cannot hard-delete a user, read or write the logs, nor act as the compliance service'
);

SELECT * FROM finish();
ROLLBACK;
