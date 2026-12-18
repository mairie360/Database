-- Database side of the per-instance compliance service (MAIR-498, Compliance_API).
-- Everything here returns counts and locations, never a value of a person: the service journals
-- what it finds in compliance_journal (releases/v3.4.0/05__compliance_tables.sql) without the data.

-- compliance_journal is append-only: it is the proof of erasure kept for the mairie.
CREATE OR REPLACE FUNCTION fn_protect_compliance_journal() RETURNS TRIGGER AS $$
BEGIN
    RAISE EXCEPTION 'compliance_journal is append-only' USING ERRCODE = 'P0001';
END;
$$ LANGUAGE plpgsql SET search_path = public, pg_temp;

DROP TRIGGER IF EXISTS tr_immutable_compliance_journal ON compliance_journal;
CREATE TRIGGER tr_immutable_compliance_journal
    BEFORE UPDATE OR DELETE ON compliance_journal
    FOR EACH ROW EXECUTE FUNCTION fn_protect_compliance_journal();

-- Tables anonymize_user() empties for the erased account (MAIR-289): read by the scan
-- (erased_user_data) and by fn_purge_erased_user_data(), so both check and purge the same tables.
CREATE OR REPLACE FUNCTION fn_erased_user_tables()
RETURNS TEXT[] AS $$
    SELECT ARRAY['access_control', 'conversation_members', 'conversation_read_cursors',
        'course_ratings', 'course_reminders', 'event_members', 'group_members', 'message_mentions', 'message_reactions',
        'project_members',
        'recurrence_members', 'session_security_alerts', 'sessions', 'task_assignees', 'unread_counters', 'user_calendar_params',
        'user_content_progress', 'user_modules', 'user_notification_settings', 'password_history',
        'user_backup_codes', 'user_passkeys', 'user_preferences', 'user_roles', 'user_totp'];
$$ LANGUAGE sql IMMUTABLE SET search_path = public, pg_temp;

-- The deterministic scan of the database, guided by the retention policies and the erasure of
-- MAIR-289. One row per finding: kind, location (table or table.column), rows, detail (a period or
-- a rule, never a value). The free text of the messages is out of scope by decision.
--   retention_overdue   rows older than the period of their retention_policies row;
--   archived_overdue    accounts archived for longer than the `users` policy, not anonymized yet;
--   erased_user_data    rows still attached to an anonymized account in a table its erasure empties,
--                       or a personal column of users left filled on an anonymized account.
CREATE OR REPLACE FUNCTION fn_compliance_scan()
RETURNS TABLE (kind TEXT, location TEXT, rows BIGINT, detail TEXT) AS $$
DECLARE
    v_policy RECORD;
    v_column TEXT;
    v_count BIGINT;
    v_table TEXT;
BEGIN
    FOR v_policy IN SELECT p.table_name, p.retention_period FROM retention_policies p ORDER BY p.table_name LOOP
        v_column := CASE v_policy.table_name
            WHEN 'sessions' THEN 'created_at'
            WHEN 'connection_logs' THEN 'timestamp'
            WHEN 'access_logs' THEN 'timestamp'
            WHEN 'users_audit_log' THEN 'action_date'
            WHEN 'session_security_alerts' THEN 'created_at'
            WHEN 'messaging_moderation_log' THEN 'performed_at'
            ELSE NULL END;
        IF v_policy.table_name = 'users' THEN
            SELECT count(*) INTO v_count
            FROM users u
            WHERE u.is_archived IS TRUE AND u.id <> 1 AND NOT is_user_anonymized(u.id)
              AND coalesce((SELECT max(a.action_date) FROM users_audit_log a
                            WHERE a.user_id = u.id AND a.action_type = 'ARCHIVE'), u.updated_at)
                  < now() - v_policy.retention_period;
            IF v_count > 0 THEN
                kind := 'archived_overdue'; location := 'users'; rows := v_count;
                detail := 'archived longer than ' || v_policy.retention_period::TEXT;
                RETURN NEXT;
            END IF;
        ELSIF v_column IS NOT NULL AND to_regclass('public.' || v_policy.table_name) IS NOT NULL THEN
            EXECUTE format('SELECT count(*) FROM public.%I WHERE %I < now() - $1', v_policy.table_name, v_column)
                INTO v_count USING v_policy.retention_period;
            IF v_count > 0 THEN
                kind := 'retention_overdue'; location := v_policy.table_name; rows := v_count;
                detail := 'older than ' || v_policy.retention_period::TEXT;
                RETURN NEXT;
            END IF;
        END IF;
    END LOOP;

    FOREACH v_table IN ARRAY fn_erased_user_tables()
    LOOP
        EXECUTE format(
            'SELECT count(*) FROM public.%I t JOIN users u ON u.id = t.user_id
              WHERE u.email = format(''anonymized-%%s@anonymized.invalid'', u.id)', v_table)
            INTO v_count;
        IF v_count > 0 THEN
            kind := 'erased_user_data'; location := v_table || '.user_id'; rows := v_count;
            detail := 'rows still attached to an anonymized account';
            RETURN NEXT;
        END IF;
    END LOOP;
    -- Notifications (MAIR-1393): kept under their recipient_id, cleared under their actor_id.
    IF to_regclass('public.notifications') IS NOT NULL THEN
        SELECT count(*) INTO v_count FROM notifications n JOIN users u ON u.id = n.recipient_id
        WHERE u.email = format('anonymized-%s@anonymized.invalid', u.id);
        IF v_count > 0 THEN
            kind := 'erased_user_data'; location := 'notifications.recipient_id'; rows := v_count;
            detail := 'rows still attached to an anonymized account';
            RETURN NEXT;
        END IF;
        SELECT count(*) INTO v_count FROM notifications n JOIN users u ON u.id = n.actor_id
        WHERE u.email = format('anonymized-%s@anonymized.invalid', u.id);
        IF v_count > 0 THEN
            kind := 'erased_user_data'; location := 'notifications.actor_id'; rows := v_count;
            detail := 'reference to an anonymized account left on a notification';
            RETURN NEXT;
        END IF;
        SELECT count(*) INTO v_count FROM notifications WHERE created_at < now() - interval '90 days';
        IF v_count > 0 THEN
            kind := 'retention_overdue'; location := 'notifications'; rows := v_count;
            detail := 'older than 90 days';
            RETURN NEXT;
        END IF;
    END IF;
    SELECT count(*) INTO v_count
    FROM users u
    WHERE u.email = format('anonymized-%s@anonymized.invalid', u.id)
      AND (u.password IS NOT NULL OR u.phone_number IS NOT NULL OR u.photo IS NOT NULL OR u.biography IS NOT NULL OR u.job_title IS NOT NULL
           OR u.service_id IS NOT NULL OR u.first_name <> 'Anonymized' OR u.last_name <> 'User');
    IF v_count > 0 THEN
        kind := 'erased_user_data'; location := 'users'; rows := v_count;
        detail := 'personal columns left filled on an anonymized account';
        RETURN NEXT;
    END IF;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- What the compliance service needs to propagate the erasure of a user outside the database,
-- read BEFORE anonymize_user() clears it: the e-mail (Resend contact). NULL for an unknown or already
-- anonymized account.
CREATE OR REPLACE FUNCTION fn_erasure_targets(p_user_id INT)
RETURNS JSONB AS $$
    SELECT jsonb_build_object(
        'user_id', u.id,
        'email', u.email
    )
    FROM users u
    WHERE u.id = p_user_id AND u.email <> format('anonymized-%s@anonymized.invalid', u.id);
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Why anonymize_user() would refuse to erase `p_user_id`, read without changing anything, so that
-- the erasure is refused before any step runs outside the database (the Resend contact of an
-- account that stays would be lost): `unknown_user`, `seeded_admin` (id 1) or `no_admin` (no other
-- active administrator can take its groups, projects and events over). NULL when the erasure can
-- run, an already anonymized account included (anonymize_user() then changes nothing).
CREATE OR REPLACE FUNCTION fn_erasure_refusal(p_user_id INT)
RETURNS TEXT AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM users WHERE id = p_user_id) THEN
        RETURN 'unknown_user';
    END IF;
    IF p_user_id = 1 THEN
        RETURN 'seeded_admin';
    END IF;
    IF is_user_anonymized(p_user_id) THEN
        RETURN NULL;
    END IF;
    IF NOT EXISTS (
        SELECT 1
        FROM user_roles ur
        JOIN roles r ON r.id = ur.role_id
        JOIN users u ON u.id = ur.user_id
        WHERE r.name = 'Admin' AND u.is_archived IS NOT TRUE AND u.id <> p_user_id
    ) THEN
        RETURN 'no_admin';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- The accounts archived (last ARCHIVE of the audit log, updated_at before the audit existed) for
-- longer than the `users` retention policy and not anonymized yet: the `archived_overdue` finding
-- of fn_compliance_scan(), by id. The compliance service erases them one by one (Resend, then
-- anonymize_user(), then S3, Redis and the backup key). Until it does, fn_apply_retention_policies()
-- keeps anonymizing them, so they leave this list. Empty when the instance has no `users` policy.
CREATE OR REPLACE FUNCTION fn_archived_overdue_users()
RETURNS SETOF INT AS $$
    SELECT u.id
    FROM users u
    JOIN retention_policies p ON p.table_name = 'users'
    WHERE u.is_archived IS TRUE AND u.id <> 1 AND NOT is_user_anonymized(u.id)
      AND coalesce((SELECT max(a.action_date) FROM users_audit_log a
                    WHERE a.user_id = u.id AND a.action_type = 'ARCHIVE'), u.updated_at)
          < now() - p.retention_period
    ORDER BY u.id;
$$ LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp;

-- Removes what the scan reports as erased_user_data (the compliance service calls it on that
-- finding): the rows still attached to an anonymized account in the tables its erasure empties,
-- and the personal columns of users left filled on an anonymized account, cleared like
-- anonymize_user() does, their audit rows pseudonymized again with a fresh salt. anonymize_user()
-- cannot do it: it stops at `already_anonymized`. Returns the rows removed per location, never a
-- value; empty when nothing was left.
CREATE OR REPLACE FUNCTION fn_purge_erased_user_data()
RETURNS TABLE (location TEXT, rows BIGINT) AS $$
DECLARE
    v_table TEXT;
    v_count BIGINT;
    v_user RECORD;
    -- Salt of the pseudonymization, drawn per account and never stored (see fn_pseudonymize_identity).
    v_salt TEXT;
BEGIN
    FOREACH v_table IN ARRAY fn_erased_user_tables()
    LOOP
        EXECUTE format(
            'DELETE FROM public.%I t USING users u
              WHERE u.id = t.user_id AND u.email = format(''anonymized-%%s@anonymized.invalid'', u.id)', v_table);
        GET DIAGNOSTICS v_count = ROW_COUNT;
        IF v_count > 0 THEN
            location := v_table || '.user_id'; rows := v_count;
            RETURN NEXT;
        END IF;
    END LOOP;
    IF to_regclass('public.notifications') IS NOT NULL THEN
        DELETE FROM notifications n USING users u
        WHERE u.id = n.recipient_id AND u.email = format('anonymized-%s@anonymized.invalid', u.id);
        GET DIAGNOSTICS v_count = ROW_COUNT;
        IF v_count > 0 THEN
            location := 'notifications.recipient_id'; rows := v_count;
            RETURN NEXT;
        END IF;
        UPDATE notifications n SET actor_id = NULL FROM users u
        WHERE u.id = n.actor_id AND u.email = format('anonymized-%s@anonymized.invalid', u.id);
        GET DIAGNOSTICS v_count = ROW_COUNT;
        IF v_count > 0 THEN
            location := 'notifications.actor_id'; rows := v_count;
            RETURN NEXT;
        END IF;
    END IF;

    v_count := 0;
    FOR v_user IN
        SELECT u.id FROM users u
        WHERE u.email = format('anonymized-%s@anonymized.invalid', u.id)
          AND (u.password IS NOT NULL OR u.phone_number IS NOT NULL OR u.photo IS NOT NULL OR u.biography IS NOT NULL
               OR u.job_title IS NOT NULL OR u.service_id IS NOT NULL OR u.first_name <> 'Anonymized' OR u.last_name <> 'User')
        ORDER BY u.id
        FOR UPDATE
    LOOP
        v_salt := gen_random_uuid()::TEXT;
        UPDATE users
        SET first_name = 'Anonymized',
            last_name = 'User',
            password = NULL,
            phone_number = NULL,
            phone_country = NULL,
            photo = NULL,
            biography = NULL,
            job_title = NULL,
            service_id = NULL
        WHERE id = v_user.id;
        -- The audit row the update above just wrote holds the leftover values: pseudonymize them.
        PERFORM set_config('mairie360.audit_pseudonymize', 'on', TRUE);
        UPDATE users_audit_log
        SET previous_data = fn_pseudonymize_identity(previous_data, user_id, v_salt),
            new_data = fn_pseudonymize_identity(new_data, user_id, v_salt)
        WHERE user_id = v_user.id;
        PERFORM set_config('mairie360.audit_pseudonymize', 'off', TRUE);
        v_count := v_count + 1;
    END LOOP;
    IF v_count > 0 THEN
        location := 'users'; rows := v_count;
        RETURN NEXT;
    END IF;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp;

REVOKE ALL ON FUNCTION fn_compliance_scan() FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_erasure_targets(INT) FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_erasure_refusal(INT) FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_archived_overdue_users() FROM PUBLIC;
REVOKE ALL ON FUNCTION fn_purge_erased_user_data() FROM PUBLIC;
