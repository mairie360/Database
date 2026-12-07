BEGIN;
SELECT plan(7);

-- MAIR-1311: an administrator's password reset leaves an audit row naming the administrator and the
-- reason. The writer sets `myapp.current_user_id` and `myapp.audit_reason` for its transaction; the
-- users trigger copies them into users_audit_log.action_by / reason.

INSERT INTO users (id, first_name, last_name, email)
VALUES (9880, 'Auditqzxwv', 'Reasonjkplm', 'audit.reason.qzxwv@example.com');

SELECT is(
    (SELECT reason FROM users_audit_log WHERE user_id = 9880 AND action_type = 'CREATE'),
    NULL,
    'without myapp.audit_reason the audit row has no reason');

SELECT set_config('myapp.current_user_id', '1', true);
SELECT set_config('myapp.audit_reason', 'admin_password_reset', true);
UPDATE users SET first_connect = false WHERE id = 9880;

SELECT is(
    (SELECT reason FROM users_audit_log WHERE user_id = 9880 AND action_type = 'UPDATE'
     ORDER BY audit_id DESC LIMIT 1),
    'admin_password_reset',
    'the audit row of the reset carries the reason');
SELECT is(
    (SELECT action_by FROM users_audit_log WHERE user_id = 9880 AND action_type = 'UPDATE'
     ORDER BY audit_id DESC LIMIT 1),
    1,
    'the audit row of the reset names the administrator');
SELECT ok(
    (SELECT NOT (new_data ? 'password') FROM users_audit_log WHERE user_id = 9880
     AND action_type = 'UPDATE' ORDER BY audit_id DESC LIMIT 1),
    'the password is still left out of the audit row');

-- A blank reason is no reason.
SELECT set_config('myapp.audit_reason', '  ', true);
UPDATE users SET first_name = 'Auditqzxwvb' WHERE id = 9880;
SELECT is(
    (SELECT reason FROM users_audit_log WHERE user_id = 9880 AND action_type = 'UPDATE'
     ORDER BY audit_id DESC LIMIT 1),
    NULL,
    'a blank myapp.audit_reason writes no reason');

-- Tabs and line breaks are blank too.
SELECT set_config('myapp.audit_reason', E'\t\n \r', true);
UPDATE users SET first_name = 'Auditqzxwvc' WHERE id = 9880;
SELECT is(
    (SELECT reason FROM users_audit_log WHERE user_id = 9880 AND action_type = 'UPDATE'
     ORDER BY audit_id DESC LIMIT 1),
    NULL,
    'a reason made of tabs and line breaks writes no reason');

-- A reason around such characters is kept, trimmed.
SELECT set_config('myapp.audit_reason', E'\tadmin_password_reset\n', true);
UPDATE users SET first_name = 'Auditqzxwvd' WHERE id = 9880;
SELECT is(
    (SELECT reason FROM users_audit_log WHERE user_id = 9880 AND action_type = 'UPDATE'
     ORDER BY audit_id DESC LIMIT 1),
    'admin_password_reset',
    'a reason is stored without its surrounding whitespace');

SELECT * FROM finish();
ROLLBACK;
