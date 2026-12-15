BEGIN;
SELECT plan(11);

-- The actions of the compliance service on the findings of its scan: fn_purge_erased_user_data()
-- removes what erased_user_data reports, and compliance_api may apply the retention policies
-- (retention_overdue) like the CronJob.

-- Runs `p_sql` as `p_role` and returns 'ok' or the SQLSTATE it raised (same helper as 42_*).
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
VALUES (13150, 'Purgezq', 'Erased', 'mair1315.erased@example.com', NULL),
       (13151, 'Livezq', 'Agent', 'mair1315.live@example.com', NULL),
       (13152, 'Adminzq', 'Purge', 'mair1315.admin@example.com', NULL),
       (13153, 'Servicezq', 'Erased', 'mair1315.service@example.com', NULL);
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO user_roles (user_id, role_id) SELECT 13152, id FROM roles WHERE name = 'Admin';
SELECT anonymize_user(13150);
SELECT anonymize_user(13153);

-- Leftovers on the anonymized account (a writer that raced the erasure), and the same rows on a
-- live account, which must stay.
INSERT INTO user_preferences (user_id) VALUES (13150), (13151);
INSERT INTO user_notification_settings (user_id) VALUES (13150), (13151);
UPDATE users SET biography = 'Leftover bio of Purgezq', job_title = 'Leftover title' WHERE id = 13150;
UPDATE users SET biography = 'Bio of Livezq' WHERE id = 13151;
-- An anonymized account whose only leftover is its service (CodeRabbit on #327).
INSERT INTO services (name) VALUES ('mair1315 leftover service');
UPDATE users SET service_id = (SELECT id FROM services WHERE name = 'mair1315 leftover service') WHERE id = 13153;

-- Test 1: the scan reports them.
SELECT is(
    (SELECT count(*)::INT FROM fn_compliance_scan() WHERE kind = 'erased_user_data'),
    3,
    'mair_1315 the scan reports the two tables and the users columns left on the anonymized account'
);

-- Test 2: the account whose only leftover is a service is counted too.
SELECT is(
    (SELECT rows FROM fn_compliance_scan() WHERE kind = 'erased_user_data' AND location = 'users'),
    2::BIGINT,
    'mair_1315 the scan counts an anonymized account left with a service'
);

-- Test 3: the purge removes them, by location and count, never a value.
SELECT set_eq(
    $$SELECT location, rows FROM fn_purge_erased_user_data()$$,
    $$VALUES ('user_preferences.user_id'::TEXT, 1::BIGINT), ('user_notification_settings.user_id', 1), ('users', 2)$$,
    'mair_1315 the purge removes the leftover rows and clears the users columns'
);

-- Test 4: the service is cleared.
SELECT ok(
    (SELECT service_id FROM users WHERE id = 13153) IS NULL,
    'mair_1315 the purge clears the service left on an anonymized account'
);

-- Tests 5-6: nothing is left, the live account keeps everything.
SELECT is_empty(
    $$SELECT * FROM fn_compliance_scan() WHERE kind = 'erased_user_data'$$,
    'mair_1315 the scan finds nothing left after the purge'
);
SELECT ok(
    EXISTS (SELECT 1 FROM user_preferences WHERE user_id = 13151)
    AND EXISTS (SELECT 1 FROM user_notification_settings WHERE user_id = 13151)
    AND (SELECT biography FROM users WHERE id = 13151) = 'Bio of Livezq',
    'mair_1315 the purge leaves the live account untouched'
);

-- Test 7: the leftover values are gone from the audit log too (pseudonymized again).
SELECT is(
    (SELECT count(*)::INT FROM users_audit_log
     WHERE user_id = 13150 AND (coalesce(previous_data::TEXT, '') || coalesce(new_data::TEXT, '')) LIKE '%Leftover%'),
    0,
    'mair_1315 the audit rows hold no leftover value'
);

-- Test 8: idempotent.
SELECT is_empty($$SELECT * FROM fn_purge_erased_user_data()$$, 'mair_1315 a second purge does nothing');

-- Test 9: the scan and the purge read the same list of tables.
SELECT ok(
    'user_preferences' = ANY (fn_erased_user_tables()) AND 'sessions' = ANY (fn_erased_user_tables()),
    'mair_1315 the erased user tables are shared by the scan and the purge'
);

-- Test 10: compliance_api runs both actions.
SELECT is(
    pg_temp.run_as('compliance_api', $$SELECT * FROM fn_purge_erased_user_data()$$)
        || ' ' || pg_temp.run_as('compliance_api', $$SELECT * FROM fn_apply_retention_policies()$$),
    'ok ok',
    'mair_1315 compliance_api purges erased user data and applies the retention policies'
);

-- Test 11: no other API role does.
SELECT is(
    pg_temp.run_as('mairie360_api', $$SELECT * FROM fn_purge_erased_user_data()$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT * FROM fn_purge_erased_user_data()$$),
    '42501 42501',
    'mair_1315 the business and authentication APIs cannot purge'
);

SELECT * FROM finish();
ROLLBACK;
