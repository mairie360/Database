BEGIN;
SELECT plan(6);

-- The audit log of the accounts is deleted past its retention period by
-- fn_apply_retention_policies(); the append-only guard lets that delete through for rows older than
-- the cutoff only.

INSERT INTO users (id, first_name, last_name, email, password)
VALUES (13170, 'Auditzq', 'Agent', 'mair1317.audit@example.com', NULL);
UPDATE users SET biography = 'first change' WHERE id = 13170;
UPDATE users SET biography = 'second change' WHERE id = 13170;
-- Back-date the oldest row past the 10 years (the guard is off for the fixture only).
ALTER TABLE users_audit_log DISABLE TRIGGER tr_immutable_audit;
UPDATE users_audit_log SET action_date = now() - interval '11 years'
WHERE audit_id = (SELECT min(audit_id) FROM users_audit_log WHERE user_id = 13170);
ALTER TABLE users_audit_log ENABLE TRIGGER tr_immutable_audit;
CREATE TEMP TABLE mair_1317_rows AS SELECT count(*)::INT AS n FROM users_audit_log WHERE user_id = 13170;

-- Test 1: the policy deletes.
SELECT is(
    (SELECT strategy::TEXT FROM retention_policies WHERE table_name = 'users_audit_log'),
    'DELETE',
    'mair_1317 users_audit_log is deleted past its period'
);

-- Test 2: a direct DELETE is still refused, the old row included.
SELECT throws_ok(
    $$DELETE FROM users_audit_log WHERE user_id = 13170$$,
    'P0001', 'users_audit_log is append-only',
    'mair_1317 the audit log stays append-only outside the retention run'
);

-- Test 3: the flag does not let a row younger than the cutoff go.
SELECT throws_ok(
    $$SELECT set_config('mairie360.audit_retention_cutoff', (now() - interval '10 years')::TEXT, TRUE);
      DELETE FROM users_audit_log WHERE user_id = 13170$$,
    'P0001', 'users_audit_log is append-only',
    'mair_1317 the retention flag only lets rows older than the cutoff go'
);
SELECT set_config('mairie360.audit_retention_cutoff', '', TRUE);

-- Test 4: the run deletes the old row.
SELECT cmp_ok(
    (SELECT affected FROM fn_apply_retention_policies() WHERE table_name = 'users_audit_log'),
    '>=',
    1::BIGINT,
    'mair_1317 the retention run deletes the audit rows older than the period'
);

-- Test 5: only that one.
SELECT is(
    (SELECT count(*)::INT FROM users_audit_log WHERE user_id = 13170),
    (SELECT n - 1 FROM mair_1317_rows),
    'mair_1317 the recent audit rows of the agent are kept'
);

-- Test 6: the flag is cleared after the run: the guard is back.
SELECT throws_ok(
    $$DELETE FROM users_audit_log WHERE user_id = 13170$$,
    'P0001', 'users_audit_log is append-only',
    'mair_1317 the guard is back after the retention run'
);

SELECT * FROM finish();
ROLLBACK;
