-- Privileges of the per-API roles created in security/api_roles.sql (MAIR-114).
--
-- Each API gets full DML on the tables of its own domain, and read-only
-- access (column-level where possible) to the few tables of other domains its
-- queries actually read. Scopes were derived from the SQL of APIs/Core_API,
-- Project_API, Calendar_API, Message_API, ELearning_API, Compliance_API and
-- API_lib. Since MAIR-556 the API tests run their queries as these roles, so a
-- missing grant fails the API's CI.
--
-- The merged platform runs two APIs on this schema. `mairie360_api` is the role of the single
-- business API and `auth_api` the role of the authentication API (sign-in, second factor,
-- passkey sign-in, password reset, refresh, logout). Each one only reaches its own perimeter:
-- their sections are at the end of this file, and tests/68_mair_1239_api_roles_test.sql runs
-- every statement they may and may not run. The five per-domain roles above them belong to the
-- former APIs and stay until nothing connects with them.
--
-- This file is the single source of truth: it first revokes everything the
-- API roles hold in `public`, then grants again, and runs on every update so
-- tables recreated by a release get their grants back. A new table is NOT
-- reachable by any API until it is added here.
--
-- Logging, audit and cross-domain cleanup happen in SECURITY DEFINER
-- functions (check_access, is_admin, session/audit log triggers,
-- fn_archive_user, fn_check_can_delete_user, fn_set_group_accesses), so no API
-- needs access to users_audit_log, connection_logs, access_logs, or to
-- another domain's tables just because one of its statements fires a trigger.
-- core_api only reads connection_logs for the administration (MAIR-773).

-- ---------------------------------------------------------------------------
-- Reset
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_role TEXT;
BEGIN
    FOREACH v_role IN ARRAY ARRAY['core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api',
                                  'compliance_api', 'mairie360_api', 'auth_api']
    LOOP
        -- ALL TABLES covers views too, and revoking a table privilege also
        -- revokes the matching column privileges.
        EXECUTE format('REVOKE ALL ON ALL TABLES IN SCHEMA public FROM %I', v_role);
        EXECUTE format('REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM %I', v_role);
        -- Functions too: a grant removed from this file must not survive on an existing database.
        EXECUTE format('REVOKE ALL ON ALL FUNCTIONS IN SCHEMA public FROM %I', v_role);
        EXECUTE format('REVOKE CREATE ON SCHEMA public FROM %I', v_role);
        EXECUTE format('GRANT USAGE ON SCHEMA public TO %I', v_role);
        EXECUTE format('GRANT CONNECT ON DATABASE %I TO %I', current_database(), v_role);
    END LOOP;
END;
$$;

-- ---------------------------------------------------------------------------
-- Shared by every API
-- ---------------------------------------------------------------------------
-- API_lib's JwtMiddleware, on every authenticated request of every API:
-- is_user_active_by_id reads `id` and `is_archived` (MAIR-531); `email` stays readable by every
-- API role (it answered 42501 outside core_api before MAIR-556).
GRANT SELECT (id, email, is_archived) ON users
    TO core_api, project_api, calendar_api, message_api, elearning_api, compliance_api,
       mairie360_api, auth_api;
-- check_access() and is_admin() are SECURITY DEFINER, so RightMiddleware /
-- AdminMiddleware work for every API without reading the RBAC tables.
-- check_access() writes access_logs, so it is revoked from PUBLIC
-- (access/fn_check_access.sql) and granted to the API roles only (MAIR-413).
GRANT EXECUTE ON FUNCTION check_access(INT, VARCHAR, VARCHAR, INT)
    TO core_api, project_api, calendar_api, message_api, elearning_api, compliance_api,
       mairie360_api;
-- JWT middleware (MAIR-772, MAIR-773): the state of a session when its Redis key is missing, and the report of a
-- suspicious use of a session. SECURITY DEFINER: no API but core_api reads `sessions`.
GRANT EXECUTE ON FUNCTION session_state(UUID, INT),
    report_suspicious_session_use(UUID, INT, TEXT, INET, TEXT)
    TO core_api, project_api, calendar_api, message_api, elearning_api, compliance_api,
       mairie360_api, auth_api;

-- ---------------------------------------------------------------------------
-- core_api: users, auth, sessions, roles, groups, RBAC and ACL
-- ---------------------------------------------------------------------------
-- Users are never hard-deleted: archiving goes through UPDATE or v_users_active.
GRANT SELECT, INSERT, UPDATE ON users TO core_api;
GRANT SELECT, DELETE ON v_users_active TO core_api;
GRANT SELECT ON v_users_archived TO core_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_preferences, user_notification_settings TO core_api;

-- Second factor (MAIR-805): TOTP secret (sealed by Core) and hashed backup codes, Core's business only.
-- Rows are deleted when the 2FA is disabled or reset by an administrator.
GRANT SELECT, INSERT, UPDATE, DELETE ON user_totp, user_backup_codes TO core_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_passkeys TO core_api;
GRANT USAGE, SELECT ON SEQUENCE user_passkeys_id_seq TO core_api;

-- Two-factor policy of the instance (MAIR-808): the single row is read and updated by Core, never
-- inserted or deleted. Its audit log has no API privilege: a SECURITY DEFINER trigger writes it.
GRANT SELECT, UPDATE ON two_factor_policy TO core_api;

GRANT SELECT, INSERT, UPDATE, DELETE ON sessions TO core_api;
GRANT SELECT ON v_sessions, session_settings TO core_api;
-- Stolen-session alerts (MAIR-773): queued by report_suspicious_session_use(), sent by Core (sent_at, attempts,
-- last_error) and closed by the agent (acknowledged_at). The session log is read for the administration.
GRANT SELECT, UPDATE ON session_security_alerts TO core_api;
-- Reuse of a replaced refresh token: SECURITY DEFINER, core_api has no access to
-- session_replaced_refresh_tokens.
GRANT EXECUTE ON FUNCTION report_refresh_token_reuse(TEXT, INT, INET, TEXT) TO core_api;
GRANT SELECT ON connection_logs TO core_api;

GRANT SELECT, INSERT, UPDATE, DELETE ON roles, user_roles TO core_api;
-- Modules a role opens (MAIR-916) and the services of the mairie (MAIR-923), Core's business only.
GRANT SELECT, INSERT, UPDATE, DELETE ON role_modules, services TO core_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON groups, group_members TO core_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON access_control TO core_api;
GRANT SELECT ON resources, permissions, rights TO core_api;
GRANT SELECT ON v_securable_users, v_securable_roles, v_securable_sessions,
    v_securable_session_settings, v_securable_groups TO core_api;

-- IsOwnerQueryView reads `owner_id` of any securable resource before an ACL
-- is granted on it; `events` is the only one outside core's domain.
GRANT SELECT (id, owner_id) ON events TO core_api;
-- Number of projects of each group on the administration cards (MAIR-923 F20): read only.
GRANT SELECT (group_id) ON project_groups TO core_api;

-- Erasure and export of a user's data (MAIR-289): SECURITY DEFINER, they touch every domain.
GRANT EXECUTE ON FUNCTION anonymize_user(INT), export_user_data(INT) TO core_api;

-- ---------------------------------------------------------------------------
-- project_api: projects and tasks
-- ---------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE, DELETE ON projects, project_members, tasks, task_comments,
    task_assignees TO project_api;
-- Statuses of each project and the project templates they are copied from (MAIR-566).
GRANT SELECT, INSERT, UPDATE, DELETE ON project_task_statuses, project_templates,
    project_template_statuses TO project_api;
-- Written only by the SECURITY DEFINER fn_log_task_change() trigger (MAIR-393).
GRANT SELECT ON task_history TO project_api;
-- Projects V2 (epic MAIR-822): milestones (MAIR-1086) and comments (MAIR-1089) of a project.
GRANT SELECT, INSERT, UPDATE, DELETE ON project_milestones, project_comments TO project_api;

-- Author names, manager roles and team (group) visibility.
GRANT SELECT (first_name, last_name) ON users TO project_api;
GRANT SELECT ON roles, user_roles, group_members TO project_api;
-- Groups linked to a project (their members see it): existence check and names.
GRANT SELECT, INSERT, DELETE ON project_groups TO project_api;
GRANT SELECT (id, name) ON groups TO project_api;

-- ---------------------------------------------------------------------------
-- calendar_api: events and recurrences
-- ---------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE, DELETE ON events, event_members, recurrence_rules,
    recurrence_members, user_calendar_params TO calendar_api;
GRANT SELECT ON v_securable_events TO calendar_api;

-- Manager roles and shared groups (member validation reads `id` and
-- `is_archived`, granted to every API above).
GRANT SELECT ON roles, user_roles, group_members TO calendar_api;

-- ---------------------------------------------------------------------------
-- message_api: conversations and messages
-- ---------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE, DELETE ON conversations, conversation_members,
    messages, unread_counters, conversation_read_cursors, message_mentions,
    message_business_links TO message_api;
-- Messaging V2 (MAIR-1155): reactions (idempotent through their key, no UPDATE) and group mentions
-- (replaced as a whole when a message is edited).
GRANT SELECT, INSERT, DELETE ON message_reactions, message_group_mentions TO message_api;

-- Group conversations notify every member of the group
-- (fn_auto_increment_unread_counter).
GRANT SELECT ON group_members TO message_api;
-- Group mentions (MAIR-1155): the suggestions list the groups of the members by name, and a mention
-- is checked against them.
GRANT SELECT (id, name) ON groups TO message_api;

-- The chat list, the chat header and the member list show the members' names (MAIR-507).
GRANT SELECT (first_name, last_name) ON users TO message_api;

-- Moderation by administrators (MAIR-394): the log is append-only for the API.
GRANT INSERT ON messaging_moderation_log TO message_api;

-- Links of a message (MAIR-1166): the pages of the Projects and Calendar fronts are addressed by
-- `?project=<id>&task=<id>` and `?date=<day>&event=<id>`, so a task link carries its project and an
-- event link its start. Only these columns: the titles and the rest stay with their own API.
GRANT SELECT (id, project_id) ON tasks TO message_api;
GRANT SELECT (id, start_date) ON events TO message_api;
-- A project or task link is allowed when its project is visible to the author, the rule of
-- Project_API (MAIR-1166): the function reads the RBAC and project tables itself (SECURITY DEFINER).
GRANT EXECUTE ON FUNCTION project_visible_to_user(INT, INT) TO message_api;

-- ---------------------------------------------------------------------------
-- elearning_api: courses and learner progress
-- ---------------------------------------------------------------------------
GRANT SELECT, INSERT, UPDATE, DELETE ON courses, course_modules, course_attachments,
    course_ratings, user_courses, user_modules, user_content_progress TO elearning_api;

-- Reminders of a mandatory course (MAIR-1150): written by an administrator, read by the agent.
GRANT SELECT, INSERT ON course_reminders TO elearning_api;
-- Yearly training goal of the instance (MAIR-1144): read by every agent, changed by an administrator.
GRANT SELECT, UPDATE ON elearning_settings TO elearning_api;

-- Learner list for the admin screens, and the participation per service of the mairie (MAIR-1150).
GRANT SELECT (first_name, last_name, service_id) ON users TO elearning_api;
GRANT SELECT (id, name) ON services TO elearning_api;

-- ---------------------------------------------------------------------------
-- compliance_api: the per-instance compliance service (MAIR-498)
-- ---------------------------------------------------------------------------
-- Beyond the shared users (id, email, is_archived) grant of every API role (MAIR-556, JWT
-- middleware), no read on the personal tables: the scan and the erasure targets come from
-- SECURITY DEFINER functions that return counts and locations (security/compliance.sql); the
-- erasure itself is anonymize_user() (MAIR-289), checked first by fn_erasure_refusal(); the archived
-- accounts past their retention come from fn_archived_overdue_users(). The journal is append-only
-- for it too.
GRANT SELECT, INSERT ON compliance_journal TO compliance_api;
GRANT SELECT, INSERT, UPDATE ON erasure_steps TO compliance_api;
GRANT EXECUTE ON FUNCTION fn_compliance_scan() TO compliance_api;
GRANT EXECUTE ON FUNCTION fn_erasure_targets(INT) TO compliance_api;
GRANT EXECUTE ON FUNCTION anonymize_user(INT) TO compliance_api;
GRANT EXECUTE ON FUNCTION is_user_anonymized(INT) TO compliance_api;
GRANT EXECUTE ON FUNCTION fn_erasure_refusal(INT), fn_archived_overdue_users() TO compliance_api;
-- What it does on a finding of the scan: purge the data left on an anonymized account
-- (erased_user_data) and apply the retention policies (retention_overdue), as the CronJob does.
GRANT EXECUTE ON FUNCTION fn_purge_erased_user_data(), fn_apply_retention_policies() TO compliance_api;

-- ---------------------------------------------------------------------------
-- auth_api: the authentication API (sign-in, second factor, refresh, logout)
-- ---------------------------------------------------------------------------
-- Accounts: the credentials and state a sign-in checks, the names and address its e-mails use.
-- It never creates, archives nor lists accounts, and reads no other profile column.
GRANT SELECT (password, first_connect, status, first_name, last_name, phone_number, phone_country)
    ON users TO auth_api;
-- Password set by a reset, an invitation or the forced change of a first connection, and the
-- address an agent confirms from the link sent to it.
GRANT UPDATE (password, first_connect, email) ON users TO auth_api;
-- The hashes of the last five passwords of an account (MAIR-1415), to refuse one used recently.
-- Read only: the trigger on users.password writes them (users/trigger_password_history.sql).
GRANT SELECT ON password_history TO auth_api;
-- Existence of an active account, by id only: the view carries every column of `users`.
GRANT SELECT (id) ON v_users_active TO auth_api;
-- Role name written in the session token, and the administrators a stolen-session alert goes to.
GRANT SELECT (id, name) ON roles TO auth_api;
GRANT SELECT (user_id, role_id) ON user_roles TO auth_api;
-- Whether the agent wants an e-mail when a new device signs in.
GRANT SELECT ON user_notification_settings TO auth_api;

-- Second factor at sign-in and the enrolment the policy makes mandatory: it checks and spends
-- codes, enrols a first factor, replaces the backup codes, and lets an agent add and rename a
-- passkey from the sign-in screens. Disabling a factor, deleting a passkey and changing the
-- policy belong to the business API.
GRANT SELECT, INSERT, UPDATE ON user_totp TO auth_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_backup_codes TO auth_api;
GRANT SELECT, INSERT ON user_passkeys TO auth_api;
GRANT UPDATE (passkey, last_used_at, label) ON user_passkeys TO auth_api;
GRANT USAGE, SELECT ON SEQUENCE user_passkeys_id_seq TO auth_api;
GRANT SELECT ON two_factor_policy TO auth_api;

-- Sessions: opened at sign-in, rotated by a refresh, closed by a logout or a password change.
-- Never deleted, and the expiry is computed by the database.
GRANT SELECT ON sessions, v_sessions TO auth_api;
GRANT INSERT (id, user_id, token_hash, device_info, ip_address) ON sessions TO auth_api;
GRANT UPDATE (token_hash, previous_token_hash, rotated_at, revoked_at) ON sessions TO auth_api;
-- The expiry is set by a trigger that runs with the caller's rights and reads the session
-- duration of the instance.
GRANT SELECT ON session_settings TO auth_api;
GRANT EXECUTE ON FUNCTION report_refresh_token_reuse(TEXT, INT, INET, TEXT) TO auth_api;
-- Stolen-session alerts: it sends the queued ones and records the delivery, and the agent it
-- shows one to at sign-in acknowledges it there.
GRANT SELECT ON session_security_alerts TO auth_api;
GRANT UPDATE (attempts, last_attempt_at, sent_at, last_error, acknowledged_at) ON session_security_alerts TO auth_api;

-- ---------------------------------------------------------------------------
-- mairie360_api: the single business API (accounts, groups, roles, projects, calendar,
-- messaging, e-learning)
-- ---------------------------------------------------------------------------
-- Accounts. The business API manages them (creation, profile, archive, suspension) and stores the
-- password hash the authentication API computed, but can never read a hash back: checking a
-- password is the authentication API's business. `password` is therefore left out of every
-- read, on the table and on the views that carry its columns.
DO $$
DECLARE
    v_relation TEXT;
    v_columns  TEXT;
BEGIN
    FOREACH v_relation IN ARRAY ARRAY['users', 'v_users_active', 'v_users_archived', 'v_securable_users']
    LOOP
        SELECT string_agg(quote_ident(a.attname), ', ' ORDER BY a.attnum) INTO v_columns
        FROM pg_attribute a
        WHERE a.attrelid = ('public.' || v_relation)::regclass
          AND a.attnum > 0 AND NOT a.attisdropped
          AND a.attname <> 'password';
        EXECUTE format('GRANT SELECT (%s) ON %I TO mairie360_api', v_columns, v_relation);
    END LOOP;
END;
$$;
-- Whether an account has a password yet (the administration shows it as invited until then):
-- one boolean per account, through a view that never carries the hash.
GRANT SELECT ON v_users_password_state TO mairie360_api;
-- Users are never hard-deleted: an account is archived with an UPDATE (the sessions of the
-- account are removed by a SECURITY DEFINER trigger). No DELETE is granted, on the table or on
-- the views.
GRANT INSERT, UPDATE ON users TO mairie360_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON user_preferences, user_notification_settings TO mairie360_api;

-- Account security pages: an agent manages their own factors and passkeys, an administrator
-- resets them and sets the policy of the instance.
GRANT SELECT, INSERT, UPDATE, DELETE ON user_totp, user_backup_codes, user_passkeys TO mairie360_api;
GRANT USAGE, SELECT ON SEQUENCE user_passkeys_id_seq TO mairie360_api;
GRANT SELECT, UPDATE ON two_factor_policy TO mairie360_api;

-- Sessions: listed and revoked from the account and administration pages. Opening and rotating
-- one is the authentication API's business, and none is ever deleted.
GRANT SELECT ON sessions, v_sessions, session_settings TO mairie360_api;
GRANT UPDATE (revoked_at) ON sessions TO mairie360_api;
-- Stolen-session alerts: shown to the agent, who closes the message; the session log is read for
-- the administration. Sending them is the authentication API's business.
GRANT SELECT ON session_security_alerts, connection_logs TO mairie360_api;
GRANT UPDATE (acknowledged_at) ON session_security_alerts TO mairie360_api;

-- Roles, the modules they open, the services of the mairie, groups, ACL.
GRANT SELECT, INSERT, UPDATE, DELETE ON roles, user_roles, role_modules, services TO mairie360_api;
GRANT SELECT, INSERT, UPDATE, DELETE ON groups, group_members, access_control TO mairie360_api;
GRANT SELECT ON resources, permissions, rights TO mairie360_api;
GRANT SELECT ON v_securable_roles, v_securable_sessions, v_securable_session_settings,
    v_securable_groups, v_securable_events TO mairie360_api;

-- Erasure and export of a user's data, and the project visibility rule of the message links:
-- SECURITY DEFINER, they read every domain themselves. The erasure goes through the compliance
-- service, which runs anonymize_user(); the API only checks first whether it would be refused
-- (fn_erasure_refusal). The grant on anonymize_user() stays for the API release in prod.
GRANT EXECUTE ON FUNCTION anonymize_user(INT), export_user_data(INT), fn_erasure_refusal(INT),
    project_visible_to_user(INT, INT) TO mairie360_api;

-- Projects and tasks. `task_history` is written only by the SECURITY DEFINER trigger.
GRANT SELECT, INSERT, UPDATE, DELETE ON projects, project_members, tasks, task_comments,
    task_assignees, project_task_statuses, project_templates, project_template_statuses,
    project_milestones, project_comments TO mairie360_api;
GRANT SELECT ON task_history TO mairie360_api;
-- The closures and reopenings of a project are written by the API in the transaction of the change
-- (it knows the author) and never edited.
GRANT SELECT, INSERT ON project_history TO mairie360_api;
GRANT SELECT, INSERT, DELETE ON project_groups TO mairie360_api;

-- Calendar.
GRANT SELECT, INSERT, UPDATE, DELETE ON events, event_members, recurrence_rules,
    recurrence_members, user_calendar_params TO mairie360_api;

-- Messaging. Reactions and group mentions are never updated; the moderation log is append-only.
GRANT SELECT, INSERT, UPDATE, DELETE ON conversations, conversation_members, messages,
    unread_counters, conversation_read_cursors, message_mentions, message_business_links
    TO mairie360_api;
GRANT SELECT, INSERT, DELETE ON message_reactions, message_group_mentions TO mairie360_api;
GRANT INSERT ON messaging_moderation_log TO mairie360_api;
-- Attachments: signed (INSERT), named by a message (UPDATE of message_id), pending ones removed.
GRANT SELECT, INSERT, UPDATE, DELETE ON message_attachments TO mairie360_api;

-- E-learning. Reminders are never changed nor deleted; the yearly goal is a single row.
GRANT SELECT, INSERT, UPDATE, DELETE ON courses, course_modules, course_attachments,
    course_ratings, user_courses, user_modules, user_content_progress TO mairie360_api;
GRANT SELECT, INSERT ON course_reminders TO mairie360_api;
GRANT SELECT, UPDATE ON elearning_settings TO mairie360_api;

-- Notifications (MAIR-1393): written in the transaction of the action that causes them, listed,
-- consumed (deleted), their e-mail delivery tracked; the purge of the read and old ones.
GRANT SELECT, INSERT, UPDATE, DELETE ON notifications TO mairie360_api;
GRANT EXECUTE ON FUNCTION fn_purge_notifications() TO mairie360_api;

-- ---------------------------------------------------------------------------
-- Sequences: USAGE on the SERIAL / identity sequences of every table a role
-- can INSERT into.
-- ---------------------------------------------------------------------------
DO $$
DECLARE
    v_seq RECORD;
BEGIN
    FOR v_seq IN
        SELECT DISTINCT seq.oid::regclass AS seq_name, r.rolname
        FROM pg_class tbl
        JOIN pg_depend dep
          ON dep.refobjid = tbl.oid
         AND dep.refclassid = 'pg_class'::regclass
         AND dep.classid = 'pg_class'::regclass
         AND dep.deptype IN ('a', 'i')
        JOIN pg_class seq ON seq.oid = dep.objid AND seq.relkind = 'S'
        CROSS JOIN pg_roles r
        WHERE tbl.relnamespace = 'public'::regnamespace
          AND tbl.relkind IN ('r', 'p')
          AND r.rolname IN ('core_api', 'project_api', 'calendar_api', 'message_api', 'elearning_api',
                            'compliance_api', 'mairie360_api', 'auth_api')
          AND has_table_privilege(r.rolname, tbl.oid, 'INSERT')
    LOOP
        EXECUTE format('GRANT USAGE ON SEQUENCE %s TO %I', v_seq.seq_name, v_seq.rolname);
    END LOOP;
END;
$$;
