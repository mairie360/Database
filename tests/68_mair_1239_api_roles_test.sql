BEGIN;
SELECT plan(50);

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
--- 2. EVERY ACCESS, EXECUTED
---
--- Each role runs one statement per privilege on every column of every relation of `public`:
---   SELECT <column> FROM <relation> LIMIT 0
---   INSERT INTO <relation> (<column>) SELECT NULL WHERE FALSE
---   UPDATE <relation> SET <column> = DEFAULT WHERE FALSE
---   DELETE FROM <relation> WHERE FALSE
--- Postgres checks the privileges of a statement before it looks for rows, so none is touched.
--- What passes must be exactly the matrix written below: a grant that is missing fails the test,
--- and so does one that nobody declared.

-- Columns a statement may name: a generated or always-identity column takes no value.
CREATE FUNCTION pg_temp.columns_of(p_relation OID, p_writable BOOLEAN) RETURNS SETOF TEXT AS $$
    SELECT a.attname::TEXT
    FROM pg_attribute a
    WHERE a.attrelid = p_relation AND a.attnum > 0 AND NOT a.attisdropped
      AND NOT (p_writable AND (a.attgenerated <> '' OR a.attidentity = 'a'));
$$ LANGUAGE sql;

-- Tables, partitioned tables and views of `public`, the objects of an extension left out (pgTAP
-- installs its own views there, in the test database only) and the partitions too (reached
-- through their parent, they carry no grant of their own).
CREATE FUNCTION pg_temp.relations() RETURNS TABLE (relation OID, name TEXT, kind "char") AS $$
    SELECT c.oid, c.relname::TEXT, c.relkind
    FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace
      AND c.relkind IN ('r', 'p', 'v')
      AND NOT c.relispartition
      AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e');
$$ LANGUAGE sql;

-- One statement per relation, privilege and column, written before any role is taken.
CREATE TEMP TABLE statements AS
SELECT r.name AS relation, r.kind, 'SELECT' AS privilege, c AS col,
       format('SELECT %I FROM public.%I LIMIT 0', c, r.name) AS sql
FROM pg_temp.relations() r, pg_temp.columns_of(r.relation, FALSE) c
UNION ALL
SELECT r.name, r.kind, 'INSERT', c,
       format('INSERT INTO public.%I (%I) SELECT NULL WHERE FALSE', r.name, c)
FROM pg_temp.relations() r, pg_temp.columns_of(r.relation, TRUE) c
UNION ALL
SELECT r.name, r.kind, 'UPDATE', c,
       format('UPDATE public.%I SET %I = DEFAULT WHERE FALSE', r.name, c)
FROM pg_temp.relations() r, pg_temp.columns_of(r.relation, TRUE) c
UNION ALL
SELECT r.name, r.kind, 'DELETE', '', format('DELETE FROM public.%I WHERE FALSE', r.name)
FROM pg_temp.relations() r;

-- Runs every statement as `p_role` and returns what each one answered: 'ok' or its SQLSTATE.
CREATE FUNCTION pg_temp.probe(p_role TEXT)
RETURNS TABLE (relation TEXT, kind "char", privilege TEXT, col TEXT, outcome TEXT) AS $$
DECLARE
    v_statements JSONB;
    v_statement  JSONB;
BEGIN
    SELECT jsonb_agg(to_jsonb(s)) INTO v_statements FROM statements s;
    EXECUTE format('SET LOCAL ROLE %I', p_role);
    FOR v_statement IN SELECT * FROM jsonb_array_elements(v_statements)
    LOOP
        relation := v_statement->>'relation';
        kind := (v_statement->>'kind')::"char";
        privilege := v_statement->>'privilege';
        col := v_statement->>'col';
        outcome := 'ok';
        BEGIN
            EXECUTE v_statement->>'sql';
        EXCEPTION WHEN OTHERS THEN
            outcome := SQLSTATE;
        END;
        RETURN NEXT;
    END LOOP;
    RESET ROLE;
END;
$$ LANGUAGE plpgsql;

CREATE TEMP TABLE probes AS
SELECT 'auth_api' AS role, * FROM pg_temp.probe('auth_api')
UNION ALL
SELECT 'mairie360_api', * FROM pg_temp.probe('mairie360_api');

-- The matrix. `columns` is '*' for every column, '* but a, b' for all but those, or a list.
CREATE TEMP TABLE matrix (role TEXT, privilege TEXT, relation TEXT, columns TEXT);

-- auth_api: accounts as a sign-in sees them, sessions, second factors. Nothing else.
INSERT INTO matrix VALUES
    ('auth_api', 'SELECT', 'users', 'id, email, is_archived, password, first_connect, status, first_name, last_name, phone_number, phone_country'),
    ('auth_api', 'SELECT', 'v_users_active', 'id'),
    ('auth_api', 'SELECT', 'roles', 'id, name'),
    ('auth_api', 'SELECT', 'user_roles', 'user_id, role_id'),
    ('auth_api', 'SELECT', 'user_notification_settings', '*'),
    ('auth_api', 'SELECT', 'user_totp', '*'),
    ('auth_api', 'SELECT', 'user_backup_codes', '*'),
    ('auth_api', 'SELECT', 'user_passkeys', '*'),
    ('auth_api', 'SELECT', 'two_factor_policy', '*'),
    ('auth_api', 'SELECT', 'sessions', '*'),
    ('auth_api', 'SELECT', 'v_sessions', '*'),
    ('auth_api', 'SELECT', 'session_settings', '*'),
    ('auth_api', 'SELECT', 'session_security_alerts', '*'),
    ('auth_api', 'SELECT', 'password_history', '*'),
    ('auth_api', 'INSERT', 'user_totp', '*'),
    ('auth_api', 'INSERT', 'user_backup_codes', '*'),
    ('auth_api', 'INSERT', 'user_passkeys', '*'),
    ('auth_api', 'INSERT', 'sessions', 'id, user_id, token_hash, device_info, ip_address'),
    ('auth_api', 'UPDATE', 'users', 'password, first_connect, email'),
    ('auth_api', 'UPDATE', 'user_totp', '*'),
    ('auth_api', 'UPDATE', 'user_backup_codes', '*'),
    ('auth_api', 'UPDATE', 'user_passkeys', 'passkey, last_used_at, label'),
    ('auth_api', 'UPDATE', 'sessions', 'token_hash, previous_token_hash, rotated_at, revoked_at'),
    ('auth_api', 'UPDATE', 'session_security_alerts', 'attempts, last_attempt_at, sent_at, last_error, acknowledged_at'),
    ('auth_api', 'DELETE', 'user_backup_codes', '');

-- mairie360_api: the business domains. On accounts and sessions, what its pages do: it never
-- reads a password hash, never opens nor rotates a session, never deletes one.
INSERT INTO matrix
SELECT 'mairie360_api', 'SELECT', t, '* but password'
FROM unnest(ARRAY['users', 'v_users_active', 'v_users_archived', 'v_securable_users']) AS t
UNION ALL
SELECT 'mairie360_api', 'SELECT', t, '*'
FROM unnest(ARRAY[
    'v_users_password_state',
    'user_preferences', 'user_notification_settings', 'user_totp', 'user_backup_codes', 'user_passkeys',
    'two_factor_policy', 'sessions', 'v_sessions', 'session_settings', 'session_security_alerts',
    'connection_logs', 'roles', 'user_roles', 'role_modules', 'services', 'groups', 'group_members',
    'access_control', 'resources', 'permissions', 'rights', 'v_securable_roles', 'v_securable_sessions',
    'v_securable_session_settings', 'v_securable_groups', 'v_securable_events',
    'projects', 'project_members', 'tasks', 'task_comments', 'task_assignees', 'project_task_statuses',
    'project_templates', 'project_template_statuses', 'project_milestones', 'project_comments',
    'task_history', 'project_history', 'project_groups',
    'events', 'event_members', 'recurrence_rules', 'recurrence_members', 'user_calendar_params',
    'conversations', 'conversation_members', 'messages', 'unread_counters', 'conversation_read_cursors',
    'message_mentions', 'message_business_links', 'message_reactions', 'message_group_mentions',
    'message_attachments',
    'courses', 'course_modules', 'course_attachments', 'course_ratings', 'user_courses', 'user_modules',
    'user_content_progress', 'course_reminders', 'elearning_settings', 'notifications']) AS t
UNION ALL
SELECT 'mairie360_api', 'INSERT', t, '*'
FROM unnest(ARRAY[
    'users', 'user_preferences', 'user_notification_settings', 'user_totp', 'user_backup_codes',
    'user_passkeys', 'roles', 'user_roles', 'role_modules', 'services', 'groups', 'group_members',
    'access_control',
    'projects', 'project_members', 'tasks', 'task_comments', 'task_assignees', 'project_task_statuses',
    'project_templates', 'project_template_statuses', 'project_milestones', 'project_comments',
    'project_history', 'project_groups',
    'events', 'event_members', 'recurrence_rules', 'recurrence_members', 'user_calendar_params',
    'conversations', 'conversation_members', 'messages', 'unread_counters', 'conversation_read_cursors',
    'message_mentions', 'message_business_links', 'message_reactions', 'message_group_mentions',
    'message_attachments',
    'messaging_moderation_log',
    'courses', 'course_modules', 'course_attachments', 'course_ratings', 'user_courses', 'user_modules',
    'user_content_progress', 'course_reminders', 'notifications']) AS t
UNION ALL
SELECT 'mairie360_api', 'UPDATE', t, '*'
FROM unnest(ARRAY[
    'users', 'user_preferences', 'user_notification_settings', 'user_totp', 'user_backup_codes',
    'user_passkeys', 'two_factor_policy', 'roles', 'user_roles', 'role_modules', 'services', 'groups',
    'group_members', 'access_control',
    'projects', 'project_members', 'tasks', 'task_comments', 'task_assignees', 'project_task_statuses',
    'project_templates', 'project_template_statuses', 'project_milestones', 'project_comments',
    'events', 'event_members', 'recurrence_rules', 'recurrence_members', 'user_calendar_params',
    'conversations', 'conversation_members', 'messages', 'unread_counters', 'conversation_read_cursors',
    'message_mentions', 'message_business_links', 'message_attachments',
    'courses', 'course_modules', 'course_attachments', 'course_ratings', 'user_courses', 'user_modules',
    'user_content_progress', 'elearning_settings', 'notifications']) AS t
UNION ALL
SELECT 'mairie360_api', 'UPDATE', 'sessions', 'revoked_at'
UNION ALL
SELECT 'mairie360_api', 'UPDATE', 'session_security_alerts', 'acknowledged_at'
UNION ALL
SELECT 'mairie360_api', 'DELETE', t, ''
FROM unnest(ARRAY[
    'user_preferences', 'user_notification_settings', 'user_totp', 'user_backup_codes',
    'user_passkeys', 'roles', 'user_roles', 'role_modules', 'services', 'groups', 'group_members',
    'access_control',
    'projects', 'project_members', 'tasks', 'task_comments', 'task_assignees', 'project_task_statuses',
    'project_templates', 'project_template_statuses', 'project_milestones', 'project_comments',
    'project_groups',
    'events', 'event_members', 'recurrence_rules', 'recurrence_members', 'user_calendar_params',
    'conversations', 'conversation_members', 'messages', 'unread_counters', 'conversation_read_cursors',
    'message_mentions', 'message_business_links', 'message_reactions', 'message_group_mentions',
    'message_attachments',
    'courses', 'course_modules', 'course_attachments', 'course_ratings', 'user_courses', 'user_modules',
    'user_content_progress', 'notifications']) AS t;

-- The matrix, one row per column a statement of the probe names.
CREATE TEMP TABLE expected AS
SELECT m.role, m.privilege, m.relation, ''::TEXT AS col
FROM matrix m WHERE m.privilege = 'DELETE'
UNION ALL
SELECT m.role, m.privilege, m.relation, c
FROM matrix m
CROSS JOIN LATERAL pg_temp.columns_of(('public.' || m.relation)::regclass, m.privilege <> 'SELECT') AS c
WHERE m.privilege <> 'DELETE'
  AND CASE
          WHEN m.columns = '*' THEN TRUE
          WHEN m.columns LIKE '* but %'
              THEN c <> ALL (string_to_array(replace(substr(m.columns, 7), ' ', ''), ','))
          ELSE c = ANY (string_to_array(replace(m.columns, ' ', ''), ','))
      END;

-- Test 7: the matrix names real relations and columns only (a typo would silently expect nothing)
SELECT is_empty(
    $$SELECT m.role, m.relation, c
      FROM matrix m
      CROSS JOIN LATERAL unnest(string_to_array(
          replace(CASE WHEN m.columns LIKE '* but %' THEN substr(m.columns, 7) ELSE m.columns END, ' ', ''),
          ',')) AS c
      WHERE m.columns NOT IN ('*', '')
        AND NOT EXISTS (SELECT 1 FROM pg_attribute a
                        WHERE a.attrelid = ('public.' || m.relation)::regclass AND a.attname = c
                          AND a.attnum > 0 AND NOT a.attisdropped)$$,
    'Every column of the matrix exists'
);

-- Tests 8-15: per role and privilege, the statements that pass are exactly those of the matrix
SELECT set_eq(
    format($$SELECT relation, col FROM probes WHERE role = %L AND privilege = %L AND outcome = 'ok'$$,
           r.role, p.privilege),
    format($$SELECT relation, col FROM expected WHERE role = %L AND privilege = %L$$, r.role, p.privilege),
    format('%s: the %s statements that pass are exactly those of the matrix', r.role, p.privilege)
)
FROM (VALUES (1, 'auth_api'), (2, 'mairie360_api')) AS r(n, role)
CROSS JOIN (VALUES (1, 'SELECT'), (2, 'INSERT'), (3, 'UPDATE'), (4, 'DELETE')) AS p(n, privilege)
ORDER BY r.n, p.n;

-- Test 16: on a table, a statement outside the matrix is refused for the privilege, nothing else
-- (a view may also refuse a write because it is not updatable)
SELECT is_empty(
    $$SELECT role, privilege, relation, col, outcome FROM probes
      WHERE outcome NOT IN ('ok', '42501') AND kind <> 'v'$$,
    'Every refused statement on a table is refused with insufficient_privilege (42501)'
);

-- Test 17: the probe covered every relation, and each role is refused far more than it is granted
SELECT ok(
    (SELECT count(DISTINCT relation) FROM probes WHERE role = 'auth_api')
        = (SELECT count(*) FROM pg_temp.relations())
    AND (SELECT count(*) FROM probes WHERE role = 'auth_api' AND outcome = '42501')
        > 10 * (SELECT count(*) FROM probes WHERE role = 'auth_api' AND outcome = 'ok')
    AND (SELECT count(*) FROM probes WHERE role = 'mairie360_api' AND outcome = '42501') > 100,
    'The probe ran on every relation of public, and found the refusals'
);

-- Test 18: privileges no statement above exercises are held by neither role, on any relation
SELECT is_empty(
    $$SELECT r.name, c.relname FROM unnest(ARRAY['auth_api', 'mairie360_api']) AS r(name)
      CROSS JOIN pg_class c
      WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p', 'v', 'm', 'f')
        AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = c.oid AND d.deptype = 'e')
        AND (has_table_privilege(r.name, c.oid, 'TRUNCATE, REFERENCES, TRIGGER')
             OR has_any_column_privilege(r.name, c.oid, 'REFERENCES'))$$,
    'Neither role can truncate a table, reference it or put a trigger on it'
);

-- Test 19: partitions are reached through their parent only
SELECT is_empty(
    $$SELECT r.name, c.relname FROM unnest(ARRAY['auth_api', 'mairie360_api']) AS r(name)
      CROSS JOIN pg_class c
      WHERE c.relnamespace = 'public'::regnamespace AND c.relispartition
        AND (has_table_privilege(r.name, c.oid, 'SELECT, INSERT, UPDATE, DELETE')
             OR has_any_column_privilege(r.name, c.oid, 'SELECT, INSERT, UPDATE'))$$,
    'Neither role has a privilege on a partition'
);

-- Tests 20-21: sequences. Each role may draw a value (USAGE) from the sequences of the tables it
-- inserts into, reads (SELECT) the one sequence whose value its statement returns, and may reset
-- (UPDATE) none. The three privileges are compared one by one, not as "any of them".
SELECT set_eq(
    format($$SELECT c.relname::TEXT, p.privilege
             FROM pg_class c
             CROSS JOIN unnest(ARRAY['USAGE', 'SELECT', 'UPDATE']) AS p(privilege)
             WHERE c.relnamespace = 'public'::regnamespace
               AND CASE WHEN c.relkind = 'S'
                        THEN has_sequence_privilege(%L, c.oid, p.privilege) ELSE FALSE END$$, r.role),
    format($$SELECT s.relname::TEXT, 'USAGE' FROM pg_class s
             JOIN pg_depend d ON d.objid = s.oid AND d.classid = 'pg_class'::regclass
                             AND d.refclassid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
             JOIN pg_class t ON t.oid = d.refobjid
             WHERE s.relkind = 'S'
               AND t.relname IN (SELECT relation FROM matrix WHERE role = %L AND privilege = 'INSERT'
                                                               AND columns = '*')
             UNION ALL
             SELECT 'user_passkeys_id_seq', 'SELECT'$$, r.role),
    format('%s holds exactly these sequence privileges', r.role)
)
FROM (VALUES (1, 'auth_api'), (2, 'mairie360_api')) AS r(n, role)
ORDER BY r.n;

-- Tests 22-23: functions that run with their owner's rights (SECURITY DEFINER) are the only way
-- around the matrix: each role calls exactly these, signature by signature (an overload added
-- later is a new entry point; trigger functions cannot be called)
SELECT set_eq(
    format($$SELECT p.oid::regprocedure::TEXT FROM pg_proc p
             WHERE p.pronamespace = 'public'::regnamespace AND p.prosecdef
               AND p.prorettype <> 'trigger'::regtype
               AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
               AND has_function_privilege(%L, p.oid, 'EXECUTE')$$, r.role),
    r.functions,
    format('%s calls exactly these SECURITY DEFINER functions', r.role)
)
FROM (VALUES
    (1, 'auth_api', ARRAY['is_admin(integer)', 'session_state(uuid,integer)',
                          'report_suspicious_session_use(uuid,integer,text,inet,text)',
                          'report_refresh_token_reuse(text,integer,inet,text)']),
    (2, 'mairie360_api', ARRAY['is_admin(integer)',
                               'check_access(integer,character varying,character varying,integer)',
                               'session_state(uuid,integer)',
                               'report_suspicious_session_use(uuid,integer,text,inet,text)',
                               'anonymize_user(integer)', 'export_user_data(integer)',
                               'fn_erasure_refusal(integer)',
                               'project_visible_to_user(integer,integer)',
                               'fn_purge_notifications()'])
) AS r(n, role, functions)
ORDER BY r.n;

-- Test 24: and they do run them
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT is_admin(1), (SELECT count(*) FROM session_state(gen_random_uuid(), 1))$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT report_refresh_token_reuse('mair-1239-unknown', 10, NULL, NULL)$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT is_admin(1), check_access(1, 'groups', 'read', 1),
                                                           project_visible_to_user(1, 1),
                                                           (SELECT count(*) FROM session_state(gen_random_uuid(), 1))$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT is_user_anonymized(1)$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT report_refresh_token_reuse('mair-1239-unknown', 10, NULL, NULL)$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT check_access(1, 'groups', 'read', 1)$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT anonymize_user(-1)$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT export_user_data(-1)$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT fn_compliance_scan()$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT fn_apply_retention_policies()$$),
    'ok ok ok 42501 42501 42501 42501 42501 42501 42501',
    'Each role runs its functions and is refused the others (refresh reuse, access guard, erasure, export, compliance, retention)'
);

-- Test 25: nothing outside `public` either: the roles table of the cluster, the Liquibase tables
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT rolpassword FROM pg_authid$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT rolpassword FROM pg_authid$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT * FROM databasechangelog$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT * FROM databasechangelog$$)
        || ' ' || pg_temp.run_as('auth_api', $$ALTER ROLE auth_api SUPERUSER$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$ALTER ROLE mairie360_api CREATEROLE$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$GRANT auth_api TO mairie360_api$$),
    '42501 42501 42501 42501 42501 42501 42501',
    'Neither role reads the password hashes of the cluster or the Liquibase tables, raises itself nor grants its rights'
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
                  (4, $$DELETE FROM sessions WHERE user_id = 3000$$),
                  (5, $$UPDATE sessions SET expires_at = now() + interval '10 years' WHERE user_id = 3000$$),
                  (6, $$SELECT * FROM connection_logs$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501',
    'auth_api cannot change the policy, remove a factor or a passkey, delete or extend a session, nor read the session log'
);

INSERT INTO user_passkeys (id, user_id, credential_id, passkey, label)
VALUES (3000, 3000, '\x4d4149522d313233392d6b6579', '{}'::JSONB, 'Laptop');
INSERT INTO session_security_alerts (id, session_id, user_id, level)
VALUES (3000, gen_random_uuid(), 3000, 'certain');

-- Test 27: what the sign-in screens let an agent do on their own account (rename a passkey,
-- close the alert shown to them), and nothing else of those rows
SELECT is(
    (SELECT string_agg(pg_temp.run_as('auth_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$UPDATE user_passkeys SET label = 'Renamed' WHERE user_id = 3000$$),
                  (2, $$UPDATE session_security_alerts SET acknowledged_at = now() WHERE user_id = 3000$$),
                  (3, $$UPDATE user_passkeys SET provider = 'Forged' WHERE user_id = 3000$$),
                  (4, $$UPDATE user_passkeys SET user_id = 3001 WHERE user_id = 3000$$),
                  (5, $$UPDATE session_security_alerts SET level = 'possible' WHERE user_id = 3000$$),
                  (6, $$UPDATE session_security_alerts SET user_id = 3001 WHERE user_id = 3000$$),
                  (7, $$DELETE FROM session_security_alerts WHERE user_id = 3000$$)) AS q(n, sql)),
    'ok ok 42501 42501 42501 42501 42501',
    'auth_api renames a passkey and acknowledges an alert, and changes nothing else of them'
);

-- Test 28: the two writes reached the rows, and the refused ones left them as they were
SELECT results_eq(
    $$SELECT p.label::TEXT, p.user_id, a.acknowledged_at IS NOT NULL, a.level, a.user_id
      FROM user_passkeys p, session_security_alerts a WHERE p.id = 3000 AND a.id = 3000$$,
    $$VALUES ('Renamed', 3000, TRUE, 'certain', 3000)$$,
    'the passkey is renamed and the alert acknowledged, their owner and level unchanged'
);

DELETE FROM user_passkeys WHERE id = 3000;
DELETE FROM session_security_alerts WHERE id = 3000;

-- Test 29
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT check_access(3000, 'groups', 'read', 3000)$$),
    '42501',
    'auth_api cannot ask for a resource access'
);

---
--- 6. AUTH_API: THE JOURNEY OF AN AGENT, FROM THE FIRST SIGN-IN TO THE LOGOUT
---

-- Test 30: the credentials a sign-in checks
SELECT is(
    pg_temp.run_as('auth_api',
        $$SELECT id, password, first_connect FROM users
          WHERE lower(email) = lower('nora.agent@mair1239.test') AND NOT COALESCE(is_archived, FALSE)
            AND status IS DISTINCT FROM 'suspended'$$),
    'ok',
    'auth_api reads the credentials of the account that signs in'
);

-- Test 31: the role of the token, the policy and the factors of the account
SELECT is(
    pg_temp.run_as('auth_api',
        $$SELECT r.name FROM user_roles ur JOIN roles r ON r.id = ur.role_id WHERE ur.user_id = 3000$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT required, totp_allowed FROM two_factor_policy WHERE id = 1$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT user_id FROM user_totp WHERE user_id = 3000 FOR SHARE$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT login_alerts FROM user_notification_settings WHERE user_id = 3000$$),
    'ok ok ok ok',
    'auth_api reads the role, the second-factor policy, the factors and the alert setting of the account'
);

-- Test 32: forced password change of the first connection (the row is locked first)
SELECT is(
    pg_temp.run_as('auth_api', $$SELECT 1 FROM users WHERE id = 3000 FOR UPDATE$$)
        || ' ' || pg_temp.run_as('auth_api',
            $$UPDATE users SET first_connect = FALSE,
                     password = '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$bmV3aGFzaA'
              WHERE id = 3000 AND first_connect = TRUE RETURNING id$$),
    'ok ok',
    'auth_api sets the password chosen at the first connection'
);

-- Test 33
SELECT is(
    (SELECT first_connect::TEXT || ' ' || (password LIKE '%bmV3aGFzaA')::TEXT FROM users WHERE id = 3000),
    'false true',
    'The new password is stored and the first-connection flag is cleared'
);

-- Test 34: the session, whose connection log is written by a SECURITY DEFINER trigger
SELECT is(
    pg_temp.run_as('auth_api',
        $$INSERT INTO sessions (user_id, token_hash, device_info, ip_address)
          VALUES (3000, 'mair-1239-token', 'pgTAP', '192.0.2.10')$$),
    'ok',
    'auth_api opens a session'
);

-- Test 35
SELECT ok(
    (SELECT expires_at > now() FROM sessions WHERE token_hash = 'mair-1239-token'),
    'The expiry of the session was computed by the database'
);

-- Test 36: refresh
SELECT is(
    pg_temp.run_as('auth_api',
        $$UPDATE sessions SET previous_token_hash = token_hash, token_hash = 'mair-1239-rotated', rotated_at = now()
          WHERE token_hash = 'mair-1239-token'
            AND id = (SELECT id FROM v_sessions WHERE token_hash = 'mair-1239-token' AND is_active = TRUE LIMIT 1)
          RETURNING id, user_id$$),
    'ok',
    'auth_api rotates the refresh token of the session'
);

-- Test 37: logout
SELECT is(
    pg_temp.run_as('auth_api',
        $$UPDATE sessions SET revoked_at = COALESCE(revoked_at, now()) WHERE token_hash = 'mair-1239-rotated'$$),
    'ok',
    'auth_api revokes the session at logout'
);

-- Test 38
SELECT is(
    (SELECT (revoked_at IS NULL)::TEXT || ' ' || previous_token_hash FROM sessions WHERE token_hash = 'mair-1239-rotated'),
    'false mair-1239-token',
    'The session is closed and keeps the token it replaced'
);

---
--- 7. MAIRIE360_API: WHAT ITS PAGES DO ON ACCOUNTS AND SESSIONS, AND EVERY MODULE
---

-- Test: an administrator creates an account with the hash the authentication API computed
SELECT is(
    pg_temp.run_as('mairie360_api',
        $$INSERT INTO users (first_name, last_name, email, password)
          VALUES ('Lou', 'New', 'lou.new@mair1239.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g')$$)
        || ' ' || pg_temp.run_as('mairie360_api',
        $$UPDATE users SET password = '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$cmVzZXRoYXNo', first_connect = FALSE
          WHERE id = 3001$$)
        || ' ' || pg_temp.run_as('mairie360_api',
        $$SELECT id, first_name, last_name, email, status, biography FROM users WHERE id = 3001$$),
    'ok ok ok',
    'mairie360_api creates an account, stores a new password hash and reads the profile'
);

-- Test: but it never reads a hash back, by any path
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$SELECT password FROM users WHERE id = 3001$$),
                  (2, $$SELECT * FROM users WHERE id = 3001$$),
                  (3, $$SELECT id FROM users WHERE password IS NULL$$),
                  (4, $$SELECT password FROM v_users_active WHERE id = 3001$$),
                  (5, $$SELECT * FROM v_users_archived$$),
                  (6, $$SELECT password FROM v_securable_users WHERE id = 3001$$),
                  (7, $$UPDATE users SET first_name = 'X' WHERE id = 3001 RETURNING password$$),
                  (8, $$UPDATE users SET password = password WHERE id = 3001$$),
                  (9, $$UPDATE users SET biography = password WHERE id = 3001$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501 42501 42501',
    'mairie360_api cannot read a password hash: column, whole row, filter, views, RETURNING, copy'
);

-- Test: what it knows of a password is whether there is one
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$SELECT has_password FROM v_users_password_state WHERE id = 3001$$),
                  (2, $$UPDATE v_users_password_state SET id = id WHERE id = 3001$$),
                  (3, $$DELETE FROM v_users_password_state WHERE id = 3001$$)) AS q(n, sql))
        || ' ' || (SELECT has_password::TEXT FROM v_users_password_state WHERE id = 3001)
        || ' ' || (SELECT string_agg(a.attname, ',' ORDER BY a.attnum) FROM pg_attribute a
                   WHERE a.attrelid = 'v_users_password_state'::regclass AND a.attnum > 0),
    'ok 42501 42501 true id,has_password',
    'mairie360_api reads whether an account has a password through a view that carries no hash, read-only'
);

-- Test: sessions are listed and revoked, never opened, rotated, extended nor deleted
SELECT is(
    pg_temp.run_as('mairie360_api', $$SELECT id, user_id, created_at, revoked_at FROM v_sessions WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$UPDATE sessions SET revoked_at = now() WHERE user_id = 3000$$)
        || ' ' || (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$INSERT INTO sessions (user_id, token_hash) VALUES (3001, 'mair-1239-forged')$$),
                  (2, $$UPDATE sessions SET token_hash = 'mair-1239-stolen' WHERE user_id = 3000$$),
                  (3, $$UPDATE sessions SET expires_at = now() + interval '10 years' WHERE user_id = 3000$$),
                  (4, $$UPDATE sessions SET revoked_at = NULL, user_id = 3001 WHERE user_id = 3000$$),
                  (5, $$DELETE FROM sessions WHERE user_id = 3000$$)) AS q(n, sql)),
    'ok ok 42501 42501 42501 42501 42501',
    'mairie360_api lists and revokes sessions, and cannot forge, steal, extend, move nor delete one'
);

-- Test: a revoked session stays revoked: both roles may write the date, neither can clear or move it
SELECT is(
    pg_temp.run_as('mairie360_api', $$UPDATE sessions SET revoked_at = NULL WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('auth_api', $$UPDATE sessions SET revoked_at = NULL WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('auth_api', $$UPDATE sessions SET revoked_at = now() + interval '1 day' WHERE user_id = 3000$$)
        || ' ' || (SELECT count(*) FILTER (WHERE revoked_at IS NULL OR revoked_at > now()) || '/' || count(*)
                   FROM sessions WHERE user_id = 3000)
        || ' ' || (SELECT count(*) FROM v_sessions WHERE user_id = 3000 AND is_active),
    'ok ok ok 0/1 0',
    'A revoked session cannot be reopened nor have its revocation moved, by either role'
);

-- Test: second factors and the policy are managed from its pages; the alerts are only closed
SELECT is(
    pg_temp.run_as('mairie360_api', $$DELETE FROM user_totp WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$UPDATE user_passkeys SET label = 'Renamed' WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$UPDATE two_factor_policy SET required = required WHERE id = 1$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$UPDATE session_security_alerts SET acknowledged_at = now() WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT action_type FROM connection_logs WHERE user_id = 3000$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$UPDATE session_security_alerts SET sent_at = now()$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$DELETE FROM session_security_alerts$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$INSERT INTO two_factor_policy (id) VALUES (2)$$),
    'ok ok ok ok ok 42501 42501 42501',
    'mairie360_api manages factors, passkeys and the policy, closes an alert, and cannot mark one sent nor delete it'
);

-- Test: one statement per module, under the same role
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$UPDATE users SET biography = 'Agent' WHERE id = 3000$$),
                  (2, $$INSERT INTO tasks (project_id, title) VALUES (3000, 'MAIR-1239 task')$$),
                  (3, $$INSERT INTO events (name, start_date, end_date, owner_group_id, created_by)
                        VALUES ('MAIR-1239 event', '2030-01-01 09:00+00', '2030-01-01 10:00+00', 3000, 3001)$$),
                  (4, $$INSERT INTO messages (conversation_id, owner_id, content) VALUES (3000, 3001, 'Hello')$$),
                  (5, $$UPDATE courses SET title = 'MAIR-1239 course, renamed' WHERE id = 3000$$),
                  (6, $$SELECT check_access(3001, 'groups', 'read', 3000), is_admin(3001)$$),
                  (7, $$UPDATE users SET is_archived = TRUE, status = 'archived'
                        WHERE id = 3000 AND is_archived = FALSE$$)) AS q(n, sql)),
    'ok ok ok ok ok ok ok',
    'mairie360_api serves the account, project, calendar, messaging and e-learning modules, and archives an account'
);

-- Test: the row is still there, and its sessions were removed on its behalf
SELECT is(
    (SELECT is_archived::TEXT FROM users WHERE id = 3000)
        || ' ' || (SELECT count(*) FROM sessions WHERE user_id = 3000),
    'true 0',
    'The account archived by mairie360_api is kept, archived, and its sessions are gone'
);

-- Test: outside the perimeter of the business API
SELECT is(
    (SELECT string_agg(pg_temp.run_as('mairie360_api', q.sql), ' ' ORDER BY q.n)
     FROM (VALUES (1, $$DELETE FROM users WHERE id = 3001$$),
                  (2, $$SELECT * FROM users_audit_log$$),
                  (3, $$SELECT * FROM access_logs$$),
                  (4, $$INSERT INTO connection_logs (user_id) VALUES (3000)$$),
                  (5, $$SELECT * FROM compliance_journal$$),
                  (6, $$SELECT fn_compliance_scan()$$),
                  (7, $$SELECT * FROM session_replaced_refresh_tokens$$),
                  (8, $$SELECT * FROM two_factor_policy_audit_log$$),
                  (9, $$UPDATE task_history SET label = 'forged'$$),
                  (10, $$DELETE FROM messaging_moderation_log$$),
                  (11, $$SELECT * FROM messaging_moderation_log$$),
                  (12, $$UPDATE message_reactions SET emoji = 'x'$$),
                  (13, $$DELETE FROM course_reminders$$),
                  (14, $$DELETE FROM retention_policies$$),
                  (15, $$DELETE FROM v_users_active WHERE id = 3001$$),
                  (16, $$DELETE FROM v_users_archived WHERE id = 3000$$)) AS q(n, sql)),
    '42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501 42501',
    'mairie360_api cannot hard-delete a user (the views included), touch the logs and audit trails, rewrite the task history, nor change the retention'
);

SELECT * FROM finish();
ROLLBACK;
