BEGIN;
SELECT plan(11);

-- The erasure of an agent goes through the compliance service. The database gives it a
-- read-only pre-check of anonymize_user() (fn_erasure_refusal), the archived accounts past their
-- retention by id (fn_archived_overdue_users) and a terminal `refused` state of the erasure steps.
-- Until the compliance service erases those accounts, the retention run still anonymizes them.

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
VALUES (13140, 'Erasablezq', 'Agent', 'mair1314.erasable@example.com', NULL),
       (13141, 'Oldarchivezq', 'Agent', 'mair1314.old.archive@example.com', NULL),
       (13142, 'Newarchivezq', 'Agent', 'mair1314.new.archive@example.com', NULL),
       (13143, 'Adminzq', 'Agent', 'mair1314.admin@example.com', NULL);
SET CONSTRAINTS ALL IMMEDIATE;
INSERT INTO user_roles (user_id, role_id) SELECT 13143, id FROM roles WHERE name = 'Admin';
DELETE FROM v_users_active WHERE id IN (13141, 13142);
-- Back-date the archiving of 13141 past the `users` policy (the audit log is append-only: the row
-- is rewritten with its guard off, as the owner would).
ALTER TABLE users_audit_log DISABLE TRIGGER tr_immutable_audit;
UPDATE users_audit_log SET action_date = now() - interval '2 years' WHERE user_id = 13141 AND action_type = 'ARCHIVE';
ALTER TABLE users_audit_log ENABLE TRIGGER tr_immutable_audit;

---
--- 1. PRE-CHECK
---

-- Tests 1-3: every reason anonymize_user() would refuse, without changing anything.
SELECT is(fn_erasure_refusal(13140), NULL, 'mair_1314 an erasable account has no refusal');
SELECT is(fn_erasure_refusal(-1), 'unknown_user', 'mair_1314 an unknown account is refused as unknown_user');
SELECT is(fn_erasure_refusal(1), 'seeded_admin', 'mair_1314 the seeded administrator is refused as seeded_admin');

-- Test 4: without another active administrator to take the objects over.
SAVEPOINT no_admin;
DELETE FROM user_roles WHERE role_id = (SELECT id FROM roles WHERE name = 'Admin') AND user_id <> 13143;
SELECT is(fn_erasure_refusal(13143), 'no_admin', 'mair_1314 the last active administrator is refused as no_admin');
ROLLBACK TO SAVEPOINT no_admin;

-- Test 5: the pre-check agrees with anonymize_user() on an anonymized account: nothing to refuse.
SELECT anonymize_user(13140);
SELECT is(fn_erasure_refusal(13140), NULL, 'mair_1314 an anonymized account is not refused (already_anonymized)');

---
--- 2. ARCHIVED ACCOUNTS PAST THEIR RETENTION
---

-- Test 6: listed by id for the compliance service, the recent archive and the anonymized account left out.
SELECT results_eq(
    $$SELECT * FROM fn_archived_overdue_users() WHERE fn_archived_overdue_users > 13000 AND fn_archived_overdue_users < 13200$$,
    ARRAY[13141],
    'mair_1314 only the account archived for longer than the policy is listed'
);

-- Tests 7-8: no service lists them yet, so the retention run keeps anonymizing them
-- (fn_anonymize_archived_users), and an anonymized account is no longer listed.
-- Two statements: is_user_anonymized() is STABLE, so in the statement of the run it would still
-- see the account as it was before.
SELECT cmp_ok(
    (SELECT affected FROM fn_apply_retention_policies() WHERE table_name = 'users'), '>=', 1::bigint,
    'mair_1314 the retention run still anonymizes the archived accounts past the policy'
);
SELECT ok(
    is_user_anonymized(13141) AND NOT is_user_anonymized(13142)
    AND 13141 NOT IN (SELECT fn_archived_overdue_users()),
    'mair_1314 only the old archive is anonymized, and it is no longer listed for the compliance service'
);

---
--- 3. TERMINAL REFUSED STATE AND GRANTS
---

-- Test 9: an erasure step can be recorded as refused.
SELECT is(
    pg_temp.run_as('compliance_api',
        $$INSERT INTO erasure_steps (user_id, step, status) VALUES (13143, 'database', 'refused')$$),
    'ok',
    'mair_1314 compliance_api records a refused erasure'
);

-- Test 10: the compliance service reads the pre-check and the overdue accounts.
SELECT is(
    pg_temp.run_as('compliance_api', $$SELECT fn_erasure_refusal(13143), (SELECT count(*) FROM fn_archived_overdue_users())$$),
    'ok',
    'mair_1314 compliance_api runs the pre-check and lists the archived accounts'
);

-- Test 11: the business API only runs the pre-check; the other roles neither.
SELECT is(
    pg_temp.run_as('mairie360_api', $$SELECT fn_erasure_refusal(13143)$$)
        || ' ' || pg_temp.run_as('mairie360_api', $$SELECT fn_archived_overdue_users()$$)
        || ' ' || pg_temp.run_as('auth_api', $$SELECT fn_erasure_refusal(13143)$$),
    'ok 42501 42501',
    'mair_1314 mairie360_api runs the pre-check only, auth_api neither function'
);

SELECT * FROM finish();
ROLLBACK;
