BEGIN;
SELECT plan(42);

-- Per-API Postgres roles (MAIR-114): security/api_roles.sql and
-- security/api_grants.sql. The migration is run with -D<role>_password in
-- docker-compose-test.yml, so every role has a password.

-- Runs `p_sql` as `p_role` and returns 'ok' or the SQLSTATE it raised.
-- pgTAP assertions stay outside of it: they need the superuser's temp tables.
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

-- Relations of `public` a role can write to (INSERT, UPDATE or DELETE).
CREATE FUNCTION pg_temp.writable_by(p_role TEXT) RETURNS SETOF TEXT AS $$
    SELECT c.relname::TEXT
    FROM pg_class c
    WHERE c.relnamespace = 'public'::regnamespace
      AND c.relkind IN ('r', 'p', 'v')
      AND has_table_privilege(p_role, c.oid, 'INSERT, UPDATE, DELETE')
    ORDER BY 1;
$$ LANGUAGE sql;

---
--- 1. ROLES
---

-- Test 1: the six roles exist, can log in and have no elevated attribute
SELECT is(
    (SELECT count(*)::INT FROM pg_roles
     WHERE rolname IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api')
       AND rolcanlogin
       AND NOT rolsuper AND NOT rolcreaterole AND NOT rolcreatedb
       AND NOT rolreplication AND NOT rolbypassrls),
    6,
    'Each API has a login role without elevated attributes'
);

-- Test 2: the -D<role>_password parameters were applied
SELECT is(
    (SELECT count(*)::INT FROM pg_authid
     WHERE rolname IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api')
       AND rolpassword LIKE 'SCRAM-SHA-256$%'),
    6,
    'Each API role has a hashed password'
);

---
--- 2. PRIVILEGE MATRIX
---

-- Test 3: logs, audit and Liquibase tables are out of reach of every API, except the session log core_api
-- reads for the administration (MAIR-773)
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
     CROSS JOIN unnest(ARRAY['users_audit_log', 'connection_logs', 'access_logs', 'retention_policies',
                             'databasechangelog', 'databasechangeloglock']) AS t(name)
     WHERE has_table_privilege(r.name, t.name, 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
       AND NOT (r.name = 'core_api' AND t.name = 'connection_logs'
                AND NOT has_table_privilege(r.name, t.name, 'INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER'))),
    0,
    'No API role has any privilege on log, audit or Liquibase tables (core_api only reads connection_logs)'
);

-- Test 4: only core_api can read password hashes
SELECT results_eq(
    $$
    SELECT r.name FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
    WHERE has_column_privilege(r.name, 'users', 'password', 'SELECT')
    $$,
    $$VALUES ('core_api')$$,
    'Only core_api can read users.password'
);

-- Test 4c: the TOTP secrets and backup codes (MAIR-805) are core's business only
SELECT results_eq(
    $$
    SELECT r.name FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
    WHERE has_table_privilege(r.name, 'user_totp', 'SELECT')
       OR has_table_privilege(r.name, 'user_backup_codes', 'SELECT')
       OR has_table_privilege(r.name, 'user_passkeys', 'SELECT')
    $$,
    $$VALUES ('core_api')$$,
    'Only core_api can read user_totp, user_backup_codes and user_passkeys'
);

-- Test 4d: the password history (MAIR-1415) is the authentication API's business only (auth_api)
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
     WHERE has_table_privilege(r.name, 'password_history', 'SELECT, INSERT, UPDATE, DELETE, TRUNCATE, REFERENCES, TRIGGER')
        OR has_any_column_privilege(r.name, 'password_history', 'SELECT, INSERT, UPDATE, REFERENCES')),
    0,
    'No per-domain API role has any privilege on password_history'
);

-- Test 5: users are never hard-deleted, not even by core_api
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
     WHERE has_table_privilege(r.name, 'users', 'DELETE, TRUNCATE')),
    0,
    'No API role can hard-delete users'
);

-- Test 6: no API role can create objects
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
     WHERE has_schema_privilege(r.name, 'public', 'CREATE')),
    0,
    'No API role has CREATE on schema public'
);

-- Tests 7-11: each API writes only to its own domain
SELECT results_eq(
    $$SELECT * FROM pg_temp.writable_by('core_api')$$,
    $$VALUES ('access_control'), ('group_members'), ('groups'), ('role_modules'), ('roles'), ('services'), ('session_security_alerts'), ('sessions'), ('two_factor_policy'),
             ('user_backup_codes'), ('user_notification_settings'),
             ('user_passkeys'), ('user_preferences'), ('user_roles'), ('user_totp'), ('users'), ('v_users_active')$$,
    'core_api writes only to the core domain'
);
SELECT results_eq(
    $$SELECT * FROM pg_temp.writable_by('project_api')$$,
    $$VALUES ('project_comments'), ('project_groups'), ('project_members'), ('project_milestones'), ('project_task_statuses'), ('project_template_statuses'),
             ('project_templates'), ('projects'), ('task_assignees'), ('task_comments'), ('tasks')$$,
    'project_api writes only to the project domain'
);
SELECT results_eq(
    $$SELECT * FROM pg_temp.writable_by('calendar_api')$$,
    $$VALUES ('event_members'), ('events'), ('recurrence_members'), ('recurrence_rules'),
             ('user_calendar_params')$$,
    'calendar_api writes only to the calendar domain'
);
SELECT results_eq(
    $$SELECT * FROM pg_temp.writable_by('message_api')$$,
    $$VALUES ('conversation_members'), ('conversation_read_cursors'), ('conversations'),
             ('message_business_links'), ('message_group_mentions'), ('message_mentions'),
             ('message_reactions'), ('messages'), ('messaging_moderation_log'), ('unread_counters')$$,
    'message_api writes only to the messaging domain'
);
SELECT results_eq(
    $$SELECT * FROM pg_temp.writable_by('elearning_api')$$,
    $$VALUES ('course_attachments'), ('course_modules'), ('course_ratings'), ('course_reminders'), ('courses'),
             ('elearning_settings'), ('user_content_progress'), ('user_courses'), ('user_modules')$$,
    'elearning_api writes only to the e-learning domain'
);

---
--- 3. SEED
---

INSERT INTO users (id, first_name, last_name, email, password)
VALUES
    (2000, 'Paul', 'Owner', 'paul.owner@roles.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g'),
    (2001, 'Lea', 'Member', 'lea.member@roles.test', '$argon2id$v=19$m=16,t=2,p=1$dGVzdHNhbHQ$dGVzdGhhc2g');

INSERT INTO groups (id, name, owner_id) VALUES (2000, 'Roles test group', 2000);
INSERT INTO group_members (group_id, user_id) VALUES (2000, 2001);

INSERT INTO projects (id, title, owner_id) VALUES (2000, 'Roles test project', 2000);
INSERT INTO project_members (project_id, user_id) VALUES (2000, 2001);
INSERT INTO tasks (id, project_id, title, assigned_to) VALUES (2000, 2000, 'Roles test task', 2001);

INSERT INTO conversations (id, title, group_id, kind) VALUES (2000, 'Roles test chat', 2000, 'group');

INSERT INTO courses (id, title) VALUES (2000, 'Roles test course');
INSERT INTO course_modules (id, course_id, title, sort_order) VALUES (2000, 2000, 'Only module', 1);

---
--- 4. CORE_API
---

-- Test 12: login writes connection_logs through a SECURITY DEFINER trigger
SELECT is(
    pg_temp.run_as('core_api',
        $$INSERT INTO sessions (user_id, token_hash) VALUES (2001, 'roles-test-token')$$),
    'ok',
    'core_api can open a session (connection log written by the trigger)'
);

-- Test 13: archiving cleans other domains through SECURITY DEFINER triggers
SELECT is(
    pg_temp.run_as('core_api', $$UPDATE users SET is_archived = TRUE WHERE id = 2001$$),
    'ok',
    'core_api can archive a user who belongs to a project'
);

-- Test 14
SELECT is(
    (SELECT count(*)::INT FROM project_members WHERE user_id = 2001)
        + (SELECT count(*)::INT FROM tasks WHERE assigned_to = 2001),
    0,
    'Archiving by core_api removed project memberships and task assignments'
);

-- Test 15
SELECT is(
    pg_temp.run_as('core_api', $$SELECT title FROM projects$$),
    '42501',
    'core_api cannot read projects'
);

-- Test 16: ownership check before granting an ACL on an event
SELECT is(
    pg_temp.run_as('core_api', $$SELECT EXISTS(SELECT 1 FROM events WHERE id = 1 AND owner_id = 1)$$),
    'ok',
    'core_api can check event ownership'
);

---
--- 5. PROJECT_API
---

-- Test 17
SELECT is(
    pg_temp.run_as('project_api', $$SELECT password FROM users$$),
    '42501',
    'project_api cannot read password hashes'
);

-- Test 18: task_history is written by the status trigger
SELECT is(
    pg_temp.run_as('project_api', $$UPDATE tasks SET status = 'in_progress' WHERE id = 2000$$),
    'ok',
    'project_api can change a task status'
);

-- Test 19
SELECT is(
    pg_temp.run_as('project_api', $$SELECT content FROM messages$$),
    '42501',
    'project_api cannot read messages'
);

---
--- 6. CALENDAR_API
---

-- Test 20: group events get their ACL through a SECURITY DEFINER trigger
SELECT is(
    pg_temp.run_as('calendar_api',
        $$INSERT INTO events (name, start_date, end_date, owner_group_id, created_by)
          VALUES ('Roles test event', '2030-01-01 09:00+00', '2030-01-01 10:00+00', 2000, 2000)$$),
    'ok',
    'calendar_api can create a group event'
);

-- Test 21
SELECT ok(
    EXISTS (
        SELECT 1 FROM access_control ac
        JOIN events e ON e.id = ac.resource_instance_id
        WHERE e.name = 'Roles test event' AND ac.group_id = 2000
    ),
    'The group event ACL was written on behalf of calendar_api'
);

---
--- 7. MESSAGE_API
---

-- Test 22: the unread counter trigger reads group_members
SELECT is(
    pg_temp.run_as('message_api',
        $$INSERT INTO messages (conversation_id, owner_id, content) VALUES (2000, 2000, 'Hello')$$),
    'ok',
    'message_api can post in a group conversation'
);

-- Test 23 (user 2001 was archived above but is still a group member)
SELECT is(
    (SELECT unread_count FROM unread_counters WHERE conversation_id = 2000 AND user_id = 2001),
    1,
    'The other group member got an unread counter'
);

-- Test 24
SELECT is(
    pg_temp.run_as('message_api', $$SELECT id FROM users WHERE id = 2000$$),
    'ok',
    'message_api can check that a user exists (JWT middleware)'
);

-- Test 25
SELECT is(
    pg_temp.run_as('message_api', $$SELECT phone_number FROM users$$),
    '42501',
    'message_api cannot read user details'
);

-- Test 25a: GET /api/v1/ of Message_API shows the direct contact's name and
-- searches the members' names (MAIR-507); it answered 42501 in dev.
SELECT is(
    pg_temp.run_as('message_api', $$SELECT id, first_name, last_name FROM users WHERE id = 2000$$),
    'ok',
    'message_api can read user names'
);

-- Test 25b: group mentions (MAIR-1155) list the groups of the members by name.
SELECT is(
    pg_temp.run_as('message_api', $$SELECT id, name FROM groups WHERE id = 2000$$),
    'ok',
    'message_api can read group names'
);

-- Test 25c
SELECT is(
    pg_temp.run_as('message_api', $$SELECT description FROM groups$$),
    '42501',
    'message_api cannot read group details'
);

-- Test 25d: a task link carries its project, an event link its start (MAIR-1166).
SELECT is(
    pg_temp.run_as('message_api', $$SELECT t.id, t.project_id, e.id, e.start_date FROM tasks t, events e LIMIT 1$$),
    'ok',
    'message_api can read the project of a task and the start of an event'
);

-- Test 25e
SELECT is(
    pg_temp.run_as('message_api', $$SELECT title FROM tasks$$),
    '42501',
    'message_api cannot read task details'
);

-- Test 25f
SELECT is(
    pg_temp.run_as('message_api', $$SELECT name FROM events$$),
    '42501',
    'message_api cannot read event details'
);

---
--- 7b. EVERY API (MAIR-531)
---

-- Test 25b: api_lib (>= 3.0.0) runs this query (is_user_active_by_id) on every
-- authenticated request, so every API role must read users.is_archived.
-- project_api and message_api answered 42501.
SELECT is_empty(
    $q$SELECT r.name || ': ' || pg_temp.run_as(r.name,
           $$SELECT EXISTS(SELECT 1 FROM users WHERE id = 2000 AND NOT COALESCE(is_archived, false))
             AS is_user_active$$)
       FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
       WHERE pg_temp.run_as(r.name,
           $$SELECT EXISTS(SELECT 1 FROM users WHERE id = 2000 AND NOT COALESCE(is_archived, false))
             AS is_user_active$$) <> 'ok'$q$,
    'Every API role can run the is_user_active check of api_lib'
);

-- Test 25c: an account is found by its e-mail in the JWT middleware of every API; only
-- core_api could run it before MAIR-556.
SELECT is_empty(
    $q$SELECT r.name FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
       WHERE pg_temp.run_as(r.name,
           $$SELECT (array_agg(id))[1] FROM users
             WHERE lower(email) = lower('paul.owner@roles.test') AND NOT COALESCE(is_archived, false)
             HAVING count(*) = 1$$) <> 'ok'$q$,
    'Every API role can resolve an e-mail to its account'
);

---
--- 7c. COMPLIANCE_API (MAIR-556)
---

-- Test 25d: it writes only its own tables, the journal and the erasure steps (MAIR-498)
SELECT set_eq(
    $$SELECT * FROM pg_temp.writable_by('compliance_api')$$,
    ARRAY['compliance_journal', 'erasure_steps'],
    'compliance_api writes only its journal and the erasure steps'
);

-- Test 25e
SELECT is(
    pg_temp.run_as('compliance_api', $$SELECT first_name FROM users$$),
    '42501',
    'compliance_api cannot read user names'
);

---
--- 8. ELEARNING_API
---

-- Test 26: the progress trigger updates user_courses
SELECT is(
    pg_temp.run_as('elearning_api',
        $$INSERT INTO user_modules (user_id, module_id, is_completed) VALUES (2000, 2000, TRUE)$$),
    'ok',
    'elearning_api can complete a module'
);

-- Test 27
SELECT is(
    (SELECT status::TEXT FROM user_courses WHERE user_id = 2000 AND course_id = 2000),
    'completed',
    'Completing the only module completed the course'
);

-- Test 28
SELECT is(
    pg_temp.run_as('elearning_api',
        $$INSERT INTO events (name, start_date, end_date, owner_id)
          VALUES ('Forbidden', '2030-01-01 09:00+00', '2030-01-01 10:00+00', 2000)$$),
    '42501',
    'elearning_api cannot create events'
);

---
--- 9. SHARED
---

-- Test 29: check_access and is_admin work for every API
SELECT is(
    (SELECT count(*)::INT
     FROM unnest(ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api', 'compliance_api']) AS r(name)
     WHERE pg_temp.run_as(r.name, $$SELECT check_access(2000, 'groups', 'read', 2000), is_admin(2000)$$) = 'ok'),
    6,
    'Every API role can call check_access and is_admin'
);

-- Test 30: check_access writes access_logs, so only the API roles may call it
-- (MAIR-413).
SELECT ok(
    NOT has_function_privilege('public', 'check_access(integer, character varying, character varying, integer)', 'EXECUTE'),
    'PUBLIC cannot call check_access'
);

SELECT * FROM finish();
ROLLBACK;
